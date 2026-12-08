import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
final class FakeLocator: OneShotLocator {
    var reads = 0
    var result: Coordinate? = Coordinate(latitude: 10, longitude: 20)
    var reading: Suspension?
    func currentLocation() async -> Coordinate? {
        reads += 1
        if let reading {
            self.reading = nil
            await reading.pause()
        }
        return result
    }
}

func makeRoute(_ from: Coordinate, _ to: Coordinate, seconds: Double = 600) -> PlannedRoute {
    PlannedRoute(mode: .drive, waypoints: [from, to], path: [from, to],
                 segments: [RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: nil)],
                 distanceMeters: from.distance(to: to), expectedDuration: seconds, source: .roads)
}

@MainActor
final class Suspension {
    private var didEnter = false
    private var entry: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            release = continuation
            didEnter = true
            entry?.resume()
            entry = nil
        }
    }

    func waitForEntry() async {
        guard !didEnter else { return }
        await withCheckedContinuation { entry = $0 }
    }

    func resume() {
        release?.resume()
        release = nil
    }
}

@MainActor
final class SlowPlanner: RoutePlanner {
    var planCalls = 0
    var planning: Suspension?
    var planWasCancelled = false

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        planCalls += 1
        if let planning {
            self.planning = nil
            await planning.pause()
            planWasCancelled = Task.isCancelled
        }
        return makeRoute(waypoints[0], waypoints[1])
    }
}

@MainActor
final class ControlledLocation: PhoneLocationControl {
    let status: PhoneConnectionStatus = .ready
    var write: Suspension?
    var failSet = false
    var failClear = false
    private(set) var location: Coordinate?
    private(set) var clearCount = 0
    private(set) var writes: [Coordinate] = []

    func setLocation(_ coordinate: Coordinate) async throws {
        writes.append(coordinate)
        if let write {
            self.write = nil
            await write.pause()
        }
        if failSet { throw ParrotError(code: "set", message: "Write failed") }
        location = coordinate
    }

    func clear() async throws {
        clearCount += 1
        if failClear { throw ParrotError(code: "clear", message: "Restore failed") }
        location = nil
    }
}

actor FakePlanner: RoutePlanner {
    private(set) var calls = 0
    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        calls += 1
        return makeRoute(waypoints[0], waypoints[1], seconds: 42)
    }
}

struct FailingPlanner: RoutePlanner {
    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        throw ParrotError(code: "x", message: "no route")
    }
}

@MainActor
func makeDefaults() -> UserDefaults {
    let d = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
    return d
}

@MainActor
func makeSession(defaults: UserDefaults = makeDefaults(), locator: FakeLocator = FakeLocator(),
                 planner: any RoutePlanner = SlowPlanner()) -> (PhoneSession, FakeLocator, MockPhoneLocationControl) {
    let control = MockPhoneLocationControl()
    let session = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults), planner: planner)
    return (session, locator, control)
}

@MainActor
func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

let spot = Coordinate(latitude: 1, longitude: 2)

@MainActor
@Suite struct StartSpotTests {
    @Test func noReadAtLaunch() {
        let (_, loc, _) = makeSession()
        #expect(loc.reads == 0)
    }
    @Test func oneReadPerRealToFake() async {
        let (m, loc, _) = makeSession()
        await m.teleport(to: spot, name: "A")
        #expect(loc.reads == 1)
        await m.teleport(to: Coordinate(latitude: 3, longitude: 4), name: "B")
        await m.teleport(to: spot, name: "C")
        #expect(loc.reads == 1)   // none while faking
        await m.restore()
        await m.teleport(to: spot, name: "D")
        #expect(loc.reads == 2)
    }
    @Test func noSecondReadingWhenTheFirstReturnsNoFix() async {
        let (model, locator, _) = makeSession()
        locator.result = nil
        await model.teleport(to: spot, name: nil)
        await model.teleport(to: nearby, name: nil)
        #expect(locator.reads == 1)
        #expect(!model.canGoHome)
        await model.restore()
        await model.teleport(to: spot, name: nil)
        #expect(locator.reads == 2)
    }

    @Test func overlappingTeleportsShareOneReading() async {
        let (model, locator, _) = makeSession()
        let reading = Suspension()
        locator.reading = reading
        let first = Task { await model.teleport(to: spot, name: nil) }
        await reading.waitForEntry()
        let release = Task { reading.resume() }
        await model.teleport(to: nearby, name: nil)
        await release.value
        await first.value
        #expect(locator.reads == 1)
        #expect(model.current == nearby)
        #expect(model.startSpots.startSpot == Coordinate(latitude: 10, longitude: 20))
    }

    @Test func clearedOnRestore() async {
        let (m, _, control) = makeSession()
        await m.teleport(to: spot, name: "A")
        #expect(m.startSpots.startSpot != nil)
        await m.restore()
        #expect(m.startSpots.startSpot == nil)
        #expect(control.clearCount == 1)
        #expect(!m.isFaking)
    }
    @Test func persisted() async {
        let d = makeDefaults()
        let (m, _, _) = makeSession(defaults: d)
        await m.teleport(to: spot, name: "A")
        let loc2 = FakeLocator()
        let reloaded = StartSpotStore(locator: loc2, defaults: d)
        #expect(reloaded.startSpot == Coordinate(latitude: 10, longitude: 20))
        let reloadedModel = PhoneSession(control: MockPhoneLocationControl(), startSpots: reloaded,
                                       settings: AppSettings(defaults: d))
        await reloadedModel.teleport(to: nearby, name: "B")
        #expect(loc2.reads == 0)
        await reloadedModel.restore()
        #expect(StartSpotStore(locator: loc2, defaults: d).startSpot == nil)
    }
}

@Suite struct JoystickTests {
    @Test func headings() {
        #expect(JoystickMath.heading(dx: 0, dy: -1) == 0)
        #expect(abs(JoystickMath.heading(dx: 1, dy: 0) - 90) < 1e-9)
        #expect(abs(JoystickMath.heading(dx: 0, dy: 1) - 180) < 1e-9)
        #expect(abs(JoystickMath.heading(dx: -1, dy: 0) - 270) < 1e-9)
    }
    @Test func magnitudeClamped() {
        #expect(JoystickMath.magnitude(dx: 300, dy: 400, radius: 100) == 1)
        #expect(abs(JoystickMath.magnitude(dx: 30, dy: 40, radius: 100) - 0.5) < 1e-9)
    }
    @Test(arguments: [128.0, 230.0])
    func deflectionTracksAroundAndBeyondRim(diameter: Double) {
        let padRadius = diameter / 2
        let travel = padRadius - min(42, diameter * 0.4) / 2
        #expect(JoystickMath.magnitude(dx: 0, dy: 0, radius: travel) == 0)
        #expect(JoystickMath.magnitude(dx: travel, dy: 0, radius: travel) == 1)

        var previousHeading = 355.0
        for degrees in stride(from: 0.0, through: 360.0, by: 5.0) {
            let radians = degrees * .pi / 180
            let distance = padRadius + (degrees.truncatingRemainder(dividingBy: 10) == 0 ? 0 : 12)
            let dx = distance * sin(radians)
            let dy = -distance * cos(radians)
            let heading = JoystickMath.heading(dx: dx, dy: dy)
            let step = (heading - previousHeading + 360).truncatingRemainder(dividingBy: 360)
            #expect(JoystickMath.magnitude(dx: dx, dy: dy, radius: travel) == 1)
            #expect(abs(step - 5) < 1e-9)
            previousHeading = heading
        }
    }

    @Test(arguments: [52.0, 64.0, 115.0])
    func radiusScalesDeflectionAndSpeed(radius: Double) {
        let half = JoystickMath.magnitude(dx: radius * 0.3, dy: radius * 0.4, radius: radius)
        let full = JoystickMath.magnitude(dx: radius * 0.6, dy: radius * 0.8, radius: radius)
        #expect(abs(half - 0.5) < 1e-9)
        #expect(abs(full - 1) < 1e-9)
        for mode in TravelMode.allCases {
            #expect(abs(JoystickMath.speed(mode: mode, magnitude: full) - mode.speedRange.upperBound) < 1e-9)
        }
    }

    @Test func speedWithinModeRange() {
        for mode in TravelMode.allCases {
            #expect(JoystickMath.speed(mode: mode, magnitude: 0) == 0)
            #expect(JoystickMath.speed(mode: mode, magnitude: 1) == mode.speedRange.upperBound)
            let mid = JoystickMath.speed(mode: mode, magnitude: 0.5)
            #expect(mode.speedRange.contains(mid))
            #expect(JoystickMath.speed(mode: mode, magnitude: 1, sliderFraction: 5) == mode.speedRange.upperBound)
            #expect(JoystickMath.speed(mode: mode, magnitude: 1, sliderFraction: 0) == mode.speedRange.lowerBound)
        }
        #expect(TravelMode.walk.speedRange == 0.9...1.6)
        #expect(TravelMode.bike.speedRange == 3.5...7)
        #expect(JoystickMath.clamp(99, mode: .walk) == 1.6)
        #expect(JoystickMath.clamp(0, mode: .drive) == 5)
    }

    @Test func turboRangeAndFullDeflection() {
        for mode in TravelMode.allCases {
            let range = JoystickMath.speedRange(mode: mode, turbo: true)
            #expect(range.lowerBound == mode.speedRange.lowerBound)
            #expect(range.upperBound == max(mode.speedRange.upperBound, 4.4704))
            #expect(JoystickMath.speedRange(mode: mode, turbo: false) == mode.speedRange)
            #expect(JoystickMath.speed(mode: mode, magnitude: 1, sliderFraction: 1, turbo: true) == range.upperBound)

            let selected = range.lowerBound + (range.upperBound - range.lowerBound) * 0.25
            let full = JoystickMath.magnitude(dx: 30, dy: 40, radius: 50)
            #expect(JoystickMath.speed(mode: mode, magnitude: full, sliderFraction: 0.25, turbo: true) == selected)
        }
        #expect(JoystickMath.supportsTurbo(mode: .walk))
        #expect(!JoystickMath.supportsTurbo(mode: .bike))
        #expect(!JoystickMath.supportsTurbo(mode: .drive))
        #expect(JoystickMath.speedRange(mode: .bike, turbo: true) == TravelMode.bike.speedRange)
        #expect(JoystickMath.speedRange(mode: .drive, turbo: true) == TravelMode.drive.speedRange)
    }

    @Test(arguments: [0.1, 0.75])
    @MainActor func disablingTurboRemapsSelectedSpeed(fraction: Double) async {
        let (model, _, _) = makeSession()
        model.settings.advancedControls = true
        await model.teleport(to: spot)
        model.setJoystickActive(true)
        defer { model.setJoystickActive(false) }
        model.joystickTurbo = true
        model.sliderFraction = fraction
        model.setStick(heading: 0, magnitude: 1)

        let selected = model.currentSpeed
        let limit = model.mode.speedRange.upperBound
        #expect((selected > limit) == (fraction == 0.75))

        model.joystickTurbo = false
        #expect(abs(model.currentSpeed - min(selected, limit)) < 1e-9)
        if selected > limit { #expect(model.sliderFraction == 1) }
    }

    @Test(arguments: 0..<16)
    func realLocationVisibilityRequiresAllSimulationGatesToBeClear(flags: Int) {
        let visible = PhoneSession.showsRealLocation(isFaking: flags & 1 != 0,
                                                     isLocationUncertain: flags & 2 != 0,
                                                     isRestoring: flags & 4 != 0,
                                                     hasOverride: flags & 8 != 0)
        #expect(visible == (flags == 0))
    }

    @Test @MainActor func realLocationVisibilityReturnsAfterRestore() async {
        let defaults = makeDefaults()
        let control = ControlledLocation()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: FakeLocator(), defaults: defaults),
                                 settings: AppSettings(defaults: defaults), planner: SlowPlanner())
        #expect(model.showsRealLocation)

        let write = Suspension()
        control.write = write
        let teleport = Task { await model.teleport(to: spot) }
        await write.waitForEntry()
        #expect(!model.isFaking)
        #expect(!model.showsRealLocation)
        write.resume()
        #expect(await teleport.value)
        #expect(!model.showsRealLocation)

        control.failClear = true
        #expect(await !model.restore())
        #expect(!model.showsRealLocation)
        #expect(model.realLocationRestoredAt == nil)
        control.failClear = false
        #expect(await model.restore())
        #expect(model.showsRealLocation)
        #expect(model.realLocationRestoredAt != nil)
    }

    @Test @MainActor func sessionTransitionsLeaveJoystickInactive() async throws {
        let defaults = makeDefaults()
        let (model, _, _) = makeSession(defaults: defaults)
        #expect(!model.canMoveStick)

        let destination = Coordinate(latitude: spot.latitude + 0.00001, longitude: spot.longitude)
        #expect(await model.teleport(to: spot))
        #expect(model.isFaking)
        #expect(!model.canMoveStick)
        model.setStick(heading: 0, magnitude: 1)
        #expect(model.magnitude == 0)

        await model.start(route: makeRoute(spot, destination), settings: .init(gpsWobble: false))
        try #require(await waitUntil {
            if case .finished = model.state { return true }
            return false
        })
        #expect(!model.canMoveStick)
        await model.stop()
        #expect(!model.hasPlayback)
        #expect(!model.canMoveStick)

        await model.restore()
        #expect(!model.isFaking)
        #expect(await model.teleport(to: spot))
        #expect(!model.canMoveStick)
        let (relaunched, _, _) = makeSession(defaults: defaults)
        #expect(await relaunched.teleport(to: spot))
        #expect(!relaunched.canMoveStick)

        model.setJoystickActive(true)
        #expect(model.canMoveStick)
        model.setJoystickActive(false)
        #expect(!model.canMoveStick)
    }

    @Test @MainActor func tickMovesNorth() async {
        let (m, _, control) = makeSession()
        await m.teleport(to: spot, name: "A")
        m.setJoystickActive(true)
        m.setStick(heading: 0, magnitude: 1)
        await m.tick(dt: 1)
        m.releaseStick()
        #expect(m.current!.latitude > spot.latitude)
        #expect(control.setCount >= 2)
    }

    @Test @MainActor func stickTracksDuringItsLocationWrite() async {
        let control = ControlledLocation()
        let model = PhoneSession(control: control,
                                 startSpots: StartSpotStore(locator: FakeLocator(), defaults: makeDefaults()),
                                 settings: AppSettings(defaults: makeDefaults()), planner: SlowPlanner())
        await model.teleport(to: spot, name: nil)
        model.setJoystickActive(true)
        model.setStick(heading: 0, magnitude: 1)
        let write = Suspension()
        control.write = write

        let tick = Task { await model.tick() }
        await write.waitForEntry()
        #expect(model.isRunningCommand)
        #expect(model.canTrackStick)
        model.setStick(heading: 90, magnitude: 0.5)
        #expect(model.heading == 90 && model.magnitude == 0.5)

        model.setJoystickActive(false)
        #expect(!model.canTrackStick)
        model.setStick(heading: 180, magnitude: 1)
        #expect(model.magnitude == 0)
        write.resume()
        await tick.value
    }

    @Test @MainActor func backgroundCancelsTickLoopAndUnlocksStick() async throws {
        let (model, _, control) = makeSession()
        await model.teleport(to: spot, name: nil)
        model.setJoystickActive(true)
        model.setStick(heading: 0, magnitude: 1)
        model.setLocked(true)
        let loop = try #require(model.moveTask)
        model.setJoystickActive(false)
        #expect(loop.isCancelled)
        await loop.value
        model.setStick(heading: 0, magnitude: 1)
        await model.tick()
        #expect(control.setCount == 1)
        #expect(!model.isLocked)
        #expect(model.magnitude == 0 && model.actualSpeed == 0 && model.moveTask == nil)
        model.setJoystickActive(true)
        model.setStick(heading: 0, magnitude: 1)
        await model.tick()
        #expect(control.setCount == 2)
    }

    @Test(arguments: [CGSize(width: 289, height: 130), CGSize(width: 289, height: 180),
                      CGSize(width: 289, height: 260), CGSize(width: 350, height: 300),
                      CGSize(width: 220, height: 200)])
    @MainActor func expandedPadKeepsSpeedControls(_ size: CGSize) throws {
        let sizing = try #require(FloatingJoystick.Sizing(width: size.width, height: size.height,
                                                          expanded: true, advanced: true))
        #expect(sizing.showsSpeedSlider)
        #expect(sizing.diameter >= 96)
        let occupiedWidth = sizing.diameter + 70 + (sizing.speedSliderBelow ? 0 : sizing.sliderWidth + 10)
        let occupiedHeight = sizing.diameter + 16 + (sizing.speedSliderBelow ? 44 : 0)
        #expect(occupiedWidth <= size.width)
        #expect(occupiedHeight <= size.height)
    }

    @Test @MainActor func padSizingKeepsSliderBesideOrBelowWhenSpacePermits() throws {
        let compact = try #require(FloatingJoystick.Sizing(width: 180, height: 40, expanded: false, advanced: true))
        #expect(compact.diameter == 36)
        #expect(!compact.showsSpeedSlider)

        let compactWithSlider = try #require(FloatingJoystick.Sizing(width: 234, height: 46, expanded: false, advanced: true))
        #expect(compactWithSlider.diameter == 36)
        #expect(compactWithSlider.showsSpeedSlider && !compactWithSlider.speedSliderBelow)

        let narrow = try #require(FloatingJoystick.Sizing(width: 180, height: 180, expanded: false, advanced: true))
        #expect(narrow.diameter >= 96)
        #expect(narrow.showsSpeedSlider && narrow.speedSliderBelow)

        let wide = try #require(FloatingJoystick.Sizing(width: 320, height: 180, expanded: false, advanced: true))
        #expect(wide.diameter == FloatingJoystick.regularDiameter)
        #expect(wide.showsSpeedSlider && !wide.speedSliderBelow)

        let expanded = try #require(FloatingJoystick.Sizing(width: 350, height: 300, expanded: true, advanced: true))
        #expect(expanded.diameter == 184)
        #expect(expanded.showsSpeedSlider && !expanded.speedSliderBelow)

        let expandedNarrow = try #require(FloatingJoystick.Sizing(width: 250, height: 300, expanded: true, advanced: true))
        #expect(expandedNarrow.diameter == 180)
        #expect(expandedNarrow.showsSpeedSlider && expandedNarrow.speedSliderBelow)

        let basic = try #require(FloatingJoystick.Sizing(width: 350, height: 300, expanded: true, advanced: false))
        #expect(basic.diameter == FloatingJoystick.expandedDiameter)
        #expect(!basic.showsSpeedSlider)
        #expect(JoystickMath.magnitude(dx: 1, dy: 1, radius: 0) == 0)
        #expect(JoystickMath.magnitude(dx: 1, dy: 1, radius: -1) == 0)
    }

    @Test(arguments: [true, false])
    @MainActor func losingPadSpaceClearsLockedMovement(losesHeight: Bool) async throws {
        let (model, _, control) = makeSession()
        await model.teleport(to: spot)
        let mounted = FloatingJoystick.Sizing(width: 320, height: 180, expanded: false, advanced: true)
        try #require(mounted != nil)
        model.setJoystickActive(mounted != nil)
        model.setStick(heading: 0, magnitude: 1)
        model.setLocked(true)
        model.releaseStick()
        #expect(model.magnitude == 1)
        let loop = try #require(model.moveTask)

        let resized = FloatingJoystick.Sizing(width: losesHeight ? 320 : 100,
                                              height: losesHeight ? 39 : 180, expanded: false, advanced: true)
        #expect(resized == nil)
        model.setJoystickActive(resized != nil)
        #expect(loop.isCancelled)
        await loop.value
        await model.tick()
        #expect(control.setCount == 1)
        #expect(!model.canMoveStick && !model.isLocked)
        #expect(model.magnitude == 0 && model.actualSpeed == 0 && model.moveTask == nil)
    }

    @Test @MainActor func tickLoopIsCancelledWhenSessionIsReleased() async throws {
        let loop: Task<Void, Never>
        do {
            let model = makeSession().0
            await model.teleport(to: spot)
            model.setJoystickActive(true)
            model.setStick(heading: 0, magnitude: 1)
            loop = try #require(model.moveTask)
        }
        #expect(await waitUntil { loop.isCancelled })
    }
}

/// Locations at different distances from FakeLocator's start spot at (10, 20).
let nearby = Coordinate(latitude: 10.01, longitude: 20)       // ~1.1 km from home
let doorstep = Coordinate(latitude: 10.0000001, longitude: 20)
let veryNear = Coordinate(latitude: 10.0002, longitude: 20)   // ~22 m from home
let farAway = Coordinate(latitude: 50, longitude: 20)         // thousands of km

enum GoHomeInterruption: CaseIterable, Sendable {
    case stopOrCancel, restore, teleport
}

@MainActor
@Suite struct GoHomeTests {
    @Test(arguments: GoHomeInterruption.allCases)
    func confirmationOpensWhilePlanningAndCanBeDismissed(_ interruption: GoHomeInterruption) async throws {
        let planner = SlowPlanner()
        let planning = Suspension()
        planner.planning = planning
        let (model, _, control) = makeSession(planner: planner)
        model.settings.followRealRoads = true
        await model.teleport(to: nearby, name: nil)
        model.requestGoHome()
        #expect(model.goHomePhase == .planning)
        #expect(model.pendingRoute == nil)
        let task = try #require(model.planTask)
        await planning.waitForEntry()
        await model.confirmGoHome()
        #expect(model.goHomePhase == .planning)
        #expect(model.state == .idle)

        switch interruption {
        case .stopOrCancel: model.cancelGoHomeDialog()
        case .restore: await model.restore()
        case .teleport: await model.teleport(to: spot, name: nil)
        }
        #expect(task.isCancelled)
        planning.resume()
        await task.value
        #expect(planner.planWasCancelled)
        #expect(model.goHomePhase == .idle && model.pendingRoute == nil)
        #expect(model.state == .idle)
        #expect(control.clearCount == (interruption == .restore ? 1 : 0))
        #expect(model.isFaking == (interruption != .restore))
        if interruption == .teleport { #expect(model.current == spot) }
    }

    @Test(arguments: GoHomeInterruption.allCases)
    func interruptingTheFinalWritePreventsLateAutoRestore(_ interruption: GoHomeInterruption) async throws {
        let control = ControlledLocation()
        let locator = FakeLocator()
        let home = try #require(locator.result)
        let defaults = makeDefaults()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                                 settings: AppSettings(defaults: defaults), planner: SlowPlanner())
        await model.teleport(to: doorstep, name: nil)
        let write = Suspension()
        control.write = write
        model.requestGoHome()
        await model.planTask?.value
        await model.confirmGoHome()
        await write.waitForEntry()
        #expect(model.current == doorstep && control.location == doorstep)

        let replacement = Task {
            switch interruption {
            case .stopOrCancel: await model.stop()
            case .restore: await model.restore()
            case .teleport: await model.teleport(to: spot, name: nil)
            }
        }
        #expect(await waitUntil { model.goHomePhase == .idle })
        #expect(control.clearCount == 0 && control.location == doorstep)
        write.resume()
        await replacement.value

        let expected: Coordinate?
        switch interruption {
        case .stopOrCancel: expected = home
        case .restore: expected = nil
        case .teleport: expected = spot
        }
        #expect(model.goHomePhase == .idle)
        #expect(model.current == expected && control.location == expected)
        #expect(control.clearCount == (interruption == .restore ? 1 : 0))
        #expect(model.startSpots.startSpot == (interruption == .restore ? nil : home))
        #expect(locator.reads == 1)
    }

    @Test func failedLocationWritesKeepFakeStateAndStartSpotConsistent() async {
        let control = ControlledLocation()
        let locator = FakeLocator()
        let defaults = makeDefaults()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                                 settings: AppSettings(defaults: defaults), planner: SlowPlanner())

        control.failSet = true
        await model.teleport(to: nearby, name: nil)
        #expect(!model.isFaking && model.startSpots.startSpot == nil)

        control.failSet = false
        await model.teleport(to: nearby, name: nil)
        #expect(locator.reads == 2)
        model.requestGoHome()
        await model.planTask?.value
        control.failSet = true
        await model.confirmGoHome()
        #expect(await waitUntil { model.goHomePhase == .idle })
        #expect(control.clearCount == 0)
        #expect(model.current == nearby && model.isFaking && model.goHomePhase == .idle)
        #expect(model.message != nil)

        control.failClear = true
        await model.restore()
        #expect(model.current == nearby && model.isFaking && model.startSpots.startSpot != nil)
        #expect(model.message != nil)

        control.failClear = false
        await model.restore()
        #expect(!model.isFaking && model.startSpots.startSpot == nil)
    }

    @Test func confirmRequired() async {
        let (m, _, _) = makeSession()
        await m.teleport(to: nearby, name: "A")
        await m.confirmGoHome()                       // without request: nothing
        #expect(m.goHomePhase == .idle)
        m.requestGoHome()
        await m.planTask?.value
        #expect(m.goHomePhase == .confirming)
        m.cancelGoHomeDialog()                  // Cancel
        await m.confirmGoHome()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
    }
    @Test func etaAndDistanceText() async {
        let (m, _, _) = makeSession()
        m.settings.followRealRoads = true
        await m.teleport(to: nearby, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        #expect(m.homeETAText == "10 min")
        #expect(m.homeDistanceText == "0.7 mi")
        m.settings.unit = .kmh
        #expect(m.homeDistanceText == "1.1 km")
        #expect(formatDuration(42) == "1 min")
        #expect(formatDuration(4000) == "1 h 7 min")
    }
    @Test func tooFarSaysUseRestore() async {
        let (m, _, control) = makeSession()
        await m.teleport(to: farAway, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        #expect(m.goHomePhase == .idle)
        #expect(m.message?.contains("Restore") == true)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
    }
    @Test func nearHomeStillRequiresConfirmation() async {
        let (m, _, control) = makeSession()
        await m.teleport(to: veryNear, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        #expect(m.goHomePhase == .confirming)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
        await m.restore()
        #expect(control.clearCount == 1)
    }
    @Test func exactStartStillConfirmsAndCanFinish() async throws {
        let planner = FakePlanner()
        let (model, locator, control) = makeSession(planner: planner)
        model.settings.followRealRoads = false
        await model.teleport(to: try #require(locator.result), name: nil)

        model.requestGoHome()
        await model.planTask?.value
        #expect(model.goHomePhase == .confirming)
        #expect(model.pendingRoute?.distanceMeters == 0)
        #expect(model.homePlanNote == "This is a straight-line estimate.")
        #expect(control.clearCount == 0)
        #expect(await planner.calls == 0)

        await model.confirmGoHome()
        #expect(await waitUntil { !model.isFaking })
        #expect(control.clearCount == 1)
        #expect(!model.isFaking)
    }

    @Test func savedHomeArrivalHoldsTheAcknowledgedFix() async throws {
        let (model, locator, control) = makeSession()
        let savedHome = Coordinate(latitude: 10, longitude: 20.000001)
        model.settings.home = SavedHome(coordinate: savedHome, name: "Saved address")
        await model.teleport(to: doorstep)
        model.requestGoHome()
        await model.planTask?.value
        try #require(model.goHomeIsSavedHome)
        // The arrival action follows the confirmed target even if settings change during the drive.
        model.settings.home = nil
        await model.confirmGoHome()
        #expect(await waitUntil { model.goHomePhase == .idle })
        #expect(model.state == .idle)
        #expect(model.isFaking && !model.isLocationUncertain)
        #expect(model.current == savedHome && control.lastLocation == savedHome)
        #expect(model.placeName == "Home")
        #expect(control.clearCount == 0)
        #expect(model.startSpots.startSpot == locator.result)
    }

    @Test func autoRestoreOnArrivalAtStartSpot() async {
        let (m, _, control) = makeSession()
        await m.teleport(to: doorstep, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        await m.confirmGoHome()
        #expect(m.state == .playing(.phone(udid: PhoneLocationService.udid)))
        #expect(await waitUntil { !m.isFaking })
        #expect(m.startSpots.startSpot == nil)
        #expect(control.clearCount == 1)
    }
    @Test func noAutoRestoreWithoutArrival() async throws {
        let (m, _, control) = makeSession()
        await m.teleport(to: nearby, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        #expect(control.clearCount == 0)       // planning/confirming never restores
        m.cancelGoHomeDialog()
        #expect(m.isFaking && control.clearCount == 0)
        m.requestGoHome()
        await m.planTask?.value
        await m.confirmGoHome()
        #expect(m.goHomePhase == .driving)
        #expect(m.state == .playing(.phone(udid: PhoneLocationService.udid)))
        await m.stop()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
        #expect(m.startSpots.startSpot != nil)
    }
}

@MainActor
@Suite struct RoadConsentTests {
    @Test func goHomeUsesStraightLinesUntilRoadsAreAllowed() async {
        let planner = SlowPlanner()
        let (m, _, _) = makeSession(planner: planner)
        #expect(m.settings.realRoadsChoice == nil)
        await m.teleport(to: nearby, name: "A")
        m.requestGoHome()
        await m.planTask?.value
        #expect(planner.planCalls == 0)
        #expect(m.pendingRoute?.source == .straightLine)
        m.cancelGoHomeDialog()
        m.settings.followRealRoads = true
        m.requestGoHome()
        await m.planTask?.value
        #expect(planner.planCalls == 1)
        #expect(m.pendingRoute?.source == .roads)
    }
    @Test func onlinePlannerOnlyWhenAllowed() async throws {
        let fake = FakePlanner()
        let (session, _, _) = makeSession(planner: fake)
        session.settings.followRealRoads = false
        let r1 = try await session.planRoute(mode: .drive, waypoints: [nearby, veryNear])
        #expect(await fake.calls == 0)
        #expect(r1.source == .straightLine)
        session.settings.followRealRoads = true
        let r2 = try await session.planRoute(mode: .drive, waypoints: [nearby, veryNear])
        #expect(await fake.calls == 1)
        #expect(r2.expectedDuration == 42)
    }
    @Test func failureShowsStraightLineEstimate() async {
        let (model, _, _) = makeSession(planner: FailingPlanner())
        model.settings.followRealRoads = true
        await model.teleport(to: nearby, name: nil)
        model.requestGoHome()
        await model.planTask?.value
        #expect(model.goHomePhase == .confirming)
        #expect(model.pendingRoute?.source == .straightLine)
        #expect(!model.homeDistanceText.isEmpty && !model.homeETAText.isEmpty)
        #expect(model.homePlanNote?.contains("Real roads were unavailable") == true)
    }
    @Test func consentObjectFollowsSetting() {
        let defaults = makeDefaults()
        let s = AppSettings(defaults: defaults)
        #expect(!s.followRealRoads)
        #expect(s.realRoadsChoice == nil)
        s.followRealRoads = false
        #expect(!s.followRealRoads)
        #expect(AppSettings(defaults: defaults).realRoadsChoice == false)
        s.followRealRoads = true
        #expect(AppSettings(defaults: defaults).followRealRoads)
        s.advancedControls = true; s.manualBars = 2
        #expect(s.signalSetting == .manual(.two))
        s.advancedControls = false
        #expect(s.signalSetting == .auto)
    }
}

@MainActor
@Suite struct StartAdmissionTests {
    @Test(arguments: [false, true])
    func startBehindQueuedRestoreDoesNotReapplySimulation(ambient: Bool) async {
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let session = PhoneSession(control: control, startSpots: StartSpotStore(locator: FakeLocator(), defaults: defaults),
                                   settings: AppSettings(defaults: defaults), planner: SlowPlanner())
        let write = Suspension()
        control.write = write
        let teleport = Task { await session.teleport(to: nearby, name: nil) }
        await write.waitForEntry()

        var restoreRequested = false
        let restore = Task {
            restoreRequested = true
            await session.restore()
        }
        #expect(await waitUntil { restoreRequested })
        #expect(!session.isRestoring)
        let draft = RouteTab.makeDraft(for: session)
        #expect(!draft.load(mode: .drive, points: [nearby, veryNear]))

        var startRequested = false
        let start = Task {
            startRequested = true
            if ambient {
                let corner = Coordinate(latitude: nearby.latitude, longitude: nearby.longitude + 0.001)
                let house = HouseArea(outline: [nearby, veryNear, corner], bedroom: nil, activityLevel: 3)
                await session.startAmbient(plan: .house(house), settings: MovementSettings())
            } else {
                await session.start(route: makeRoute(nearby, veryNear), settings: MovementSettings())
            }
        }
        #expect(await waitUntil { startRequested })
        write.resume()
        await teleport.value
        await restore.value
        await start.value

        #expect(!session.isFaking)
        #expect(session.playingRoute == nil && session.playingAmbient == nil)
        #expect(control.location == nil)
        await session.stop()
    }
}
