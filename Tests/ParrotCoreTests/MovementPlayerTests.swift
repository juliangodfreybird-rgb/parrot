import Foundation
import Testing
@testable import ParrotCore

struct MovementPlayerTests {
    @Test func previewScalesTicksAndPreservesStateDuringPause() async throws {
        let service = MovementLocationFake()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: service, seed: 12) { clock.yield($0) }
        let route = movementTestRoute(mode: .walk, meters: 35)
        let target = PlaybackTarget.preview(timeScale: 100)
        var samples = player.samples.makeAsyncIterator()
        var states = player.stateUpdates.makeAsyncIterator()
        #expect(await states.next() == .idle)

        await player.start(route: route, settings: .init(gpsWobble: false), target: target)
        #expect(await states.next() == .playing(target))
        let start = try #require(await samples.next())
        #expect(start.elapsed == 0)
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        #expect(await tick())
        let first = try #require(await samples.next())
        #expect(first.elapsed == 10)
        #expect(first.distanceCoveredMeters > 0)

        await player.pause()
        #expect(await states.next() == .paused(target))
        #expect(await tick())
        #expect(await tick())
        #expect(await player.state == .paused(target))
        await player.resume()
        #expect(await states.next() == .playing(target))
        #expect(await tick())
        let resumed = try #require(await samples.next())
        #expect(resumed.elapsed == 20)
        #expect(resumed.distanceCoveredMeters > first.distanceCoveredMeters)

        for _ in 0..<10 {
            if await player.state == .finished(target) { break }
            #expect(await tick())
        }
        try #require(await player.state == .finished(target))
        let final = try #require(await samples.next())
        #expect(final.finished)
        #expect(final.onPath == route.path.last)
        #expect(await states.next() == .finished(target))
        #expect(await service.calls.isEmpty)
        await player.stop()
        #expect(await states.next() == .idle)
    }

    @Test func updatesWhilePausedApplyAfterResumeWithoutRestarting() async throws {
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 25) { clock.yield($0) }
        let target = PlaybackTarget.preview(timeScale: 100)
        let route = movementTestRoute(mode: .walk, meters: 500)
        var samples = player.samples.makeAsyncIterator()
        await player.start(route: route, settings: .init(gpsWobble: false), target: target)
        _ = await samples.next()
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        #expect(await tick())
        let before = try #require(await samples.next())
        await player.pause()
        await player.update(settings: .init(repeatMode: .loop, gpsWobble: false, speedPercent: 200))
        #expect(await player.state == .paused(target))
        await player.resume()
        #expect(await tick())
        let after = try #require(await samples.next())
        #expect(after.elapsed == before.elapsed + 10)
        #expect(after.distanceCoveredMeters > before.distanceCoveredMeters)
        #expect(after.speedMps > before.speedMps * 1.5)
        await player.stop()
    }

    @Test func detachingBeforeTheFirstTickFailsEvenWhilePaused() async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 12)
        let target = PlaybackTarget.phone(udid: "test-phone")
        await player.start(route: movementTestRoute(mode: .walk, meters: 500), settings: .init(), target: target)
        await player.pause()
        #expect(await player.state == .paused(target))
        let binding = await service.bindRouteLocation(udid: "test-phone")
        await player.handleEngineEvent(.sessionLost(udid: "test-phone", session: binding.session, reason: "USB detached"))
        await player.resume()
        guard case let .failed(error) = await player.state else {
            Issue.record("Expected paused playback to fail when its USB attachment detached.")
            return
        }
        #expect(error.code == "device_disconnected")
        #expect(await service.calls.isEmpty)
        await player.stop()
    }

    @Test func phoneHoldsACompletedRouteWithWobbleUntilStopped() async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 42)
        let route = movementTestRoute(mode: .drive, meters: 0.3)
        let target = PlaybackTarget.phone(udid: "test-phone")
        await player.start(route: route, settings: .init(), target: target)

        #expect(try await eventually { await service.calls.count >= 2 })
        #expect(await player.state == .finished(target))
        let calls = await service.calls
        try #require(calls.count >= 2)
        #expect(calls.allSatisfy { $0.udid == "test-phone" })
        #expect(calls[0].coordinate != calls[1].coordinate)
        #expect(calls[0].time.duration(to: calls[1].time) >= .milliseconds(1_700))
        let end = try #require(route.path.last)
        #expect(calls.allSatisfy { MovementGeodesy.distance(from: $0.coordinate, to: end) <= 15.000_001 })

        await player.stop()
        let countAtStop = await service.calls.count
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(await service.calls.count == countAtStop)
        #expect(await service.clearCount == 0)
        #expect(await player.state == .idle)
    }

    @Test func slowPhoneRequestSkipsTicksAndSurvivesPlaybackReplacement() async throws {
        let initialError = ParrotError(code: "old_failure", message: "The old send failed.")
        let service = MovementLocationFake(holdFirst: true, firstFailure: initialError)
        let player = RoutePlayer(locationService: service, seed: 19)
        let route = movementTestRoute(mode: .walk, meters: 500)
        await player.start(route: route, settings: .init(), target: .phone(udid: "old"))
        let started = try await eventually { await service.calls.count == 1 }
        #expect(started)
        try await Task.sleep(for: .milliseconds(1_150))
        #expect(await service.calls.count == 1)

        let replacement = PlaybackTarget.phone(udid: "new")
        let replacing = Task { await player.start(route: route, settings: .init(), target: replacement) }
        #expect(try await eventually { await service.fencedPhones == ["old"] })
        #expect(await service.calls.count == 1)
        await service.releaseFirst()
        await replacing.value

        #expect(try await eventually { await service.calls.count >= 2 })
        let calls = await service.calls
        #expect(calls.prefix(2).map(\.udid) == ["old", "new"])
        #expect(await service.maxInFlight == 1)
        #expect(await player.state == .playing(replacement))
        await player.stop()
    }

    @Test(arguments: [(false, false), (true, false), (true, true)])
    func quitRevokesAnUnsentBindAndFencesASentBind(sentBeforeQuit: Bool, bindReplyFails: Bool) async throws {
        let service = MovementLocationFake(delayFirstBind: sentBeforeQuit, bindReplyFails: bindReplyFails)
        let player = RoutePlayer(locationService: service)
        let starting = Task {
            await player.start(route: movementTestRoute(mode: .walk, meters: 500),
                               settings: .init(), target: .phone(udid: "test-phone"))
        }
        #expect(try await eventually { await service.bindIsWaiting })
        await player.invalidateForShutdown()
        await service.releaseBind()
        await starting.value
        await player.stop()

        #expect(await service.bindingFrames == (sentBeforeQuit ? ["test-phone"] : []))
        #expect(await service.fencedPhones == (sentBeforeQuit ? ["test-phone"] : []))
        #expect(await service.calls.isEmpty)
        #expect(await player.state == .idle)
    }

    @Test(arguments: [false, true])
    func stopAndReplacementBothRevokeAnUnsentBind(_ replace: Bool) async throws {
        let service = MovementLocationFake(delayFirstBind: false)
        let player = RoutePlayer(locationService: service)
        let route = movementTestRoute(mode: .walk, meters: 500)
        let starting = Task {
            await player.start(route: route, settings: .init(), target: .phone(udid: "old"))
        }
        #expect(try await eventually { await service.bindIsWaiting })
        let replacement = PlaybackTarget.preview(timeScale: 1)
        let invalidating = Task {
            if replace {
                await player.start(route: route, settings: .init(), target: replacement)
            } else {
                await player.stop()
            }
        }
        #expect(try await eventually { await service.waitingBindWasRevoked })
        await service.releaseBind()
        await starting.value
        await invalidating.value

        #expect(await service.bindingFrames.isEmpty)
        #expect(await service.fencedPhones.isEmpty)
        #expect(await player.state == (replace ? .playing(replacement) : .idle))
        await player.stop()
    }

    @Test func signalHoldInvalidatesAnUnclaimedFixAndRejectsItsIDAfterRecovery() throws {
        var delivery = RoutePlayer.Delivery.idle
        let beforeHold = Coordinate(latitude: 10, longitude: 20)
        let afterHold = Coordinate(latitude: 11, longitude: 21)
        let queued = delivery.offer(beforeHold, lagging: false, shouldReport: true)
        let stale = try #require(queued)

        #expect(delivery.offer(beforeHold, lagging: true, shouldReport: true) == nil)
        let claimedDuringHold = delivery.claim(stale)
        #expect(claimedDuringHold == nil)
        let recovered = delivery.offer(afterHold, lagging: false, shouldReport: true)
        let fresh = try #require(recovered)
        #expect(fresh.coordinate == afterHold)
        let claimedStaleAfterHold = delivery.claim(stale)
        #expect(claimedStaleAfterHold == nil)
        let claimedFresh = delivery.claim(fresh)
        let token = try #require(claimedFresh)

        #expect(delivery.offer(afterHold, lagging: true, shouldReport: true) == nil)
        #expect(token.isRevoked)
        #expect(delivery.offer(afterHold, lagging: false, shouldReport: true) == nil)
        guard case .sending(fresh.id, _) = delivery else {
            Issue.record("The signal hold must leave the claimed write under the fence.")
            return
        }
    }

    @Test func signalHoldRevokesAClaimedFixWaitingToSend() async throws {
        let service = MovementLocationFake(holdBeforeFirstSend: true)
        let player = RoutePlayer(locationService: service, seed: 5)
        let target = PlaybackTarget.phone(udid: "test")
        var samples = player.samples.makeAsyncIterator()
        await player.start(route: movementTestRoute(mode: .walk, meters: 500),
                           settings: .init(gpsWobble: false, signal: .manual(.one)), target: target)
        _ = await samples.next()
        let first = try #require(await samples.next())
        #expect(!first.lagging)
        #expect(try await eventually { await service.waitingToSend })
        let held = try #require(await samples.next())
        #expect(held.lagging)
        #expect(try await eventually { await service.waitingFixWasRevoked })
        await service.releaseBeforeSend()
        #expect(await service.calls.isEmpty)
        #expect(await player.state == .playing(target))

        await player.update(settings: .init(gpsWobble: false, signal: .manual(.four)))
        let recovered = try #require(await samples.next())
        #expect(!recovered.lagging)
        #expect(try await eventually { await service.completed == 1 })
        #expect(await service.calls.map(\.coordinate) == [recovered.reported])
        #expect(await service.fencedPhones.isEmpty)
        await player.stop()
    }

    @Test func majorHoldWaitsForAnAlreadySentWriteAndKeepsItsFullDuration() async throws {
        let route = movementTestRoute(mode: .walk, meters: 1_000)
        let settings = MovementSettings(gpsWobble: false, signal: .manual(.four))
        let earliest = route.distanceMeters / (route.mode.defaultSpeedMps * 1.09)
        let seed: UInt64 = try #require((1...100).first { seed in
            MovementSimulatorLag.schedule(expectedDuration: route.expectedDuration, earliestArrival: earliest,
                                          seed: seed, pass: 0).contains { $0.end - $0.start == 13 }
        })
        let spike = try #require(MovementSimulatorLag.schedule(expectedDuration: route.expectedDuration,
            earliestArrival: earliest, seed: seed, pass: 0).first)
        var routeWithoutSpikes = route
        routeWithoutSpikes.expectedDuration = 0
        var ordinarySignal = MovementSimulator(route: routeWithoutSpikes, settings: settings, seed: seed)
        let service = MovementLocationFake(holdFirst: true)
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: service, seed: seed, phoneClock: { tick in
            clock.yield(tick)
            try? await Task.sleep(for: .seconds(60))
        }, previewClock: { _ in })
        var samples = player.samples.makeAsyncIterator()
        var acknowledgements = player.acknowledgedFixes.makeAsyncIterator()
        await player.start(route: route, settings: settings, target: .phone(udid: "test"))
        _ = await samples.next()
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        #expect(await tick())
        _ = await samples.next()
        #expect(try await eventually { await service.calls.count == 1 })

        // Keep the submitted fix in flight past the scheduled end. Only the
        // ordinary signal drops should be observable before acknowledgement.
        _ = ordinarySignal.advance(by: 1)
        for _ in 2...(spike.end + 3) {
            #expect(await tick())
            let sample = try #require(await samples.next())
            let expected = ordinarySignal.advance(by: 1)
            #expect(sample.lagging == expected.lagging)
            #expect(sample.reported == expected.reported)
        }
        #expect(await service.completed == 0)
        await service.releaseFirst()
        let written = try #require(await acknowledgements.next())

        for _ in 0..<13 {
            #expect(await tick())
            let sample = try #require(await samples.next())
            #expect(sample.lagging)
            #expect(sample.reported == written.coordinate)
            #expect(await service.calls.count == 1)
            #expect(await service.completed == 1)
        }
        #expect(await tick())
        let recovery = try #require(await samples.next())
        #expect(!recovery.lagging)
        #expect(recovery.reported == recovery.onPath)
        #expect(try await eventually { await service.completed == 2 })
        await player.stop()
    }

    @Test func stopRevokesAClaimedFixWaitingToSend() async throws {
        let service = MovementLocationFake(holdBeforeFirstSend: true)
        let player = RoutePlayer(locationService: service, seed: 5)
        await player.start(route: movementTestRoute(mode: .walk, meters: 500),
                           settings: .init(), target: .phone(udid: "test"))
        #expect(try await eventually { await service.waitingToSend })
        let stopping = Task { await player.stop() }
        #expect(try await eventually { await service.waitingFixWasRevoked })
        await service.releaseBeforeSend()
        await stopping.value
        #expect(await player.state == .idle)
        #expect(await service.calls.isEmpty)
        #expect(await service.fencedPhones == ["test"])
    }

    @Test(arguments: [SignalLevel.one, .four])
    func phoneSkipsLaggingTicksAndSendsTheRecoveredFix(_ level: SignalLevel) async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 5)
        let route = movementTestRoute(mode: .walk, meters: 500)
        var samples = player.samples.makeAsyncIterator()
        await player.start(route: route, settings: .init(gpsWobble: false, signal: .manual(level)),
                           target: .phone(udid: "test"))
        _ = await samples.next()
        let first = try #require(await samples.next())
        #expect(!first.lagging)
        #expect(try await eventually { await service.completed == 1 })
        let second = try #require(await samples.next())
        let third = try #require(await samples.next())
        if level == .one {
            #expect(second.lagging && third.lagging)
            #expect(third.reported == first.reported)
            #expect(await service.calls.count == 1)
            await player.update(settings: .init(gpsWobble: false, signal: .manual(.four)))
            let recovered = try #require(await samples.next())
            #expect(!recovered.lagging)
            #expect(recovered.reported == recovered.onPath)
            #expect(try await eventually { await service.completed == 2 })
            #expect(await service.calls.map(\.coordinate) == [first.reported, recovered.reported])
        } else {
            #expect(!second.lagging && !third.lagging)
            #expect(try await eventually { await service.completed >= 3 })
        }
        await player.stop()
    }

    @Test func aWriteFailureAutomaticallyPublishesTheFixRecoveredByTheFence() async throws {
        let timeout = ParrotError(code: "timed_out", message: "The route write timed out.")
        let service = MovementLocationFake(firstFailure: timeout, reconcileFirst: true)
        let player = RoutePlayer(locationService: service, seed: 7)
        var fixes = player.acknowledgedFixes.makeAsyncIterator()
        await player.start(route: movementTestRoute(mode: .walk, meters: 100), settings: .init(),
                           target: .phone(udid: "test"))
        #expect(try await eventually { await player.failedPhoneRoute?.udid == "test" })
        #expect(await player.failedPhoneRoute?.writesSettled == true)
        guard case let .failed(error) = await player.state else {
            Issue.record("Expected playback to stop after reconciliation.")
            return
        }
        #expect(error.code == timeout.code)
        #expect(error.message.contains("confirmed your iPhone’s last simulated location"))
        let first = try #require(await service.calls.first)
        let session = await service.firstSession
        let recovered = AcknowledgedRouteFix(coordinate: first.coordinate, udid: first.udid, session: session)
        try #require(await player.lastAcknowledgedFix == recovered)
        #expect(await fixes.next() == recovered)
        #expect(await service.fencedPhones == ["test"])

        await player.stop()
        #expect(await player.state == .idle)
        #expect(await player.failedPhoneRoute == nil)
        #expect(await service.fencedPhones == ["test"])
    }

    @Test func anUncertainAutomaticFenceIsReportedToStop() async throws {
        let timeout = ParrotError(code: "timed_out", message: "The route write timed out.")
        let service = MovementLocationFake(firstFailure: timeout, uncertainFence: true)
        let player = RoutePlayer(locationService: service, seed: 7)
        await player.start(route: movementTestRoute(mode: .walk, meters: 100), settings: .init(),
                           target: .phone(udid: "test"))
        #expect(try await eventually { await player.failedPhoneRoute?.udid == "test" })
        #expect(await player.failedPhoneRoute?.writesSettled == false)
        guard case let .failed(error) = await player.state else {
            Issue.record("Expected an uncertain location after the fence.")
            return
        }
        #expect(error.code == "location_uncertain")
        #expect(await player.lastAcknowledgedFix == nil)

        await player.stop()
        #expect(await player.state == .failed(error))
        #expect(await player.failedPhoneRoute?.udid == "test")
        #expect(await service.fencedPhones == ["test"])
        #expect(await service.clearCount == 0)
    }

    @Test func aPhoneErrorFailsPlaybackAndPreventsFurtherSends() async throws {
        let failure = ParrotError(code: "device_locked", message: "Unlock the phone.")
        let service = MovementLocationFake(firstFailure: failure)
        let player = RoutePlayer(locationService: service, seed: 7)
        await player.start(
            route: movementTestRoute(mode: .walk, meters: 100), settings: .init(), target: .phone(udid: "test")
        )

        #expect(try await eventually { await player.state == .failed(failure) })
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(await service.calls.count == 1)
        #expect(await player.state == .failed(failure))
        #expect(await service.clearCount == 0)
    }

    @Test(arguments: [false, true])
    func sessionLossBetweenTicksOrWhilePausedFailsPlayback(_ paused: Bool) async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service)
        let target = PlaybackTarget.phone(udid: "phone")
        await player.start(route: movementTestRoute(mode: .walk, meters: 500), settings: .init(), target: target)
        #expect(try await eventually { await service.completed == 1 })
        if paused { await player.pause() }
        let session = await service.firstSession
        await player.handleEngineEvent(.sessionLost(udid: "other", session: session, reason: "USB detached"))
        #expect(await player.state == (paused ? .paused(target) : .playing(target)))
        await player.handleEngineEvent(.sessionLost(udid: "PHONE", session: session, reason: "USB detached"))
        #expect(await player.state == .failed(disconnected))
        await player.resume()
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(await player.state == .failed(disconnected))
        #expect(await service.calls.count == 1)
    }

    @Test(arguments: [false, true])
    func lossBeforeFirstAcknowledgementFailsWithoutWaitingForReply(_ stopped: Bool) async throws {
        let service = MovementLocationFake(holdFirst: true)
        let player = RoutePlayer(locationService: service)
        let target = PlaybackTarget.phone(udid: "phone")
        await player.start(route: movementTestRoute(mode: .walk, meters: 500), settings: .init(), target: target)
        #expect(try await eventually { await service.calls.count == 1 })
        let session = await service.firstSession
        await player.handleEngineEvent(.engineStopped(generation: UUID()))
        #expect(await player.state == .playing(target))
        let event: EngineEvent = stopped ? .engineStopped(generation: session.generation)
            : .sessionLost(udid: "phone", session: session, reason: "Channel closed")
        await player.handleEngineEvent(event)
        #expect(try await eventually { await player.state == .failed(disconnected) })
        #expect(await service.completed == 0)
        await service.releaseFirst()
        await player.resume()
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(await player.state == .failed(disconnected))
        #expect(await service.calls.count == 1)
    }

    private let disconnected = ParrotError(code: "device_disconnected", message:
        "Your iPhone disconnected, so the route stopped. Reconnect and press Start to continue.")

    private func eventually(_ condition: () async -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if await condition() { return true }
            try await clock.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}

actor MovementLocationFake: RouteWriteReconciling, RevocableRouteBinding, RevocableRouteWriting {
    struct Call: Sendable {
        let coordinate: Coordinate
        let udid: String
        let time: ContinuousClock.Instant
    }

    let holdFirst: Bool
    let firstFailure: ParrotError?
    let reconcileFirst: Bool
    let uncertainFence: Bool
    private var holdBeforeFirstSend: Bool
    private var beforeSend: CheckedContinuation<Void, Never>?
    private var delayFirstBind: Bool?
    private let bindReplyFails: Bool
    private var bindWaiter: CheckedContinuation<Void, Never>?
    private var bindToken: RouteDeliveryToken?
    var bindIsWaiting: Bool { bindWaiter != nil }
    var waitingBindWasRevoked: Bool { bindToken?.isRevoked == true }
    private(set) var bindingFrames: [String] = []
    private var waitingToken: RouteDeliveryToken?
    var waitingToSend: Bool { beforeSend != nil }
    var waitingFixWasRevoked: Bool { waitingToken?.isRevoked == true }
    private var firstRequest: CheckedContinuation<Void, Never>?
    private var inFlight = 0
    private let generation = UUID()
    var firstSession: LocationSessionID { LocationSessionID(generation: generation, requestID: 1) }
    private(set) var completed = 0
    private(set) var maxInFlight = 0
    private(set) var calls: [Call] = []
    private(set) var clearCount = 0
    private(set) var fencedPhones: [String] = []
    private var fenceWaiter: CheckedContinuation<Void, Never>?
    nonisolated let events = AsyncStream<EngineEvent> { $0.finish() }

    init(holdFirst: Bool = false, firstFailure: ParrotError? = nil, reconcileFirst: Bool = false,
         uncertainFence: Bool = false, holdBeforeFirstSend: Bool = false, delayFirstBind: Bool? = nil,
         bindReplyFails: Bool = false) {
        self.holdFirst = holdFirst
        self.firstFailure = firstFailure
        self.reconcileFirst = reconcileFirst
        self.uncertainFence = uncertainFence
        self.holdBeforeFirstSend = holdBeforeFirstSend
        self.delayFirstBind = delayFirstBind
        self.bindReplyFails = bindReplyFails
    }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        try await setRouteLocation(coordinate, udid: udid, binding: bindRouteLocation(udid: udid), continuing: nil) { _ in }
    }

    func bindRouteLocation(udid: String) -> RouteLocationBinding {
        RouteLocationBinding(session: LocationSessionID(generation: generation, requestID: 0), usbDeviceID: 7)
    }

    func bindRouteLocation(
        udid: String, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> RouteLocationBinding? {
        let binding = bindRouteLocation(udid: udid)
        onSubmit(binding.session)
        let delay = delayFirstBind
        delayFirstBind = nil
        if delay == false {
            bindToken = deliveryToken
            await withCheckedContinuation { bindWaiter = $0 }
            bindToken = nil
        }
        guard deliveryToken.startFrame({ 1 }) != nil else { return nil }
        bindingFrames.append(udid)
        if delay == true {
            await withCheckedContinuation { bindWaiter = $0 }
            if bindReplyFails { throw ParrotError(code: "timed_out", message: "Bind reply lost.") }
        }
        return binding
    }

    func releaseBind() {
        bindWaiter?.resume()
        bindWaiter = nil
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID? {
        if holdBeforeFirstSend {
            holdBeforeFirstSend = false
            waitingToken = deliveryToken
            await withCheckedContinuation { beforeSend = $0 }
            waitingToken = nil
        }
        guard deliveryToken.startFrame({ 1 }) != nil else { return nil }
        return try await setRouteLocation(coordinate, udid: udid, binding: binding,
                                          continuing: previousSession, onSubmit: onSubmit)
    }

    func releaseBeforeSend() {
        beforeSend?.resume()
        beforeSend = nil
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID {
        calls.append(Call(coordinate: coordinate, udid: udid, time: ContinuousClock().now))
        let requestID = calls.count
        let session = LocationSessionID(generation: generation, requestID: requestID)
        onSubmit(session)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer {
            inFlight -= 1
            fenceWaiter?.resume()
            fenceWaiter = nil
        }

        if requestID == 1 {
            if holdFirst {
                await withCheckedContinuation { firstRequest = $0 }
            }
            if let firstFailure { throw firstFailure }
        }
        completed += 1
        return session
    }

    func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence {
        fencedPhones.append(udid)
        if firstRequest != nil {
            await withCheckedContinuation { fenceWaiter = $0 }
        }
        return uncertainFence ? .locationUncertain : .settled
    }

    func reconcileLocationWrites(udid: String, binding: RouteLocationBinding) async -> RouteWriteSettlement {
        guard await fenceLocationWrites(udid: udid, binding: binding) == .settled else { return .locationUncertain }
        guard reconcileFirst, let first = calls.first else { return .settled(nil) }
        return .settled(.init(coordinate: first.coordinate, udid: first.udid, session: firstSession))
    }

    func releaseFirst() {
        firstRequest?.resume()
        firstRequest = nil
    }

    func devices() async throws(ParrotError) -> [PhoneSummary] { [] }

    func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness {
        throw ParrotError(code: "unexpected", message: "Playback only needs setLocation.")
    }

    func prepareDeveloperTools(
        udid: String, progress: @escaping @Sendable (Double?) -> Void
    ) async throws(ParrotError) {}

    func revealDeveloperModeOption(udid: String) async throws(ParrotError) {}
    func clearLocation(udid: String) async throws(ParrotError) { clearCount += 1 }
    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) async -> Bool { true }
}
