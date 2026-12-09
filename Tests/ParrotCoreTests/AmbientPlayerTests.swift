import Foundation
import Testing
@testable import ParrotCore

struct FixedSignalEstimator: SignalEstimator {
    let level: SignalLevel
    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        var route = route
        route.segments = route.segments.map { var s = $0; s.signalEstimate = level; return s }
        return route
    }
}

private actor BlockingLegSignalEstimator: SignalEstimator {
    private var pending: CheckedContinuation<Void, Never>?
    var isAnnotatingLeg: Bool { pending != nil }

    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        guard route.distanceMeters > 0 else { return route }
        await withCheckedContinuation { pending = $0 }
        return route
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

final class TestNow: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Duration.zero
    func now() -> Duration { lock.withLock { value } }
    func advance(_ by: Duration) { lock.withLock { value += by } }
}

private actor ActivityLog {
    private(set) var values: [AmbientActivity?] = []
    func add(_ value: AmbientActivity?) { values.append(value) }
}

struct AmbientPlayerTests {
    @Test func previewTownPublishesNamedStreetActivityAndFetchesOnlyOnce() async throws {
        let transport = StreetTransportFake()
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: source, realNow: now.now) { clock.yield($0) }
        let log = ActivityLog()
        let collector = Task { for await value in player.ambientActivity { await log.add(value) } }
        defer { collector.cancel() }
        let area = WanderArea(center: wanderCenter, radiusMeters: 150)
        let target = PlaybackTarget.preview(timeScale: 20)
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        #expect(await player.state == .playing(target))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil {
            _ = await tick()
            return await log.values.contains { $0?.description == "Strolling down Elm St" }
        }
        now.advance(.seconds(90))
        try await drive(tick, ticks: 150)
        #expect(await transport.requests.count == 1)
        #expect(await transport.maxActive == 1)

        await player.pause()
        #expect(await player.state == .paused(target))
        await player.update(settings: .init(gpsWobble: true, speedPercent: 200))
        await player.resume()
        #expect(await player.state == .playing(target))

        await player.stop()
        #expect(await player.state == .idle)
        try await waitUntil { await log.values.last == .some(nil) }
    }

    @Test(arguments: [false, true])
    func townPreviewFirstSampleIsTheChosenStartOrAnActualStreet(hasStart: Bool) async throws {
        let transport = StreetTransportFake(blocking: true)
        defer { Task { await transport.releaseAll() } }
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6, streetSource: source) { clock.yield($0) }
        let firstSample = Task {
            var samples = player.samples.makeAsyncIterator()
            return await samples.next()
        }
        let start = wanderPoint(0, 55)
        let area = WanderArea(center: wanderCenter, radiusMeters: 150, startPoint: hasStart ? start : nil)
        await player.startAmbient(.wander(area), settings: .init(), target: .preview(timeScale: 1))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil { await transport.active == 1 }
        _ = await tick()
        let sample: MovementSample?
        if hasStart {
            sample = await firstSample.value
            #expect(sample?.reported == start)
        } else {
            await transport.releaseAll()
            // Detect adoption using the status stream, which is also published
            // while the preview is deliberately holding its marker.
            let activities = ActivityLog()
            let collector = Task { for await activity in player.ambientActivity { await activities.add(activity) } }
            defer { collector.cancel() }
            try await waitUntil {
                _ = await tick()
                return await activities.values.contains { $0?.kind == .moving }
            }
            sample = await firstSample.value
            let point = try #require(sample?.onPath)
            #expect(MovementGeodesy.distance(from: wanderCenter, to: point) > 35)
        }
        await player.stop()
    }

    @Test func startingARouteClearsTheAmbientActivity() async throws {
        let (_, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6) { clock.yield($0) }
        let log = ActivityLog()
        let collector = Task { for await value in player.ambientActivity { await log.add(value) } }
        await player.startAmbient(.house(HouseArea(outline: [
            wanderCenter, MovementGeodesy.offset(from: wanderCenter, east: 10, north: 0),
            MovementGeodesy.offset(from: wanderCenter, east: 10, north: 8),
        ])), settings: .init(), target: .preview(timeScale: 1))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await log.values.last??.description == "Hanging out")
        await player.start(route: movementTestRoute(mode: .walk, meters: 100), settings: .init(), target: .preview(timeScale: 1))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await log.values.last! == nil)
        await player.stop()
        collector.cancel()
    }

    @Test func phoneWanderUsesTheSingleInFlightPathAndStopLeavesNoWriteAfterTheFence() async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 2)
        let target = PlaybackTarget.phone(udid: "phone")
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300, style: .park(paths: [
            [wanderPoint(-100, 0), wanderPoint(100, 0)],
        ]))), settings: .init(), target: target)
        try await waitUntil { await service.calls.count >= 3 }
        #expect(await service.maxInFlight == 1)
        #expect(await service.calls.allSatisfy { $0.udid == "phone" })
        await player.stop()
        #expect(await service.fencedPhones == ["phone"])
        let atStop = await service.calls.count
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(await service.calls.count == atStop)
        #expect(await player.state == .idle)
    }

    @Test func phoneTownWaitsThroughKeepAlivesAndFirstWritesTheExactStreetSnap() async throws {
        let service = MovementLocationFake(holdFirst: true)
        let transport = StreetTransportFake(blocking: true)
        defer { Task { await transport.releaseAll() } }
        defer { Task { await service.releaseFirst() } }
        let now = TestNow()
        let (ticks, clock) = manualPhoneClock()
        let player = RoutePlayer(locationService: service, seed: 6,
                                 streetSource: RoutePlanningConsent.streetTestConsent().source(transport.load),
                                 realNow: now.now, phoneClock: clock) { _ in }
        let center = wanderPoint(30, -45)
        let plan = AmbientPlan.wander(WanderArea(center: center, radiusMeters: 150, startPoint: center))
        await player.startAmbient(plan, settings: .init(gpsWobble: true, signal: .manual(.one)),
                                  target: .phone(udid: "phone"))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil { await transport.active == 1 }
        for _ in 0..<2 {
            now.advance(.seconds(61))
            try await drive(tick, ticks: 3)
            #expect(await service.calls.isEmpty)
        }
        var samples = player.samples.makeAsyncIterator()
        #expect(await samples.next()?.reported == center)
        await transport.releaseAll()
        try await waitUntil { await !player.isStreetLookupInFlight }
        #expect(await service.calls.isEmpty)
        _ = await tick()
        try await waitUntil { await service.calls.count == 1 }
        let first = try #require(await service.calls.first)
        #expect(MovementGeodesy.distance(from: first.coordinate, to: wanderPoint(30, 0)) < 0.01)
        try await drive(tick, ticks: 3)
        #expect(await samples.next()?.onPath == first.coordinate)
        #expect(await service.calls.count == 1)
        await service.releaseFirst()
        try await waitUntil { await player.lastAcknowledgedFix != nil }
        _ = await tick()
        let moving = try #require(await samples.next())
        #expect(moving.distanceCoveredMeters > 0)
        #expect(MovementGeodesy.distance(from: moving.onPath, to: center) > 44)
        await player.stop()
    }

    @Test func phoneHouseRunsThroughTheSamePathWithoutAPlanner() async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 3)
        let target = PlaybackTarget.phone(udid: "phone")
        await player.startAmbient(.house(HouseArea(outline: [
            wanderCenter, MovementGeodesy.offset(from: wanderCenter, east: 12, north: 0),
            MovementGeodesy.offset(from: wanderCenter, east: 12, north: 9), MovementGeodesy.offset(from: wanderCenter, east: 0, north: 9),
        ])), settings: .init(), target: target)
        try await waitUntil { await service.calls.count >= 1 }
        // Resting at home: the position does not change, so no write goes out every second.
        try await Task.sleep(for: .milliseconds(3_500))
        #expect(await service.calls.count == 1)
        await player.stop()
        let atStop = await service.calls.count
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(await service.calls.count == atStop)
        #expect(await service.maxInFlight == 1)
    }

    @Test func laggingTicksAreNotWritten() async throws {
        let service = MovementLocationFake()
        let player = RoutePlayer(locationService: service, seed: 4)
        let target = PlaybackTarget.phone(udid: "phone")
        let settings = MovementSettings(gpsWobble: true, signal: .manual(.one))
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300, style: .park(paths: [[wanderPoint(-100, 0), wanderPoint(100, 0)]]))), settings: settings, target: target)
        var iterator = player.samples.makeAsyncIterator()
        var ticks = 0
        var lagging = 0
        while ticks < 14, let sample = await iterator.next() {
            ticks += 1
            if sample.lagging { lagging += 1 }
        }
        await player.stop()
        #expect(lagging > 0)
        // Every second is one tick; writes happen only on ticks that were not lagging.
        #expect(await service.calls.count <= ticks - lagging + 1)
        #expect(await service.maxInFlight == 1)
    }

    private func drive(_ tick: @escaping @Sendable () async -> Bool, ticks: Int) async throws {
        for _ in 0..<ticks {
            _ = await tick()
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func manualPhoneClock() -> (AsyncStream<@Sendable () async -> Bool>, RoutePlayer.PlaybackClock) {
        let (ticks, continuation) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        return (ticks, { tick in
            continuation.yield(tick)
            // The phone delivery task stays alive while the test advances ticks.
            try? await Task.sleep(for: .seconds(30))
        })
    }

    @Test func streetRequestsAreRateLimitedInRealTimeAcrossSessions() async throws {
        let transport = StreetTransportFake()
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: source, realNow: now.now) { clock.yield($0) }
        let target = PlaybackTarget.preview(timeScale: 300)
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150, startPoint: wanderCenter))
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        _ = try #require(await driver.next())
        try await waitUntil { await transport.requests.count == 1 }
        await player.stop()

        now.advance(.seconds(19))
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let second = try #require(await driver.next())
        try await drive(second, ticks: 3)
        var samples = player.samples.makeAsyncIterator()
        // Rate-limited: the walker holds at the start ("Loading streets…") instead of
        // walking a made-up grid, and no second request goes out early.
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) < 1)
        #expect(await transport.requests.count == 1)
        now.advance(.seconds(1))
        try await waitUntil {
            _ = await second()
            return await transport.requests.count == 2
        }
        #expect(await transport.maxActive == 1)
        await player.stop()
    }

    @Test func aHungStreetRequestKeepsItsSlotAcrossTimeoutAndRestart() async throws {
        let transport = StreetTransportFake(blocking: true)
        defer { Task { await transport.releaseAll() } }
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6, streetSource: source,
                                 realNow: now.now, plannerTimeout: .milliseconds(250)) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150, startPoint: wanderCenter))
        let target = PlaybackTarget.preview(timeScale: 100)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let tick = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        try await waitUntil { await transport.active == 1 }
        now.advance(.seconds(60))
        try await waitUntil {
            _ = await tick()
            return await player.state == .failed(RoutePlayer.streetsUnavailable)
        }
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) < 1)
        #expect(await transport.requests.count == 1)
        #expect(await transport.active == 1)

        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        _ = try #require(await driver.next())
        #expect(await player.state == .playing(target))
        // The restarted session has a deadline even when no further ticks run.
        try await waitUntil { await player.state == .failed(RoutePlayer.streetsUnavailable) }
        #expect(await transport.requests.count == 1)
        #expect(await transport.maxActive == 1)

        await transport.releaseAll()
        try await waitUntil { await !player.isStreetLookupInFlight }
        #expect(await transport.cancellations == 1)
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let recovered = try #require(await driver.next())
        try await waitUntil { await transport.requests.count == 2 }
        await transport.releaseAll()
        try await waitUntil { await !player.isStreetLookupInFlight }
        try await drive(recovered, ticks: 4)
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) > 1)
        #expect(await transport.maxActive == 1)
        await player.stop()
    }

    @Test func revokingConsentAfterStreetFetchBeforeAdoptionPreventsTheFirstPhoneWrite() async throws {
        let service = MovementLocationFake()
        let transport = StreetTransportFake()
        let consent = RoutePlanningConsent.streetTestConsent()
        let (ticks, clock) = manualPhoneClock()
        let player = RoutePlayer(locationService: service, seed: 6, streetSource: consent.source(transport.load),
                                 phoneClock: clock) { _ in }
        let plan = AmbientPlan.wander(WanderArea(center: wanderPoint(30, -45), radiusMeters: 150))
        let target = PlaybackTarget.phone(udid: "phone")
        await player.startAmbient(plan, settings: .init(), target: target)
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil {
            guard await transport.requests.count == 1 else { return false }
            return await !player.isStreetLookupInFlight
        }
        #expect(await player.state == .playing(target))
        consent.setAllowed(false)
        #expect(await tick() == false)
        #expect(await player.state == .failed(RoutePlayer.streetsNeedRoads))
        await player.stop()
        #expect(await service.calls.isEmpty)
        #expect(await service.clearCount == 0)
    }

    @Test func consentOffOrRevokedBeforeTheGateOpensStaysOfflineAndStops() async throws {
        let transport = StreetTransportFake()
        let consent = RoutePlanningConsent.streetTestConsent()
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: consent.source(transport.load), realNow: now.now) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150))
        let target = PlaybackTarget.preview(timeScale: 300)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        _ = try #require(await driver.next())
        try await waitUntil { await transport.requests.count == 1 }
        await player.stop()

        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let revoked = try #require(await driver.next())
        consent.setAllowed(false)
        consent.setAllowed(true)
        now.advance(.seconds(20))
        try await drive(revoked, ticks: 5)
        guard case let .failed(error) = await player.state else {
            Issue.record("A revoked Town session should stop.")
            return
        }
        #expect(error.code == "wander_needs_real_roads")
        #expect(await transport.requests.count == 1)
        await player.stop()

        consent.setAllowed(false)
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        guard case .failed = await player.state else {
            Issue.record("Town must not start with consent off.")
            return
        }
        #expect(await transport.requests.count == 1)
    }

    @Test func townNeedsRealRoadsConsentToStart() async throws {
        let transport = StreetTransportFake()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: RoutePlanningConsent.streetTestConsent(false).source(transport.load))
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 150)),
                                  settings: .init(gpsWobble: false), target: .preview(timeScale: 20))
        guard case let .failed(error) = await player.state else {
            Issue.record("Town should not start without real-road consent.")
            return
        }
        #expect(error.message == "Town needs \"Use real roads\" — turn it on in the Route tab or Settings, or use Park.")
        #expect(await transport.requests.isEmpty)
    }

    @Test func aFetchThatFailsTwiceStopsPhoneTownWithoutAnyLocationWrites() async throws {
        let service = MovementLocationFake()
        let transport = StreetTransportFake()
        let source = RoutePlanningConsent.streetTestConsent().source { request in
            let (fixture, _) = try await transport.load(request)
            let failure = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (fixture, failure)
        }
        let now = TestNow()
        let (ticks, clock) = manualPhoneClock()
        let player = RoutePlayer(locationService: service, seed: 6, streetSource: source,
                                 realNow: now.now, phoneClock: clock) { _ in }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150))
        await player.startAmbient(plan, settings: .init(), target: .phone(udid: "phone"))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        try await waitUntil { await transport.requests.count == 4 }
        // Inside the 20 s gap nothing is retried and nothing moves.
        try await drive(tick, ticks: 6)
        #expect(await transport.requests.count == 4)
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) < 1)
        #expect(await service.calls.isEmpty)
        now.advance(.seconds(61))
        try await waitUntil {
            _ = await tick()
            return await transport.requests.count == 5
        }
        try await waitUntil {
            _ = await tick()
            if case .failed = await player.state { return true }
            return false
        }
        #expect(await player.state == .failed(RoutePlayer.streetsUnavailable))
        #expect(await transport.requests.count == 5)
        #expect(await transport.maxActive == 1)
        await player.stop()
        #expect(await service.calls.isEmpty)
        #expect(await service.clearCount == 0)
    }

    @Test func parkNeverRequestsStreetsEvenWithConsent() async throws {
        let transport = StreetTransportFake()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: RoutePlanningConsent.streetTestConsent().source(transport.load)) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150, style: .park(paths: [
            [wanderPoint(-100, 0), wanderPoint(100, 0)],
        ])))
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: .preview(timeScale: 40))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var activity = player.ambientActivity.makeAsyncIterator()
        #expect(await activity.next()??.description == "Walking the path")
        try await drive(tick, ticks: 40)
        #expect(await transport.requests.isEmpty)
        await player.stop()
    }

    @Test func aBlockedStreetFetchKeepsHoldingStillWithoutMovement() async throws {
        let estimator = BlockingLegSignalEstimator()
        defer { Task { await estimator.release() } }
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: StraightLineRoutePlanner(), seed: 6,
                                 signalEstimator: estimator, plannerTimeout: .seconds(3)) { clock.yield($0) }
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderCenter)),
                                  settings: .init(gpsWobble: false), target: .preview(timeScale: 1))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil { await estimator.isAnnotatingLeg }
        var samples = player.samples.makeAsyncIterator()
        for _ in 0..<5 { _ = await tick() }
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) < 1)
        #expect(await player.state == .playing(.preview(timeScale: 1)))
        await player.stop()
    }

    @Test func wanderUsesTheStartingSignalEstimator() async throws {
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 signalEstimator: FixedSignalEstimator(level: .one)) { clock.yield($0) }
        let target = PlaybackTarget.preview(timeScale: 20)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 400, mode: .walk, style: .park(paths: [[wanderPoint(-100, 0), wanderPoint(100, 0)]]))),
                                  settings: .init(gpsWobble: false, signal: .auto), target: target)
        let tick = try #require(await driver.next())
        var bars: Set<SignalLevel> = []
        var samples = player.samples.makeAsyncIterator()
        for _ in 0..<400 {
            _ = await tick()
            try await Task.sleep(for: .milliseconds(1))
            if let sample = await samples.next() { bars.insert(sample.signalLevel) }
        }
        #expect(bars == [.one], "\(bars)")
        await player.stop()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while clock.now < deadline {
            if await condition() { return }
            try await clock.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for the condition.")
    }
}
