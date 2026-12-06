import Foundation
import Testing
@testable import ParrotPhone

@MainActor
final class FakeLocator: OneShotLocator {
    var reads = 0
    var result: Coordinate? = Coordinate(latitude: 10, longitude: 20)
    func currentLocation() async -> Coordinate? { reads += 1; return result }
}

@MainActor
final class SlowDriver: DriveSimulator {
    var arrives: Bool
    init(arrives: Bool) { self.arrives = arrives }
    func estimatedSeconds(from: Coordinate, to: Coordinate) -> Double { 600 }
    func drive(from: Coordinate, to: Coordinate, update: @MainActor (Coordinate) async -> Void) async throws {
        await update(to)
        if !arrives { try await Task.sleep(for: .seconds(3600)) }
    }
}

@MainActor
func makeDefaults() -> UserDefaults {
    let d = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
    return d
}

@MainActor
func makeModel(arrives: Bool = true, defaults: UserDefaults = makeDefaults(), locator: FakeLocator = FakeLocator())
    -> (PhoneModel, FakeLocator, MockPhoneLocationControl) {
    let control = MockPhoneLocationControl()
    let m = PhoneModel(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                       driver: SlowDriver(arrives: arrives), settings: AppSettings(defaults: defaults))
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

@MainActor
@Suite struct GoHomeTests {
    @Test func confirmRequired() async {
        let (m, _, _) = makeModel()
        await m.teleport(to: spot, name: "A")
        m.confirmGoHome()                       // without request: nothing
        #expect(m.goHomePhase == .idle)
        m.requestGoHome()
        #expect(m.goHomePhase == .confirming)
        m.cancelGoHomeDialog()
        m.confirmGoHome()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
    }
    @Test func autoRestoreOnArrival() async {
        let (m, _, control) = makeModel(arrives: true)
        await m.teleport(to: spot, name: "A")
        m.requestGoHome(); m.confirmGoHome()
        await m.waitForDrive()
        #expect(!m.isFaking)
        #expect(m.startSpots.startSpot == nil)
        #expect(control.clearCount == 1)
    }
    @Test func stopDoesNotRestore() async {
        let (m, _, control) = makeModel(arrives: false)
        await m.teleport(to: spot, name: "A")
        m.requestGoHome(); m.confirmGoHome()
        #expect(m.goHomePhase == .driving)
        m.stopDrive()
        await m.waitForDrive()
        #expect(m.goHomePhase == .idle)
        #expect(m.isFaking)
        #expect(control.clearCount == 0)
        #expect(m.startSpots.startSpot != nil)
    }
}
