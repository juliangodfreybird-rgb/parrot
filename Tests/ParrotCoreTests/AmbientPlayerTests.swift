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
        try await waitUntil { await service.calls.count >= 2 }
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
