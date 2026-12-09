import AVFoundation
import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
private final class TestKeepAliveRuntime: KeepAliveRuntime {
    var starts = 0
    var stops = 0
    var permissions = 0
    var immediateNotifications = 0
    var pendingDelay: TimeInterval?
    var wake: (@MainActor () -> Void)?

    func start(wake: @escaping @MainActor () -> Void) {
        starts += 1
        self.wake = wake
    }

    func stop() {
        stops += 1
        wake = nil
    }

    func requestNotifications() { permissions += 1 }

    func scheduleInterruptionNotification(after seconds: TimeInterval?) {
        if let seconds { pendingDelay = seconds }
        else { immediateNotifications += 1 }
    }

    func cancelScheduledNotification() { pendingDelay = nil }
}

@MainActor
@Suite struct KeepAliveTests {
    @Test func startsOnlyAfterSuccessfulFakeAndStopsAfterRestore() async {
        let runtime = TestKeepAliveRuntime()
        let keepAlive = KeepAlive(runtime: runtime)
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let locator = FakeLocator()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults),
                               keepAlive: keepAlive)

        model.setBackgrounded(true)
        model.setBackgrounded(false)
        #expect(runtime.starts == 0 && runtime.permissions == 0 && runtime.pendingDelay == nil)
        control.failSet = true
        await model.teleport(to: spot, name: nil)
        #expect(runtime.starts == 0 && runtime.permissions == 0)

        control.failSet = false
        await model.teleport(to: spot, name: nil)
        await model.teleport(to: nearby, name: nil)
        #expect(runtime.starts == 1 && runtime.permissions == 1)
        #expect(locator.reads == 2)

        model.setBackgrounded(true)
        #expect(runtime.pendingDelay == 16)
        control.failClear = true
        await model.restore()
        #expect(model.isFaking && runtime.stops == 0 && runtime.pendingDelay == 16)

        control.failClear = false
        await model.restore()
        #expect(!model.isFaking && runtime.stops == 1 && runtime.pendingDelay == nil)
        #expect(runtime.wake == nil && runtime.immediateNotifications == 0)

        model.setBackgrounded(false)
        await model.teleport(to: spot, name: nil)
        #expect(runtime.starts == 2 && runtime.permissions == 1)
        await model.restore()
    }

    @Test func restoreWaitsForAnInFlightResend() async throws {
        let runtime = TestKeepAliveRuntime()
        var time = ContinuousClock().now
        let keepAlive = KeepAlive(runtime: runtime, now: { time })
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let locator = FakeLocator()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults),
                               keepAlive: keepAlive)
        await model.teleport(to: spot, name: nil)

        let write = Suspension()
        control.write = write
        let wake = try #require(runtime.wake)
        time += .seconds(4)
        wake()
        await write.waitForEntry()

        let restore = Task { await model.restore() }
        #expect(await waitUntil { model.isRestoring })
        #expect(control.clearCount == 0)
        write.resume()
        await restore.value

        time += .seconds(4)
        wake()
        #expect(control.clearCount == 1 && control.location == nil && !model.isFaking)
        #expect(runtime.wake == nil && locator.reads == 1)
    }

    @Test func missedHeartbeatClearsTheSessionAfterAnInFlightTeleport() async {
        let runtime = TestKeepAliveRuntime()
        var time = ContinuousClock.now
        let keepAlive = KeepAlive(runtime: runtime, now: { time })
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let locator = FakeLocator()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults),
                               keepAlive: keepAlive)
        await model.teleport(to: spot, name: nil)
        let write = Suspension()
        control.write = write
        let teleport = Task { await model.teleport(to: nearby, name: nil) }
        await write.waitForEntry()

        model.setBackgrounded(true)
        time += .seconds(16)
        model.setBackgrounded(false)
        for _ in 0..<10 { await Task.yield() }
        let deadline = ContinuousClock.now + .seconds(1)
        write.resume()
        await teleport.value
        while model.isFaking, ContinuousClock.now < deadline { await Task.yield() }

        #expect(control.clearCount == 1 && control.location == nil && !model.isFaking)
        #expect(runtime.starts == 1 && runtime.stops == 1 && locator.reads == 1)
    }

    @Test func failedWriteKeepsResourcesAndPreservesTheOriginalStartSpot() async {
        let runtime = TestKeepAliveRuntime()
        let keepAlive = KeepAlive(runtime: runtime)
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let locator = FakeLocator()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults),
                               keepAlive: keepAlive)
        await model.teleport(to: spot, name: nil)
        model.setBackgrounded(true)

        control.failSet = true
        await model.teleport(to: nearby, name: nil)
        #expect(runtime.stops == 0 && runtime.wake != nil && runtime.pendingDelay == 16)
        #expect(model.startSpots.startSpot == locator.result && model.isFaking)

        control.failSet = false
        await model.teleport(to: nearby, name: nil)
        #expect(locator.reads == 1 && runtime.starts == 1)
        await model.restore()
    }

    @Test func ambientPlaybackStartsKeepAliveAndStopHoldsTheFirstFake() async {
        let runtime = TestKeepAliveRuntime()
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let locator = FakeLocator()
        let session = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                                   settings: AppSettings(defaults: defaults), keepAlive: KeepAlive(runtime: runtime))
        let house = HouseArea(outline: [
            spot, spot.moved(meters: 10, heading: 90),
            spot.moved(meters: 14, heading: 45), spot.moved(meters: 10, heading: 0)
        ])

        await session.startAmbient(plan: .house(house), settings: MovementSettings())
        #expect(session.state == .playing(.phone(udid: PhoneLocationService.udid)))
        #expect(runtime.starts == 1)
        #expect(await waitUntil { session.isFaking && session.ambientActivity != nil })
        #expect(locator.reads == 1 && session.startSpots.startSpot == locator.result)

        await session.pause()
        #expect(session.state == .paused(.phone(udid: PhoneLocationService.udid)))
        await session.resume()
        #expect(session.state == .playing(.phone(udid: PhoneLocationService.udid)))
        await session.stop()
        #expect(session.state == .idle && session.current == control.location && session.isFaking)
        #expect(runtime.stops == 0 && control.clearCount == 0)

        await session.teleport(to: nearby)
        #expect(locator.reads == 1 && runtime.starts == 1)
        await session.restore()
        #expect(runtime.stops == 1 && control.clearCount == 1 && session.startSpots.startSpot == nil)
    }

    @Test func timedPlanHandsOffWhileBackgroundedUsingTheSameKeepAlive() async throws {
        let runtime = TestKeepAliveRuntime()
        let control = ControlledLocation()
        let defaults = makeDefaults()
        let startSpots = StartSpotStore(locator: FakeLocator(), defaults: defaults)
        let session = PhoneSession(control: control, startSpots: startSpots, settings: AppSettings(defaults: defaults),
                                   keepAlive: KeepAlive(runtime: runtime),
                                   assistantStepDuration: { _ in .milliseconds(150) })
        session.setBackgrounded(true)
        try session.startAssistantPlan([
            AssistantStep(setup: .teleport(.init(name: "First", coordinate: spot)), minutes: 1),
            AssistantStep(setup: .teleport(.init(name: "Second", coordinate: nearby)), minutes: 1)
        ])

        #expect(await waitUntil { !session.isRunningAssistantPlan })
        #expect(control.writes == [spot, nearby])
        #expect(runtime.starts == 1 && runtime.stops == 0 && runtime.pendingDelay == 16)
        await session.restore()
        #expect(runtime.stops == 1 && runtime.pendingDelay == nil)
    }

    @Test func locationWakeUsesFourSecondCadenceAndIgnoresCallbacksAfterStop() async throws {
        let runtime = TestKeepAliveRuntime()
        var time = ContinuousClock().now
        let keepAlive = KeepAlive(runtime: runtime, now: { time })
        let resent = Suspension()
        var sends = 0
        keepAlive.start(resend: {
            sends += 1
            await resent.pause()
        }, interrupted: {})
        let wake = try #require(runtime.wake)

        time += .seconds(3)
        wake()
        #expect(sends == 0)
        time += .seconds(1)
        wake()
        await resent.waitForEntry()
        time += .seconds(4)
        wake()
        #expect(sends == 1)
        keepAlive.stop()
        resent.resume()
        wake()
        #expect(sends == 1)
    }

    @Test func audioInterruptionPolicyKeepsResendingAndResumesOnEnd() {
        #expect(KeepAliveAudioInterruptionAction.forType(AVAudioSession.InterruptionType.began.rawValue) == .keepResending)
        // The end decision takes only the event type, independent of the shouldResume hint.
        #expect(KeepAliveAudioInterruptionAction.forType(AVAudioSession.InterruptionType.ended.rawValue) == .resumeAudio)
        #expect(KeepAliveAudioInterruptionAction.forType(UInt.max) == nil)
    }

    @Test func stalledForegroundResendStopsKeepAliveWithoutStartingAnotherWrite() async throws {
        let runtime = TestKeepAliveRuntime()
        var time = ContinuousClock().now
        let keepAlive = KeepAlive(runtime: runtime, now: { time })
        let write = Suspension()
        var sends = 0
        var interruptions = 0
        keepAlive.start(resend: {
            sends += 1
            await write.pause()
        }, interrupted: { interruptions += 1 })
        let wake = try #require(runtime.wake)
        time += .seconds(4)
        wake()
        await write.waitForEntry()

        time += .seconds(16)
        wake()
        #expect(sends == 1 && interruptions == 1 && runtime.stops == 1 && runtime.wake == nil)
        write.resume()
        wake()
        #expect(sends == 1 && interruptions == 1)
    }

    @Test func returningBeforeWatchdogCancelsItAndMissingDeadlineStopsSession() {
        let runtime = TestKeepAliveRuntime()
        var time = ContinuousClock().now
        let keepAlive = KeepAlive(runtime: runtime, now: { time })
        var interruptions = 0
        keepAlive.start(resend: {}, interrupted: { interruptions += 1 })

        keepAlive.setBackgrounded(true)
        time += .seconds(5)
        keepAlive.setBackgrounded(false)
        #expect(runtime.pendingDelay == nil && interruptions == 0)

        keepAlive.setBackgrounded(true)
        #expect(runtime.pendingDelay == 16)
        time += .seconds(17)
        keepAlive.setBackgrounded(false)
        #expect(interruptions == 1 && runtime.stops == 1)
        #expect(runtime.immediateNotifications == 0)
    }
}
