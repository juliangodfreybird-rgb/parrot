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
