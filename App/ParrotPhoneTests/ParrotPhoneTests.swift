import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
final class FakeLocator: OneShotLocator {
    var reads = 0
    var result: Coordinate? = Coordinate(latitude: 10, longitude: 20)
    func currentLocation() async -> Coordinate? { reads += 1; return result }
}

func makeRoute(_ from: Coordinate, _ to: Coordinate, seconds: Double = 600) -> PlannedRoute {
    PlannedRoute(mode: .drive, waypoints: [from, to], path: [from, to],
                 segments: [RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: nil)],
                 distanceMeters: from.distance(to: to), expectedDuration: seconds, source: .roads)
}

@MainActor
final class SlowDriver: DriveSimulator {
    var arrives: Bool
    var planCalls: [Bool] = []
    var planDelay = false
    init(arrives: Bool) { self.arrives = arrives }
    func plan(from: Coordinate, to: Coordinate, useRoads: Bool) async -> PlannedRoute {
        planCalls.append(useRoads)
        if planDelay { try? await Task.sleep(for: .seconds(3600)) }
        return makeRoute(from, to)
    }
    func play(route: PlannedRoute, settings: MovementSettings, update: @MainActor (Coordinate) async -> Void) async throws {
        await update(route.path.last!)
        if !arrives { try await Task.sleep(for: .seconds(3600)) }
    }
}

struct FakePlanner: RoutePlanner {
    let calls = Counter()
    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        calls.bump()
        return makeRoute(waypoints[0], waypoints[1], seconds: 42)
    }
}
final class Counter: @unchecked Sendable { private(set) var n = 0; func bump() { n += 1 } }

@MainActor
func makeDefaults() -> UserDefaults {
    let d = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
    return d
}

@MainActor
func makeModel(arrives: Bool = true, defaults: UserDefaults = makeDefaults(), locator: FakeLocator = FakeLocator(),
               driver: DriveSimulator? = nil)
    -> (PhoneModel, FakeLocator, MockPhoneLocationControl) {
    let control = MockPhoneLocationControl()
    let m = PhoneModel(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                       driver: driver ?? SlowDriver(arrives: arrives), settings: AppSettings(defaults: defaults))
    return (m, locator, control)
}

let spot = Coordinate(latitude: 1, longitude: 2)

@MainActor
@Suite struct StartSpotTests {
    @Test func noReadAtLaunch() {
        let (_, loc, _) = makeModel()
        #expect(loc.reads == 0)
    }
    @Test func oneReadPerRealToFake() async {
        let (m, loc, _) = makeModel()
        await m.teleport(to: spot, name: "A")
        #expect(loc.reads == 1)
        await m.teleport(to: Coordinate(latitude: 3, longitude: 4), name: "B")
        await m.teleport(to: spot, name: "C")
        #expect(loc.reads == 1)   // none while faking
        await m.restore()
        await m.teleport(to: spot, name: "D")
        #expect(loc.reads == 2)
    }
    @Test func clearedOnRestore() async {
        let (m, _, control) = makeModel()
        await m.teleport(to: spot, name: "A")
        #expect(m.startSpots.startSpot != nil)
        await m.restore()
        #expect(m.startSpots.startSpot == nil)
        #expect(control.clearCount == 1)
        #expect(!m.isFaking)
    }
    @Test func persisted() async {
        let d = makeDefaults()
        let (m, _, _) = makeModel(defaults: d)
        await m.teleport(to: spot, name: "A")
        let loc2 = FakeLocator()
        let reloaded = StartSpotStore(locator: loc2, defaults: d)
        #expect(reloaded.startSpot == Coordinate(latitude: 10, longitude: 20))
        await reloaded.beginFake()
        #expect(loc2.reads == 0)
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
    @Test @MainActor func tickMovesNorth() async {
        let (m, _, control) = makeModel()
        await m.teleport(to: spot, name: "A")
        m.setStick(heading: 0, magnitude: 1)
        await m.tick(dt: 1)
        m.releaseStick()
        #expect(m.current!.latitude > spot.latitude)
        #expect(control.setCount >= 2)
    }
}

/// A spot ~2 km from `spot`'s fake start: fake at `far`, home (start spot) at (10, 20) from FakeLocator.
let nearby = Coordinate(latitude: 10.01, longitude: 20)       // ~1.1 km from home
let veryNear = Coordinate(latitude: 10.0002, longitude: 20)   // ~22 m from home
let farAway = Coordinate(latitude: 50, longitude: 20)         // thousands of km

@MainActor
@Suite struct GoHomeTests {
    @Test func confirmRequired() async {
        let (m, _, _) = makeModel()
        await m.teleport(to: nearby, name: "A")
        m.confirmGoHome()                       // without request: nothing
        #expect(m.goHomePhase == .idle)
        await m.requestGoHome()
        #expect(m.goHomePhase == .confirming)
        m.cancelGoHomeDialog()                  // Cancel
        m.confirmGoHome()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
    }
    @Test func etaAndDistanceText() async {
        let (m, _, _) = makeModel()
        await m.teleport(to: nearby, name: "A")
        await m.requestGoHome()
        #expect(m.homeETAText == "10 min")
        #expect(m.homeDistanceText == "0.7 mi")
        m.settings.unit = .kmh
        #expect(m.homeDistanceText == "1.1 km")
        #expect(formatDuration(42) == "1 min")
        #expect(formatDuration(4000) == "1 h 7 min")
    }
    @Test func tooFarSaysUseRestore() async {
        let (m, _, control) = makeModel()
        await m.teleport(to: farAway, name: "A")
        await m.requestGoHome()
        #expect(m.goHomePhase == .idle)
        #expect(m.message?.contains("Restore") == true)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
    }
    @Test func nearHomeJustRestores() async {
        let (m, _, control) = makeModel()
        await m.teleport(to: veryNear, name: "A")
        await m.requestGoHome()
        #expect(m.goHomePhase == .idle)
        #expect(!m.isFaking)
        #expect(control.clearCount == 1)
    }
    @Test func autoRestoreOnArrival() async {
        let (m, _, control) = makeModel(arrives: true)
        await m.teleport(to: nearby, name: "A")
        await m.requestGoHome(); m.confirmGoHome()
        await m.waitForDrive()
        #expect(!m.isFaking)
        #expect(m.startSpots.startSpot == nil)
        #expect(control.clearCount == 1)
    }
    @Test func noAutoRestoreWithoutArrival() async {
        let (m, _, control) = makeModel(arrives: false)
        await m.teleport(to: nearby, name: "A")
        await m.requestGoHome()
        #expect(control.clearCount == 0)       // planning/confirming never restores
        m.cancelGoHomeDialog()
        #expect(m.isFaking && control.clearCount == 0)
        await m.requestGoHome(); m.confirmGoHome()
        #expect(m.goHomePhase == .driving)
        m.stopDrive()
        await m.waitForDrive()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
        #expect(m.startSpots.startSpot != nil)
    }
}

@MainActor
@Suite struct RoadConsentTests {
    @Test func consentSettingPassedAndDefaultOn() async {
        let driver = SlowDriver(arrives: true)
        let (m, _, _) = makeModel(driver: driver)
        #expect(m.settings.followRealRoads)     // default on
        await m.teleport(to: nearby, name: "A")
        await m.requestGoHome()
        m.cancelGoHomeDialog()
        m.settings.followRealRoads = false
        await m.requestGoHome()
        #expect(driver.planCalls == [true, false])
    }
    @Test func onlinePlannerOnlyWhenAllowed() async {
        let fake = FakePlanner()
        let sim = RoadDriveSimulator(online: fake, tick: 0)
        let r1 = await sim.plan(from: nearby, to: spot, useRoads: false)
        #expect(fake.calls.n == 0)
        #expect(r1.source == .straightLine)
        let r2 = await sim.plan(from: nearby, to: spot, useRoads: true)
        #expect(fake.calls.n == 1)
        #expect(r2.expectedDuration == 42)
    }
    @Test func failureFallsBackToStraightLine() async {
        struct Failing: RoutePlanner {
            func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
                throw ParrotError(code: "x", message: "no")
            }
        }
        let sim = RoadDriveSimulator(online: Failing(), tick: 0)
        let r = await sim.plan(from: nearby, to: spot, useRoads: true)
        #expect(r.source == .straightLine)
        #expect(r.path.count >= 2)
    }
    @Test func consentObjectFollowsSetting() {
        let s = AppSettings(defaults: makeDefaults())
        #expect(s.followRealRoads)
        s.followRealRoads = false
        #expect(!s.followRealRoads)
        s.advancedControls = true; s.manualBars = 2
        #expect(s.signalSetting == .manual(.two))
        s.advancedControls = false
        #expect(s.signalSetting == .auto)
    }
}
