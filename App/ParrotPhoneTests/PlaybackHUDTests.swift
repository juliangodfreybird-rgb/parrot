import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
@Suite struct PlaybackHUDTests {
    private let end = Coordinate(latitude: 1, longitude: 2.1)

    @Test func liveSpeedPercentChangesPlayerSamples() async throws {
        let (session, _, _) = makeSession()
        session.settings.advancedControls = true
        await session.start(route: makeRoute(spot, end), settings: MovementSettings())
        #expect(await waitUntil { (session.sample?.speedMps ?? 0) > 5 })
        let initialSpeed = try #require(session.sample?.speedMps)

        var movement = session.movement
        movement.speedPercent = 10
        await session.pause()
        session.updateMovement(movement)
        await session.resume()
        #expect(await waitUntil { (session.sample?.speedMps ?? .infinity) < initialSpeed / 2 })
        await session.stop()
    }

    @Test func advancedOffForcesAutomaticMovementAtStartAndDuringPlayback() async {
        let (session, _, _) = makeSession()
        let custom = MovementSettings(speedPercent: 10, signal: .manual(.four))
        await session.start(route: makeRoute(spot, end), settings: custom)
        #expect(session.movement.speedPercent == 100)
        #expect(session.movement.signal == .auto)
        #expect(await waitUntil {
            session.sample?.signalLevel == .three && (session.sample?.speedMps ?? 0) > 5
        })

        session.settings.advancedControls = true
        #expect(await waitUntil {
            session.sample?.signalLevel == .four && (session.sample?.speedMps ?? .infinity) < 4
        })
        session.settings.advancedControls = false
        #expect(session.movement.speedPercent == 100)
        #expect(session.movement.signal == .auto)
        #expect(await waitUntil({
            session.sample?.signalLevel == .three && (session.sample?.speedMps ?? 0) > 5
        }, timeout: .seconds(10)))
        session.settings.advancedControls = true
        #expect(session.movement.speedPercent == 10)
        #expect(session.movement.signal == .manual(.four))
        #expect(await waitUntil {
            session.sample?.signalLevel == .four && (session.sample?.speedMps ?? .infinity) < 4
        })
        await session.stop()
    }

    @Test func finishedRouteRejectsLiveSpeedChanges() async {
        let (session, _, _) = makeSession()
        session.settings.advancedControls = true
        let nearby = Coordinate(latitude: spot.latitude, longitude: spot.longitude + 0.00001)
        await session.start(route: makeRoute(spot, nearby, seconds: 1),
                            settings: MovementSettings(gpsWobble: false, speedPercent: 150))
        #expect(await waitUntil {
            if case .finished = session.state { return true }
            return false
        })
        #expect(!session.canAdjustPlaybackMovement)
        session.setSpeedPercent(200)
        #expect(session.movement.speedPercent == 150)
        await session.stop()
    }

    #if DEBUG
    @Test func demoSettingsUseFreshDefaults() throws {
        let live = UserDefaults.standard
        let previousAdvanced = live.object(forKey: "advanced") as? Bool
        let previousRoads = live.object(forKey: "followRealRoads") as? Bool
        let demoDefaults = ParrotPhoneApp.settingsDefaults(demo: true)
        try #require(demoDefaults !== live)
        let demo = AppSettings(defaults: demoDefaults)
        demo.advancedControls = true
        demo.followRealRoads = true

        #expect(live.object(forKey: "advanced") as? Bool == previousAdvanced)
        #expect(live.object(forKey: "followRealRoads") as? Bool == previousRoads)
        let nextDemo = AppSettings(defaults: ParrotPhoneApp.settingsDefaults(demo: true))
        #expect(!nextDemo.advancedControls)
        #expect(nextDemo.realRoadsChoice == nil)
    }
    #endif

    @Test func heldPercentStepsAccelerateAtOneAndTwoSeconds() {
        #expect(PercentRepeat.initialDelay == .milliseconds(350))
        let first = PercentRepeat.step(after: PercentRepeat.initialDelay)
        #expect(first.amount == 1)
        #expect(first.delay == .milliseconds(160))
        let faster = PercentRepeat.step(after: .seconds(1))
        #expect(faster.amount == 1)
        #expect(faster.delay == .milliseconds(70))
        let fastest = PercentRepeat.step(after: .seconds(2))
        #expect(fastest.amount == 3)
        #expect(fastest.delay == .milliseconds(25))
    }
}
