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
        session.settings.manualBars = SignalLevel.four.rawValue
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
        await session.stop()
    }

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
