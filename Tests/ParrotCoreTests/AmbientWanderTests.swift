import Foundation
import Testing
@testable import ParrotCore

let wanderCenter = Coordinate(latitude: 40.0, longitude: -75.0)

/// A planner answer: a road-like path with one bend, `detour` metres off the straight line.
func fakeRoadRoute(_ request: AmbientPlanRequest, detour: Double = 20) -> PlannedRoute {
    let a = request.waypoints[0], b = request.waypoints[1]
    let mid = MovementGeodesy.destination(
        from: MovementGeodesy.destination(from: a, bearing: MovementGeodesy.bearing(from: a, to: b),
                                          distance: MovementGeodesy.distance(from: a, to: b) / 2),
        bearing: MovementGeodesy.bearing(from: a, to: b) + 90, distance: detour)
    var route = AmbientRoutes.straight(mode: request.mode, points: [a, mid, b])
    route.source = .roads
    return route
}

/// Drives a source the way RoutePlayer does: one planner call at a time.
final class WanderHarness {
    let source: WanderSource
    var clock = 0.0
    var requests: [(clock: Double, request: AmbientPlanRequest)] = []
    var samples: [MovementSample] = []
    var activities: [String] = []
    var overlapped = false
    private var outstanding: (id: Int, answerAt: Double, route: Result<PlannedRoute, ParrotError>)?
    let answer: (AmbientPlanRequest) -> Result<PlannedRoute, ParrotError>
    let latency: Double

    init(area: WanderArea, seed: UInt64 = 7, hasPlanner: Bool = true, settings: MovementSettings = .init(gpsWobble: false),
         latency: Double = 0, answer: @escaping (AmbientPlanRequest) -> Result<PlannedRoute, ParrotError> = { .success(fakeRoadRoute($0)) }) throws {
        source = try WanderSource(area: area, settings: settings, seed: seed, start: Date(timeIntervalSince1970: 1_700_000_000), hasPlanner: hasPlanner)
        self.answer = answer
        self.latency = latency
    }

    func run(seconds: Double, dt: Double = 1) {
        let end = clock + seconds
        while clock < end {
            clock += dt
            samples.append(source.advance(by: dt))
            if let d = source.activity?.description, activities.last != d { activities.append(d) }
            if let pending = outstanding, clock >= pending.answerAt {
                source.deliver(pending.route, request: pending.id)
                outstanding = nil
            }
            if let request = source.takeRequest() {
                if outstanding != nil { overlapped = true }
                requests.append((clock, request))
                outstanding = (request.id, clock + latency, answer(request))
            }
        }
    }
}

struct AmbientWanderTests {
    private func area(radius: Double = 800, mode: TravelMode = .walk, favorites: [FavoriteSpot] = []) -> WanderArea {
        WanderArea(center: wanderCenter, radiusMeters: radius, favorites: favorites, mode: mode)
    }

    @Test func wanderRefusesToDrive() async throws {
        #expect(throws: ParrotError.self) {
            _ = try WanderSource(area: area(mode: .drive), settings: .init(), seed: 1, start: Date(), hasPlanner: true)
        }
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 1)
        await player.startAmbient(.wander(area(mode: .drive)), settings: .init(), target: .preview(timeScale: 1))
        guard case let .failed(error) = await player.state else {
            Issue.record("Driving Wander should fail.")
            return
        }
        #expect(error.code == "wander_no_driving")
        #expect(error.message.contains("walking or biking"))
    }

    @Test(arguments: [TravelMode.walk, .bike])
    func destinationsAndPositionsStayInsideTheCircle(mode: TravelMode) throws {
        let favorites = [FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 40, distance: 300), name: "Café")]
        let harness = try WanderHarness(area: area(radius: 800, mode: mode, favorites: favorites))
        harness.run(seconds: 6 * 3_600, dt: 5)
        #expect(harness.requests.count > 10)
        for (_, request) in harness.requests {
            #expect(request.mode == mode)
            #expect(MovementGeodesy.distance(from: wanderCenter, to: request.waypoints[1]) <= 800.5)
        }
        for sample in harness.samples {
            #expect(MovementGeodesy.distance(from: wanderCenter, to: sample.onPath) <= 800 * 1.05 + 0.001)
            #expect(!sample.finished)
        }
    }

    @Test func legsStayLocal() throws {
        for (mode, limit) in [(TravelMode.walk, 1_500.0), (.bike, 4_000.0)] {
            let harness = try WanderHarness(area: area(radius: 10_000, mode: mode), seed: 3)
            harness.run(seconds: 4 * 3_600, dt: 10)
            #expect(harness.requests.count > 5)
            for (_, request) in harness.requests {
                #expect(MovementGeodesy.distance(from: request.waypoints[0], to: request.waypoints[1]) <= limit + 1)
            }
        }
    }

    @Test func favouritesAreVisitedMoreThanRandomSpotsAndHeavierMore() throws {
        let heavy = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 10, distance: 400), name: "Heavy", weight: 5)
        let lights = (1...4).map {
            FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: Double($0) * 80 + 100, distance: 400), weight: 1)
        }
        let harness = try WanderHarness(area: area(radius: 800, favorites: [heavy] + lights), seed: 11)
        harness.run(seconds: 30 * 3_600, dt: 10)
        let destinations = harness.requests.map(\.request.waypoints[1])
        let heavyCount = destinations.filter { $0 == heavy.coordinate }.count
        let lightCounts = lights.map { light in destinations.filter { $0 == light.coordinate }.count }
        let favouriteCount = heavyCount + lightCounts.reduce(0, +)
        let randomCount = destinations.count - favouriteCount
        #expect(favouriteCount > randomCount)
        #expect(Double(heavyCount) > Double(lightCounts.max() ?? 0) * 1.4)
        #expect(randomCount > 0)
    }

    @Test func atMostOneRequestInFlightAndRateLimited() throws {
        let harness = try WanderHarness(area: area(radius: 100), seed: 5, latency: 30)
        harness.run(seconds: 3_600, dt: 1)
        #expect(!harness.overlapped)
        #expect(harness.requests.count > 3)
        for (a, b) in zip(harness.requests, harness.requests.dropFirst()) {
            #expect(b.clock - a.clock >= 20)
        }
        // Even instant answers never beat one request per 20 simulated seconds.
        let quick = try WanderHarness(area: area(radius: 100), seed: 5, latency: 0)
        quick.run(seconds: 3_600, dt: 1)
        for (a, b) in zip(quick.requests, quick.requests.dropFirst()) {
            #expect(b.clock - a.clock >= 20)
        }
    }

    @Test func lingeringIsMostlyStill() throws {
        let source = try WanderSource(area: area(radius: 300), settings: .init(gpsWobble: true), seed: 3,
                                      start: Date(timeIntervalSince1970: 1_700_000_000), hasPlanner: false)
        var last: MovementSample?
        var lingering = 0, changes = 0
        for _ in 0..<7_200 {
            let sample = source.advance(by: 1)
            if source.activity?.kind == .lingering {
                lingering += 1
                if let last, last.reported != sample.reported { changes += 1 }
            }
            last = sample
        }
        #expect(lingering > 1_000)
        #expect(Double(changes) < Double(lingering) * 0.05, "\(changes) of \(lingering)")
    }

    @Test func restingRefixStaysWithinTheAllowedCircle() throws {
        let radius = 100.0
        let limit = radius * (1 + WanderSource.strayAllowance)
        let edge = MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: radius - 0.01)
        let favorite = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: 95),
                                    weight: 5)
        let source = try WanderSource(area: area(radius: radius, mode: .bike, favorites: [favorite]),
                                      settings: .init(gpsWobble: false, signal: .manual(.four)), seed: 2,
                                      start: Date(timeIntervalSince1970: 1_700_000_000), hasPlanner: true)
        _ = source.advance(by: 0)
        let request = try #require(source.takeRequest())
        try #require(request.waypoints.last == favorite.coordinate)
        source.deliver(.success(AmbientRoutes.straight(mode: request.mode, from: wanderCenter, to: edge)), request: request.id)

        var atRest = source.advance(by: 1)
        for _ in 0..<120 where source.activity?.kind != .lingering { atRest = source.advance(by: 1) }
        try #require(source.activity?.kind == .lingering)
        try #require(atRest.onPath == edge)
        source.update(settings: .init(gpsWobble: true, signal: .manual(.four)))

        // With this seed the first re-fix points outward, before the first shuffle.
        var refixed = false
        for _ in 0..<120 {
            let sample = source.advance(by: 1)
            #expect(sample.onPath == edge)
            #expect(MovementGeodesy.distance(from: wanderCenter, to: sample.reported) <= limit)
            refixed = refixed || sample.reported != atRest.reported
        }
        #expect(refixed)
    }

    @Test func favouritesOutsideTheCircleAreIgnored() throws {
        let outside = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: 900), name: "Far", weight: 5)
        let harness = try WanderHarness(area: area(radius: 300, favorites: [outside]), seed: 4, hasPlanner: false)
        harness.run(seconds: 7_200, dt: 2)
        for sample in harness.samples {
            #expect(MovementGeodesy.distance(from: wanderCenter, to: sample.onPath) <= 300)
        }
        #expect(!harness.activities.contains { $0.contains("Far") })
    }

    @Test func straightLineAnswersAndNoPlannerBothWork() throws {
        let straight = try WanderHarness(area: area(radius: 300), seed: 2) {
            var route = AmbientRoutes.straight(mode: $0.mode, from: $0.waypoints[0], to: $0.waypoints[1])
            route.source = .straightLine
            return .success(route)
        }
        straight.run(seconds: 1_800, dt: 2)
        #expect(straight.samples.last!.distanceCoveredMeters > 100)

        let offline = try WanderHarness(area: area(radius: 300), seed: 2, hasPlanner: false)
        offline.run(seconds: 1_800, dt: 2)
        #expect(offline.requests.isEmpty)
        #expect(offline.samples.last!.distanceCoveredMeters > 100)
    }

    @Test func plannedLegsThatStrayFarOutsideTheCircleAreRejectedThenFallBackToAShortHop() throws {
        func strays(_ request: AmbientPlanRequest) -> PlannedRoute {
            let far = MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: 220)
            var route = AmbientRoutes.straight(mode: request.mode, points: [request.waypoints[0], far, request.waypoints[1]])
            route.source = .roads
            return route
        }
        let harness = try WanderHarness(area: area(radius: 200), seed: 9) { .success(strays($0)) }
        harness.run(seconds: 60, dt: 1)
        #expect(harness.requests.count == 3)
        #expect(harness.samples.last!.distanceCoveredMeters > 20)
        for sample in harness.samples {
            #expect(MovementGeodesy.distance(from: wanderCenter, to: sample.onPath) <= 200)
        }
        // Planner errors count the same way.
        let failing = try WanderHarness(area: area(radius: 200), seed: 9) { _ in
            .failure(ParrotError(code: "x", message: "down"))
        }
        failing.run(seconds: 60, dt: 1)
        #expect(failing.requests.count == 3)
        #expect(failing.samples.last!.distanceCoveredMeters > 20)
    }

    @Test func aLegWithATooLongConnectorRetriesAndFallsBackInsideTheCircle() throws {
        let radius = 8_000.0
        let harness = try WanderHarness(area: area(radius: radius)) { request in
            // The planned leg on its own is valid and fully inside the circle.
            let start = MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: radius - 2)
            let end = MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: radius - 1)
            return .success(AmbientRoutes.straight(mode: request.mode, from: start, to: end))
        }
        harness.run(seconds: 60)
        #expect(harness.requests.count == 3)
        #expect(harness.samples.last!.distanceCoveredMeters > 20)
        #expect(harness.samples.allSatisfy {
            MovementGeodesy.distance(from: wanderCenter, to: $0.onPath) <= 1_500
        })
    }

    @Test func activityNamesTheFavouriteAndWalksAreDescribed() throws {
        let cafe = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: 250), name: "Café", weight: 5)
        let unnamed = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 270, distance: 250))
        let harness = try WanderHarness(area: area(radius: 500, favorites: [cafe, unnamed]), seed: 4)
        harness.run(seconds: 12 * 3_600, dt: 5)
        #expect(harness.activities.contains("Walking to Café"))
        #expect(harness.activities.contains("Hanging out at Café"))
        #expect(harness.activities.contains("Walking to a favourite spot"))
        #expect(harness.activities.contains("Walking around"))
        #expect(harness.activities.contains("Hanging out"))

        let bike = try WanderHarness(area: area(radius: 500, mode: .bike), seed: 4)
        bike.run(seconds: 1_800, dt: 5)
        #expect(bike.activities.contains("Biking around"))
    }

    @Test func lingeringAtAFavouriteLastsMinutesAndShufflesOnlyAFewMetres() throws {
        let cafe = FavoriteSpot(coordinate: MovementGeodesy.destination(from: wanderCenter, bearing: 90, distance: 200), name: "Café", weight: 3)
        let harness = try WanderHarness(area: area(radius: 400, favorites: [cafe]), seed: 21)
        var spans: [[MovementSample]] = []
        var current: [MovementSample] = []
        for _ in 0..<(3 * 3_600 / 2) {
            harness.run(seconds: 2, dt: 2)
            let sample = harness.samples.last!
            if harness.source.activity?.description == "Hanging out at Café" {
                current.append(sample)
            } else if !current.isEmpty {
                spans.append(current)
                current = []
            }
        }
        let long = spans.filter { $0.count * 2 >= 300 }
        #expect(!long.isEmpty)
        for span in long {
            let anchor = span[0].onPath
            #expect(span.allSatisfy { MovementGeodesy.distance(from: anchor, to: $0.onPath) <= 12 })
            #expect(Set(span.map(\.onPath)).count > 1)
        }
    }

    @Test func wanderIsDeterministicForASeed() throws {
        let a = try WanderHarness(area: area(), seed: 77, settings: .init())
        let b = try WanderHarness(area: area(), seed: 77, settings: .init())
        a.run(seconds: 1_200, dt: 1)
        b.run(seconds: 1_200, dt: 1)
        #expect(a.samples == b.samples)
        #expect(a.requests.map(\.request) == b.requests.map(\.request))
    }
}
