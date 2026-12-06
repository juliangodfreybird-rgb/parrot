import Foundation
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
    var interruption: (@MainActor () -> Void)?

    func start(wake: @escaping @MainActor () -> Void, interrupted: @escaping @MainActor () -> Void) {
        starts += 1
        self.wake = wake
        interruption = interrupted
    }

    func stop() {
        stops += 1
        wake = nil
        interruption = nil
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
        let model = PhoneModel(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               driver: SlowDriver(arrives: true), settings: AppSettings(defaults: defaults),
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
        #expect(model.isFaking && runtime.stops == 0)

        control.failClear = false
        await model.restore()
        #expect(!model.isFaking && runtime.stops == 1 && runtime.pendingDelay == nil)
        #expect(runtime.wake == nil && runtime.immediateNotifications == 0)

        model.setBackgrounded(false)
        await model.teleport(to: spot, name: nil)
        #expect(runtime.starts == 2 && runtime.permissions == 1)
        await model.restore()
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

    @Test func audioInterruptionStopsResourcesAndPostsOnce() throws {
        let runtime = TestKeepAliveRuntime()
        let keepAlive = KeepAlive(runtime: runtime)
        var interruptions = 0
        keepAlive.start(resend: {}, interrupted: { interruptions += 1 })
        let interrupt = try #require(runtime.interruption)
        keepAlive.setBackgrounded(true)

        interrupt()
        interrupt()
        #expect(interruptions == 1)
        #expect(runtime.stops == 1 && runtime.pendingDelay == nil)
        #expect(runtime.immediateNotifications == 1)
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
