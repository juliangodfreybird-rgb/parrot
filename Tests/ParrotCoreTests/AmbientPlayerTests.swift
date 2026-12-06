import Foundation
import Testing
@testable import ParrotCore

actor AmbientFakePlanner: RoutePlanner {
    private(set) var requests: [(mode: TravelMode, waypoints: [Coordinate])] = []
    private(set) var active = 0
    private(set) var maxActive = 0

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests.append((mode, waypoints))
        active += 1
        maxActive = max(maxActive, active)
        defer { active -= 1 }
        try? await Task.sleep(for: .milliseconds(5))
        let request = AmbientPlanRequest(id: 0, mode: mode, waypoints: waypoints)
        return fakeRoadRoute(request, detour: 10)
    }
}

/// A planner that holds every request until the test releases it, ignoring cancellation.
actor BlockingPlanner: RoutePlanner {
    private(set) var requests = 0
    private(set) var active = 0
    private(set) var maxActive = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests += 1
        active += 1
        maxActive = max(maxActive, active)
        await withCheckedContinuation { waiting.append($0) }
        active -= 1
        return fakeRoadRoute(AmbientPlanRequest(id: 0, mode: mode, waypoints: waypoints), detour: 10)
    }

    func releaseAll() {
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }
}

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
    private let cafe = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 45, distance: 250),
                                    name: "Café", weight: 5)

    @Test func previewWanderPlansWithThePlayersPlannerAndPublishesActivity() async throws {
        let planner = AmbientFakePlanner()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner, seed: 6) { clock.yield($0) }
        let log = ActivityLog()
        let collector = Task { for await value in player.ambientActivity { await log.add(value) } }
        let target = PlaybackTarget.preview(timeScale: 20)
        let area = WanderArea(center: wanderCenter, radiusMeters: 500, favorites: [cafe], mode: .walk)
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        #expect(await player.state == .playing(target))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var last: MovementSample?
        var samples = player.samples.makeAsyncIterator()
        for _ in 0..<2_000 {
            #expect(await tick())
            try await Task.sleep(for: .milliseconds(1))
            if let sample = await samples.next() { last = sample }
            if await log.values.contains(where: { $0?.description.hasPrefix("Hanging out") == true }) { break }
        }
        let activities = await log.values.compactMap { $0?.description }
        #expect(activities.first == "Deciding where to go next")
        #expect(activities.contains { $0.hasPrefix("Walking") })
        #expect(activities.contains { $0.hasPrefix("Hanging out") })
        #expect(await player.state == .playing(target))   // never .finished
        #expect(last?.finished == false)
        #expect(await planner.maxActive == 1)
        let requests = await planner.requests
        #expect(!requests.isEmpty)
        #expect(requests.allSatisfy { $0.mode == .walk })

        // pause / resume / update / stop all work for ambient sessions.
        await player.pause()
        #expect(await player.state == .paused(target))
        await player.update(settings: .init(gpsWobble: true, speedPercent: 200))
        await player.resume()
        #expect(await player.state == .playing(target))

        await player.stop()
        #expect(await player.state == .idle)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await log.values.last! == nil)
        collector.cancel()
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
        let player = RoutePlayer(locationService: service, planner: AmbientFakePlanner(), seed: 2)
        let target = PlaybackTarget.phone(udid: "phone")
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300, favorites: [cafe])),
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

    @Test func plannerRequestsAreRateLimitedInRealTimeAcrossSessions() async throws {
        let planner = AmbientFakePlanner()
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner, seed: 6,
                                 realNow: { now.now() }) { clock.yield($0) }
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, mode: .walk)
        let target = PlaybackTarget.preview(timeScale: 20)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        let first = try #require(await driver.next())
        // Thousands of simulated seconds pass, but real time stands still: one request only.
        try await drive(first, ticks: 600)
        #expect(await planner.requests.count == 1)
        // Stop/Start cannot bypass the gap.
        await player.stop()
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        let second = try #require(await driver.next())
        try await drive(second, ticks: 300)
        #expect(await planner.requests.count == 1)
        // After 20 real seconds the next request goes out.
        now.advance(.seconds(20))
        try await drive(second, ticks: 50)
        #expect(await planner.requests.count == 2)
        await player.stop()
    }

    @Test func aCancelledPlannerRequestIsAwaitedBeforeTheNextOne() async throws {
        let planner = BlockingPlanner()
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner, seed: 6,
                                 realNow: { now.now() }) { clock.yield($0) }
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, mode: .walk)
        let target = PlaybackTarget.preview(timeScale: 20)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        let first = try #require(await driver.next())
        try await drive(first, ticks: 20)
        #expect(await planner.requests == 1)
        await player.stop()
        now.advance(.seconds(60))
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: target)
        let second = try #require(await driver.next())
        try await drive(second, ticks: 100)
        #expect(await planner.requests == 1)
        #expect(await planner.maxActive == 1)
        // The person keeps moving about meanwhile instead of freezing.
        await planner.releaseAll()
        try await Task.sleep(for: .milliseconds(50))
        try await drive(second, ticks: 100)
        #expect(await planner.requests == 2)
        #expect(await planner.maxActive == 1)
        await planner.releaseAll()
        await player.stop()
    }

    @Test func aPlannerThatNeverReturnsLetsTheNextSessionWanderOffline() async throws {
        let planner = BlockingPlanner()
        defer { Task { await planner.releaseAll() } }
        let now = TestNow()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner, seed: 6,
                                 realNow: { now.now() }, plannerTimeout: .milliseconds(500)) { clock.yield($0) }
        let plan = AmbientPlan.wander(WanderArea(center: wanderCenter, radiusMeters: 400))
        let target = PlaybackTarget.preview(timeScale: 1)
        var driver = ticks.makeAsyncIterator()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        _ = try #require(await driver.next())
        try await waitUntil { await planner.active == 1 }
        await player.stop()

        now.advance(.seconds(19))
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: target)
        let second = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        try await drive(second, ticks: 20)
        #expect(await samples.next()?.distanceCoveredMeters == 0)

        now.advance(.seconds(1))
        try await waitUntil {
            guard await second() else { return false }
            return (await samples.next()?.distanceCoveredMeters ?? 0) > 1
        }
        #expect(await planner.active == 1)
        #expect(await planner.requests == 1)
        await player.stop()

        // If the old call ever returns, road planning can resume at the next opportunity.
        await planner.releaseAll()
        await player.startAmbient(plan, settings: .init(gpsWobble: false), target: .preview(timeScale: 100))
        let third = try #require(await driver.next())
        try await waitUntil {
            _ = await third()
            return await planner.requests == 2
        }
        #expect(await planner.maxActive == 1)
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

    @Test func plannedWanderLegsAndHousesUseTheSignalEstimator() async throws {
        let planner = AmbientFakePlanner()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner, seed: 6,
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
