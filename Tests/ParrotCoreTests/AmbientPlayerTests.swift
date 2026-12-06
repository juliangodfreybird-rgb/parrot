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
            return await log.values.contains { $0?.description == "Exploring Elm St" }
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
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300)),
                                  settings: .init(), target: target)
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
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300)), settings: settings, target: target)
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

    @Test func streetRequestsAreRateLimitedInRealTimeAcrossSessions() async throws {
        let transport = StreetTransportFake()
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: source, realNow: now.now) { clock.yield($0) }
        let target = PlaybackTarget.preview(timeScale: 300)
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150))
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

    @Test func aHungStreetRequestTimesOutWithoutFreezingOrOverlappingAnotherRequest() async throws {
        let transport = StreetTransportFake(blocking: true)
        defer { Task { await transport.releaseAll() } }
        let source = RoutePlanningConsent.streetTestConsent().source(transport.load)
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6, streetSource: source,
                                 realNow: now.now, plannerTimeout: .milliseconds(150)) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150))
        let target = PlaybackTarget.preview(timeScale: 100)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let first = try #require(await driver.next())
        try await waitUntil { await transport.active == 1 }
        try await Task.sleep(for: .milliseconds(250))
        try await drive(first, ticks: 10)
        var samples = player.samples.makeAsyncIterator()
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) > 10)

        // Cancellation at the deadline is observable when this deliberately
        // uncooperative transport eventually returns.
        await transport.releaseAll()
        try await waitUntil { await transport.cancellations == 1 }
        now.advance(.seconds(60))
        try await drive(first, ticks: 8)
        #expect(await transport.requests.count == 1)

        await player.stop()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let second = try #require(await driver.next())
        try await waitUntil { await transport.active == 1 }
        await player.stop()

        now.advance(.seconds(60))
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let third = try #require(await driver.next())
        try await drive(third, ticks: 8)
        #expect(await transport.requests.count == 2)
        #expect(await transport.maxActive == 1)
        await transport.releaseAll()
        try await waitUntil {
            _ = await third()
            return await transport.requests.count == 3
        }
        await transport.releaseAll()
        _ = await second()
        await player.stop()
    }

    @Test func consentOffOrRevokedBeforeTheGateOpensStaysOffline() async throws {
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
        var samples = player.samples.makeAsyncIterator()
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) > 30)
        #expect(await transport.requests.count == 1)
        await player.stop()

        consent.setAllowed(false)
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let off = try #require(await driver.next())
        try await drive(off, ticks: 5)
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) > 30)
        #expect(await transport.requests.count == 1)
        await player.stop()
    }

    @Test func aFailedFetchFallsBackToSyntheticStreetsWithoutRetrying() async throws {
        let transport = StreetTransportFake()
        let source = RoutePlanningConsent.streetTestConsent().source { request in
            let (fixture, _) = try await transport.load(request)
            let failure = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (fixture, failure)
        }
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 streetSource: source, realNow: now.now) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 150))
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: .preview(timeScale: 200))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil { await transport.requests.count == 1 }
        now.advance(.seconds(60))
        try await drive(tick, ticks: 12)
        var samples = player.samples.makeAsyncIterator()
        var activity = player.ambientActivity.makeAsyncIterator()
        #expect((await samples.next()?.distanceCoveredMeters ?? 0) > 100)
        #expect(await activity.next()??.description == "Exploring the streets")
        #expect(await transport.requests.count == 1)
        await player.stop()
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

    @Test func thePlannerDeadlineAlsoCoversSignalAnnotation() async throws {
        let estimator = BlockingLegSignalEstimator()
        defer { Task { await estimator.release() } }
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: StraightLineRoutePlanner(), seed: 6,
                                 signalEstimator: estimator, plannerTimeout: .seconds(3)) { clock.yield($0) }
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 400)),
                                  settings: .init(gpsWobble: false), target: .preview(timeScale: 1))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        try await waitUntil { await estimator.isAnnotatingLeg }
        try #require(await estimator.isAnnotatingLeg)
        var samples = player.samples.makeAsyncIterator()
        try await waitUntil {
            guard await tick() else { return false }
            return (await samples.next()?.distanceCoveredMeters ?? 0) > 1
        }
        #expect(await estimator.isAnnotatingLeg)
        await player.stop()
    }

    @Test func wanderUsesTheStartingSignalEstimator() async throws {
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 6,
                                 signalEstimator: FixedSignalEstimator(level: .one)) { clock.yield($0) }
        let target = PlaybackTarget.preview(timeScale: 20)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 400, mode: .walk)),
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
