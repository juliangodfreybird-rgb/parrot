import Foundation
import Testing
@testable import ParrotCore

struct TownMapTests {
    @Test func playerFollowsApplePolylineAfterOverpassFails() async throws {
        let maps = TestTownMaps()
        let consent = RoutePlanningConsent.streetTestConsent()
        let overpass = OverpassStreets(consent: consent, mapProviders: .init(directions: maps, places: maps)) { _ in
            throw URLError(.notConnectedToInternet)
        }
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 17, streetSource: overpass) { clock.yield($0) }
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderCenter)),
                                  settings: .init(gpsWobble: false), target: .preview(timeScale: 10))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        let deadline = ContinuousClock.now + .seconds(3)
        while await maps.paths.isEmpty, .now < deadline {
            #expect(await tick())
            try await Task.sleep(for: .milliseconds(2))
        }
        let route = try #require(await maps.paths.first)
        let plane = WanderPlane(origin: wanderCenter)
        var reachedBend = false
        var moved = false
        var maxPathError = 0.0
        for _ in 0..<120 {
            #expect(await tick())
            let sample = try #require(await samples.next())
            let point = plane.point(sample.onPath)
            let error = zip(route, route.dropFirst()).map { pair in
                let a = plane.point(pair.0)
                let edge = plane.point(pair.1) - a
                let offset = point - a
                let fraction = min(1, max(0, (offset.x * edge.x + offset.y * edge.y) / (edge.x * edge.x + edge.y * edge.y)))
                let gap = offset - edge * fraction
                return hypot(gap.x, gap.y)
            }.min() ?? .infinity
            maxPathError = max(maxPathError, error)
            moved = moved || sample.distanceCoveredMeters > 10
            reachedBend = reachedBend || (point.x > 29 && point.y > 40)
        }
        #expect(moved && reachedBend)
        #expect(maxPathError < 0.05)
        #expect(await maps.paths.count == 1)
        #expect(await maps.placeRequests == 1)
        await player.stop()
    }

    @Test func phoneFallbackDoesNotWriteUntilTheFirstPolylineIsReady() async throws {
        let snap = wanderPoint(12, 0)
        let maps = WaitingTownMaps(snap: snap)
        defer { Task { await maps.release() } }
        let source = OverpassStreets(consent: .streetTestConsent(), mapProviders: .init(directions: maps, places: maps)) {
            _ in throw URLError(.notConnectedToInternet)
        }
        let service = MovementLocationFake()
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: service, seed: 17, streetSource: source,
                                 phoneClock: { tick in
                                     clock.yield(tick)
                                     try? await Task.sleep(for: .seconds(30))
                                 }) { _ in }
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderCenter)
        await player.startAmbient(.wander(area), settings: .init(), target: .phone(udid: "phone"))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        let startDeadline = ContinuousClock.now + .seconds(3)
        while await !maps.waiting, .now < startDeadline {
            #expect(await tick())
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await maps.waiting)
        for _ in 0..<4 { #expect(await tick()) }
        #expect(await service.calls.isEmpty)
        await maps.release()
        let writeDeadline = ContinuousClock.now + .seconds(3)
        while await service.calls.isEmpty, .now < writeDeadline {
            #expect(await tick())
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await service.calls.first?.coordinate == snap)
        await player.stop()
    }

    @Test func throttledRequestsBackOffAndSuccessfulLegsAreReused() async throws {
        let maps = TestTownMaps(throttles: 3)
        let consent = RoutePlanningConsent.streetTestConsent()
        let ticket = try #require(consent.capture())
        let waits = DelayLog()
        let now = TestNow()
        let access = TownMapAccess(providers: .init(directions: maps, places: maps), ticket: ticket)
        let directions = TownDirections(access: access, now: now.now) { delay in
            await waits.add(delay)
            now.advance(delay)
        }
        for index in 1...3 {
            let leg = TownDirections.Leg(from: wanderCenter, to: wanderPoint(Double(index) * 90, 90))
            #expect(await directions.path(for: leg) == nil)
        }
        let leg = TownDirections.Leg(from: wanderCenter, to: wanderPoint(0, 140))
        let path = try #require(await directions.path(for: leg))
        #expect(await directions.path(for: leg) == path)
        #expect(await waits.values == [.seconds(30), .seconds(60), .seconds(120)])
        #expect(await maps.directionRequests == 4)
        consent.setAllowed(false)
        #expect(await directions.path(for: leg) == nil)
        #expect(await maps.directionRequests == 4)
    }

    @Test func mergeExcludesAppleNameAndCategoryMatchesAndFiltersLegacyNames() {
        let names = ["Mather-Hodge FUNERAL Home", "Elm Mortuary", "Rapid bAiL Bonds", "Elm Self Storage"]
        let blockedNames = names.map { TownPlace(coordinate: wanderCenter, kind: .shop, name: $0) }
        let bench = TownPlace(coordinate: wanderCenter, kind: .bench, name: "Park Bench")
        let museum = TownPlace(coordinate: wanderCenter, kind: .museum, name: "Town Museum")
        let excludedKind = TownPlace(coordinate: wanderCenter, kind: .favorite, name: "Foreign category")
        let merged = TownPlace.merging(osm: blockedNames + [bench], apple: blockedNames + [museum, bench, excludedKind])
        #expect(merged.compactMap(\.name) == ["Park Bench", "Town Museum"])
    }

    @Test func fallbackAdoptsOneSnapAndRejectsDisconnectedSubsequentLegs() throws {
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderCenter)
        let wander = try TownWander(area: area, settings: .init(gpsWobble: false),
                                    seed: 15, start: .now, signal: nil)
        wander.useWalkingDirections(osm: [])
        let first = try #require(wander.requestWalkingLeg())
        let snap = wanderPoint(12, 0)
        wander.useWalkingPath([snap, first.to], for: first)
        let adopted = wander.advance(by: 1)
        #expect(adopted.onPath == snap)
        #expect(adopted.distanceCoveredMeters == 0)
        for _ in 0..<600 { _ = wander.advance(by: 1) }
        for attempt in 1...4 {
            let leg = try #require(wander.requestWalkingLeg())
            #expect(leg.from == first.to)
            let disconnectedStart = MovementGeodesy.destination(from: leg.from,
                bearing: MovementGeodesy.bearing(from: leg.from, to: leg.to) + 90, distance: 10)
            wander.useWalkingPath([disconnectedStart, leg.to], for: leg)
            let waiting = wander.advance(by: 21)
            #expect(waiting.onPath == first.to)
            #expect(wander.walkingDirectionsExhausted == (attempt == 4))
        }
        #expect(wander.requestWalkingLeg() == nil)
    }

    @Test func mergeKeepsOSMOpeningHoursEntrancesAndBenches() throws {
        let door = wanderPoint(10, 6)
        let cafe = TownPlace(coordinate: wanderCenter, kind: .cafe, name: "Café Small World",
                             openingHours: "24/7", entrance: door)
        let bench = TownPlace(coordinate: wanderPoint(10, 30), kind: .bench)
        let duplicate = TownPlace(coordinate: wanderPoint(20, 0), kind: .cafe, name: "Cafe Small World, Princeton")
        let otherBranch = TownPlace(coordinate: wanderPoint(100, 0), kind: .cafe, name: cafe.name)
        let merged = TownPlace.merging(osm: [cafe, bench], apple: [duplicate, otherBranch, otherBranch])
        #expect(merged.count == 3)
        #expect(merged.first?.entrance == door)
        #expect(merged.first?.openingHours == "24/7")
        #expect(merged.contains { $0.kind == .bench })
        #expect(merged.last?.coordinate == otherBranch.coordinate)
    }
}

private actor DelayLog {
    private(set) var values: [Duration] = []
    func add(_ value: Duration) { values.append(value) }
}

private actor TestTownMaps: WalkingDirectionsProvider, PlacesProvider {
    private var throttles: Int
    private(set) var directionRequests = 0
    private(set) var placeRequests = 0
    private(set) var paths: [[Coordinate]] = []

    init(throttles: Int = 0) { self.throttles = throttles }

    func walkingPath(from: Coordinate, to: Coordinate, ticket: RoutePlanningConsent.Ticket) throws -> [Coordinate] {
        directionRequests += 1
        if throttles > 0 { throttles -= 1; throw TownMapError.throttled }
        let path = [from, wanderPoint(30, 40), wanderPoint(30, 85), to]
        paths.append(path)
        return path
    }

    func places(in area: StreetRequest, ticket: RoutePlanningConsent.Ticket) -> [TownPlace] {
        placeRequests += 1
        return [TownPlace(coordinate: wanderPoint(200, 0), kind: .shop, name: "Bookshop")]
    }
}


private actor WaitingTownMaps: WalkingDirectionsProvider, PlacesProvider {
    let snap: Coordinate
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var waiting: Bool { continuation != nil }

    init(snap: Coordinate) { self.snap = snap }

    func walkingPath(from: Coordinate, to: Coordinate, ticket: RoutePlanningConsent.Ticket) async -> [Coordinate] {
        if !released { await withCheckedContinuation { continuation = $0 } }
        return [snap, to]
    }

    func places(in area: StreetRequest, ticket: RoutePlanningConsent.Ticket) -> [TownPlace] { [] }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
