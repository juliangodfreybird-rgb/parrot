import Foundation
import Testing
@testable import ParrotCore

let wanderCenter = Coordinate(latitude: 40.002, longitude: -75.002)
private let wanderStart = Date(timeIntervalSince1970: 1_700_000_000)

func wanderPoint(_ east: Double, _ north: Double) -> Coordinate {
    MovementGeodesy.offset(from: wanderCenter, east: east, north: north)
}

private func distance(_ point: Coordinate, from a: Coordinate, to b: Coordinate) -> (Double, Double) {
    let plane = WanderPlane(origin: point)
    let start = plane.point(a), end = plane.point(b)
    let offset = end - start
    let fraction = min(1, max(0, -(start.x * offset.x + start.y * offset.y)
        / (offset.x * offset.x + offset.y * offset.y)))
    let nearest = start + fraction * offset
    return (hypot(nearest.x, nearest.y), fraction)
}

struct AmbientWanderTests {
    @Test func wanderRefusesToDriveAndEmptyParksFailWithPlainEnglish() async throws {
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 1)
        let target = PlaybackTarget.preview(timeScale: 1)
        await player.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 100, mode: .drive)),
                                  settings: .init(), target: target)
        guard case let .failed(driveError) = await player.state else {
            Issue.record("Expected Wander to reject driving.")
            return
        }
        #expect(driveError.code == "wander_no_driving")
        for paths in [[], [[wanderCenter]], [[wanderCenter, wanderCenter]],
                      [[wanderCenter, Coordinate(latitude: 100, longitude: 0)]]] {
            let area = WanderArea(center: wanderCenter, radiusMeters: 100, style: .park(paths: paths))
            await player.startAmbient(.wander(area), settings: .init(), target: target)
            guard case let .failed(parkError) = await player.state else {
                Issue.record("Expected empty Park mode to fail.")
                continue
            }
            #expect(parkError.message == "Draw at least one path for Park mode.")
        }
    }

    @Test func parkStartsOnTheDrawingWithoutACircle() throws {
        let start = wanderPoint(100, 0)
        let paths = [[wanderPoint(0, 100)], [start, wanderPoint(200, 0)]]
        let area = try #require(WanderArea(parkPaths: paths))
        var legacy = area
        legacy.center = Coordinate(latitude: 100, longitude: 0)
        legacy.radiusMeters = 1

        for park in [area, legacy] {
            let source = try WanderSource(area: park, settings: .init(), seed: 18, start: wanderStart)
            #expect(source.request == nil)
            #expect(MovementGeodesy.distance(from: start, to: source.advance(by: 0).onPath) < 0.01)
        }
    }

    @Test func townCoversTheGridBeforeRepeatingMuchAndStartsAnotherPass() throws {
        var builder = StreetGraph.Builder()
        for row in 0..<4 {
            for column in 0..<4 {
                let node = builder.node(wanderPoint(Double(column) * 40 - 60, Double(row) * 40 - 60))
                if column > 0 { builder.connect(node - 1, node, name: "Elm St") }
                if row > 0 { builder.connect(node - 4, node, name: "Oak St") }
            }
        }
        let graph = builder.build()
        let source = try town(seed: 144)
        source.useStreets(graph)
        var streetOrder: [Int] = []
        var seen = Set<Int>()
        var lastMovement = 0
        var lastDistance = 0.0
        var hadNamedActivity = false
        let coverageDeadline = 2_300
        for second in 1...3_400 {
            let sample = source.advance(by: 1)
            let current = graph.edges.indices.first { id in
                let edge = graph.edges[id]
                let (offset, fraction) = distance(sample.onPath, from: graph.nodes[edge.a], to: graph.nodes[edge.b])
                return offset < 0.1 && (0.22...0.78).contains(fraction)
            }
            if let current, streetOrder.last != current {
                streetOrder.append(current)
                if second <= coverageDeadline { seen.insert(current) }
            }
            if sample.distanceCoveredMeters > lastDistance + 0.02 {
                lastDistance = sample.distanceCoveredMeters
                lastMovement = second
            }
            #expect(second - lastMovement < 60)
            hadNamedActivity = hadNamedActivity || source.activity?.description == "Exploring Elm St"
            #expect(!sample.finished)
        }
        #expect(seen.count >= 22, "Only visited \(seen.count) of \(graph.edges.count) streets in time")
        #expect(Set(streetOrder).count == graph.edges.count)
        let early = streetOrder.prefix(24)
        #expect(Set(early).count >= 19)
        #expect(streetOrder.count > graph.edges.count + 10)
        #expect(hadNamedActivity)
    }

    @Test func townHeadsToAFavouriteOnTheGraphAndRestsThere() throws {
        let node = wanderPoint(90, 0)
        let favorite = FavoriteSpot(coordinate: wanderPoint(93, 7), name: "Café", weight: 5)
        let outside = FavoriteSpot(coordinate: wanderPoint(500, 0), name: "Outside", weight: 5)
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderCenter), b = builder.node(node)
        builder.connect(a, b, name: "Elm St")
        let source = try town(seed: 4, favorites: [favorite, outside])
        source.useStreets(builder.build())
        var heading = false
        for _ in 0..<2_000 {
            let sample = source.advance(by: 1)
            let activity = try #require(source.activity)
            #expect(!activity.description.contains("Outside"))
            if activity.description == "Heading to Café" { heading = true }
            if activity.description == "Hanging out at Café" {
                #expect(sample.onPath == node)
                #expect((activity.until?.timeIntervalSince(wanderStart) ?? 0) - sample.elapsed >= 900)
                return
            }
        }
        Issue.record("The town walk didn't detour to the café.")
    }

    @Test(arguments: [TravelMode.walk, .bike])
    func wanderIsARelaxedStroll(mode: TravelMode) throws {
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderPoint(-250, 0)), b = builder.node(wanderPoint(250, 0))
        builder.connect(a, b)
        var speeds = Set<Double>()
        for seed in UInt64(1)...6 {
            let source = try town(seed: seed, mode: mode)
            source.holdForStreets()
            source.useStreets(builder.build())
            _ = source.advance(by: 30)
            let before = source.advance(by: 1).distanceCoveredMeters
            let after = source.advance(by: 240).distanceCoveredMeters
            let speed = (after - before) / 240
            speeds.insert((speed * 100).rounded())
            #expect(mode == .walk ? (0.8...1.3).contains(speed) : (3.0...5.3).contains(speed), "speed \(speed)")
        }
        #expect(speeds.count > 1)
    }

    /// Runs a one-street town until the walker settles at the favourite; returns the linger
    /// length in seconds and how many times the reported point changed during it.
    private func linger(weight: Int, seed: UInt64) throws -> (duration: Double, changes: Int) {
        let favorite = FavoriteSpot(coordinate: wanderPoint(60, 0), name: "Café", weight: weight)
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderCenter), b = builder.node(wanderPoint(60, 0))
        builder.connect(a, b, name: "Elm St")
        let source = try town(seed: seed, favorites: [favorite])
        source.holdForStreets()
        source.useStreets(builder.build())
        var changes = 0
        var last: Coordinate?
        var begin: Double?
        for second in 1...6_000 {
            let sample = source.advance(by: 1)
            let lingering = source.activity?.kind == .lingering
            if lingering {
                begin = begin ?? Double(second)
                if let last, last != sample.reported { changes += 1 }
                last = sample.reported
            } else if let begin {
                return (Double(second) - begin, changes)
            }
        }
        Issue.record("No linger finished")
        return (0, 0)
    }

    @Test func lingeringHoldsStillAndLongerForHeavierFavourites() throws {
        var lowest5 = Double.infinity, highest1 = 0.0
        for seed in UInt64(1)...4 {
            let light = try linger(weight: 1, seed: seed)
            let heavy = try linger(weight: 5, seed: seed)
            #expect((150...510).contains(light.duration))
            #expect((1_450...2_750).contains(heavy.duration))
            highest1 = max(highest1, light.duration)
            lowest5 = min(lowest5, heavy.duration)
            // ~30 min of lingering: only occasional small re-fixes, never per-second drift.
            #expect(Double(heavy.changes) < 20 * heavy.duration / 1_800)
        }
        #expect(lowest5 > highest1)
    }

    @Test func townStartingOnADeadEndRetracesAndNeverLeavesTheGraph() throws {
        var builder = StreetGraph.Builder()
        let d = builder.node(wanderCenter), j = builder.node(wanderPoint(100, 0))
        let n = builder.node(wanderPoint(100, 100)), s = builder.node(wanderPoint(100, -100))
        let x = builder.node(wanderPoint(-250, 250)), y = builder.node(wanderPoint(-200, 250))
        builder.connect(d, j); builder.connect(j, n); builder.connect(j, s); builder.connect(x, y)
        let main = [(wanderCenter, wanderPoint(100, 0)), (wanderPoint(100, 0), wanderPoint(100, 100)),
                    (wanderPoint(100, 0), wanderPoint(100, -100))]
        let island = FavoriteSpot(coordinate: wanderPoint(-225, 250), name: "Island", weight: 5)
        let source = try town(seed: 9, favorites: [island])
        source.useStreets(builder.build())
        var maxOff = 0.0, sawNorth = false, sawSouth = false
        for _ in 0..<3_000 {
            let p = source.advance(by: 1).onPath
            maxOff = max(maxOff, main.map { distance(p, from: $0.0, to: $0.1).0 }.min()!)
            if MovementGeodesy.distance(from: p, to: wanderPoint(100, 100)) < 3 { sawNorth = true }
            if MovementGeodesy.distance(from: p, to: wanderPoint(100, -100)) < 3 { sawSouth = true }
        }
        #expect(maxOff < 1.5)
        #expect(sawNorth && sawSouth)
    }

    @Test func streetsFurtherThan150MetresFromTheStartAreRefused() throws {
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderPoint(250, 0)), b = builder.node(wanderPoint(250, 100))
        builder.connect(a, b)
        let source = try town(seed: 2)
        source.holdForStreets()
        #expect(!source.useStreets(builder.build()))
        for _ in 0..<30 { #expect(MovementGeodesy.distance(from: source.advance(by: 1).onPath, to: wanderCenter) < 0.5) }
        #expect(source.activity?.kind == .planning)
    }

    @Test func townWithoutStreetsNeverMoves() throws {
        let source = try town(seed: 3)
        for _ in 0..<300 { #expect(MovementGeodesy.distance(from: source.advance(by: 1).onPath, to: wanderCenter) < 0.5) }
    }

    private func realStreet() -> StreetGraph {
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderPoint(60, 0)), b = builder.node(wanderPoint(60, 250))
        builder.connect(a, b)
        return builder.build()
    }

    private func offRealStreet(_ p: Coordinate) -> Double {
        distance(p, from: wanderPoint(60, 0), to: wanderPoint(60, 250)).0
    }

    @Test func delayedStreetsHoldStillThenStartDirectlyOnTheStreet() throws {
        let source = try town(seed: 5)
        source.holdForStreets()
        for _ in 0..<40 {
            let sample = source.advance(by: 1)
            #expect(MovementGeodesy.distance(from: sample.onPath, to: wanderCenter) < 0.5)
            #expect(sample.reported == sample.onPath)
        }
        #expect(source.activity?.kind == .planning)
        source.useStreets(realStreet())
        #expect(source.isAwaitingStreets)
        #expect(source.activity?.kind == .planning)
        let first = source.advance(by: 1)
        #expect(MovementGeodesy.distance(from: first.reported, to: wanderPoint(60, 0)) < 0.01)
        #expect(!source.isAwaitingStreets)
        var maxOff = 0.0
        for _ in 0..<120 {
            maxOff = max(maxOff, offRealStreet(source.advance(by: 1).onPath))
        }
        #expect(maxOff < 2)
        #expect(source.activity?.kind == .moving)
    }

    @Test func aLateGraphIsIgnoredOnceWalkingAndTheWalkerStaysOnFetchedEdges() throws {
        let source = try town(seed: 6)
        source.holdForStreets()
        source.useStreets(realStreet())
        for _ in 0..<30 { _ = source.advance(by: 1) }
        var other = StreetGraph.Builder()
        let a = other.node(wanderPoint(-100, 0)), b = other.node(wanderPoint(-100, 100))
        other.connect(a, b)
        source.useStreets(other.build())
        var maxOff = 0.0
        for _ in 0..<400 { maxOff = max(maxOff, offRealStreet(source.advance(by: 1).onPath)) }
        #expect(maxOff < 2)
    }

    @Test func revokingMidWalkKeepsTheDownloadedStreets() throws {
        let source = try town(seed: 7)
        source.holdForStreets()
        source.useStreets(realStreet())
        for _ in 0..<30 { _ = source.advance(by: 1) }
        var maxOff = 0.0
        for _ in 0..<300 {
            maxOff = max(maxOff, offRealStreet(source.advance(by: 1).onPath))
        }
        #expect(maxOff < 2)
    }

    @Test func parkSplitsCrossingsAndJoinsNearbyEndpoints() throws {
        let trails = [
            [wanderPoint(-100, 0), wanderPoint(100, 0)],
            [wanderPoint(0, -100), wanderPoint(0, 100)],
            [wanderPoint(54, 7), wanderPoint(54, 70)],
        ]
        let graph = try ParkStreetGraph.build(paths: trails, near: wanderCenter)
        let junction = try #require(graph.nearestNode(to: wanderCenter))
        #expect(MovementGeodesy.distance(from: graph.nodes[junction], to: wanderCenter) < 0.05)
        #expect(graph.adjacent[junction].count == 4)
        let far = try #require(graph.nearestNode(to: trails[2][1]))
        let path = try #require(graph.shortestPath(from: junction, to: far))
        #expect(path.count == 2)
        let snap = try #require(graph.nearestNode(to: wanderPoint(54, 0)))
        #expect(MovementGeodesy.distance(from: graph.nodes[snap], to: wanderPoint(54, 0)) < 0.01)
        #expect(graph.adjacent[snap].count == 3)
        #expect(graph.edges.allSatisfy { $0.drawn })
    }

    @Test(arguments: [false, true])
    func parkWalkerTurnsOntoAnotherPathAtAJunction(endpointJoin: Bool) throws {
        let start = wanderPoint(-75, 0)
        let branch = endpointJoin
            ? [wanderCenter, wanderPoint(0, 80)]
            : [wanderPoint(-40, -40 * sqrt(3)), wanderPoint(40, 40 * sqrt(3))]
        let area = WanderArea(center: start, radiusMeters: 300,
                              style: .park(paths: [[start, wanderPoint(75, 0)], branch]))
        let source = try WanderSource(area: area, settings: .init(), seed: 18, start: wanderStart)
        #expect(MovementGeodesy.distance(from: start, to: source.advance(by: 0).onPath) < 0.01)
        var turned = false
        for _ in 0..<450 {
            let sample = source.advance(by: 1)
            if abs(WanderPlane(origin: wanderCenter).point(sample.onPath).y) > 10 {
                turned = true
                break
            }
        }
        #expect(turned)
    }

    @Test func parkSplitsASelfCrossingIntoAJunction() throws {
        let loop = [wanderPoint(-60, 0), wanderPoint(60, 0), wanderPoint(60, 80),
                    wanderPoint(0, 80), wanderPoint(0, -60)]
        let graph = try ParkStreetGraph.build(paths: [loop], near: wanderCenter)
        let junction = try #require(graph.nearestNode(to: wanderCenter))
        #expect(MovementGeodesy.distance(from: graph.nodes[junction], to: wanderCenter) < 0.05)
        #expect(graph.adjacent[junction].count == 4)
    }

    @Test func parkClosedLoopIsACycleAndTheWalkerStaysOnIt() throws {
        let corners = [wanderPoint(-50, -50), wanderPoint(50, -50), wanderPoint(50, 50), wanderPoint(-50, 50)]
        let loop = corners + [corners[0]]
        let graph = try ParkStreetGraph.build(paths: [loop], near: wanderCenter)
        #expect(graph.nodes.count == 4)
        #expect(graph.edges.count == 4)
        #expect(graph.adjacent.allSatisfy { $0.count == 2 })
        let source = try park(seed: 5, paths: [loop], favorites: [])
        var farthest = 0.0
        for _ in 0..<2000 {
            let sample = source.advance(by: 1)
            let off = (0..<4).map { distance(sample.onPath, from: corners[$0], to: corners[($0 + 1) % 4]).0 }.min()!
            #expect(off < 0.06)
            farthest = max(farthest, MovementGeodesy.distance(from: sample.onPath, to: corners[0]))
        }
        #expect(farthest > 90)
    }

    @Test func parallelParkTrailsStayDisconnected() throws {
        let trails = [0.0, 8].map { north in
            [-100.0, -25, 25, 100].map { wanderPoint($0, north) }
        }
        let graph = try ParkStreetGraph.build(paths: trails, near: wanderCenter)
        let a = try #require(graph.nearestNode(to: trails[0][0]))
        let b = try #require(graph.nearestNode(to: trails[1][0]))
        #expect(graph.edges.count == 6)
        #expect(graph.shortestPath(from: a, to: b) == nil)

        let favorite = FavoriteSpot(coordinate: trails[1][2], name: "Other trail", weight: 5)
        let source = try park(seed: 18, paths: trails, favorites: [favorite])
        for _ in 0..<600 {
            let sample = source.advance(by: 1)
            #expect(distance(sample.onPath, from: trails[0][0], to: trails[0][3]).0 < 0.05)
        }
    }

    @Test func retracedParkSegmentsAreDeduplicatedBeforeTheSweep() throws {
        let a = wanderPoint(-50, 0)
        let b = wanderPoint(50, 0)
        let drawing = (0...50_000).map { $0.isMultiple(of: 2) ? a : b }
        let graph = try ParkStreetGraph.build(paths: [drawing], near: wanderCenter)
        #expect(graph.nodes.count == 2)
        #expect(graph.edges.count == 1)
    }

    @Test func overlappingParkSegmentsProduceUniqueCutsAndEdges() throws {
        let trails = [
            [wanderPoint(-100, 0), wanderPoint(100, 0)],
            [wanderPoint(-40, 0), wanderPoint(40, 0)],
            [wanderPoint(0, -50), wanderPoint(0, 50)],
        ]
        let graph = try ParkStreetGraph.build(paths: trails, near: wanderCenter)
        let crossing = try #require(graph.nearestNode(to: wanderCenter))
        #expect(graph.nodes.count == 7)
        #expect(graph.edges.count == 6)
        #expect(graph.adjacent[crossing].count == 4)
    }

    @Test func parkCandidatePairBudgetAlsoAppliesWithoutCrossings() {
        let trails = (0..<720).map { index in
            let north = Double(index) / 100
            return [wanderPoint(-500, north), wanderPoint(500, north)]
        }
        #expect(throws: ParrotError(code: "wander_park_paths_too_complex",
                                  message: "These paths are too complex — simplify the drawing.")) {
            try ParkStreetGraph.build(paths: trails, near: wanderCenter)
        }
    }

    @Test func denseParkCrossingsFailWithASimplificationMessage() {
        let horizontals = (0..<170).map { y in [wanderPoint(-500, Double(y)), wanderPoint(500, Double(y))] }
        let verticals = (0..<170).map { x in [wanderPoint(Double(x), -500), wanderPoint(Double(x), 500)] }
        #expect(throws: ParrotError(code: "wander_park_paths_too_complex",
                                  message: "These paths are too complex — simplify the drawing.")) {
            try park(seed: 18, paths: horizontals + verticals, favorites: [])
        }
    }

    @Test func parkRemainsOnThePathsAndReturnsToTheSnappedFavouriteAfterCooldown() throws {
        let trails = [
            [wanderPoint(-140, 0), wanderPoint(140, 0)],
            [wanderPoint(0, -130), wanderPoint(0, 130)],
        ]
        let cafe = FavoriteSpot(coordinate: wanderPoint(76, 22), name: "Café", weight: 5)
        let source = try park(seed: 18, paths: trails, favorites: [cafe])
        var visits: [(start: Double, end: Double)] = []
        var lastLingerEnd: Date?
        var walkedVertical = false
        var walkedHorizontal = false
        var heading = false
        for _ in 0..<6_500 {
            let sample = source.advance(by: 1)
            let activity = try #require(source.activity)
            let reportedOffset = trails.map { distance(sample.reported, from: $0[0], to: $0[1]).0 }.min()!
            let trueOffset = trails.map { distance(sample.onPath, from: $0[0], to: $0[1]).0 }.min()!
            #expect(reportedOffset < 8.6)
            #expect(trueOffset < 0.06)
            walkedVertical = walkedVertical || distance(sample.onPath, from: trails[0][0], to: trails[0][1]).0 > 40
            walkedHorizontal = walkedHorizontal || distance(sample.onPath, from: trails[1][0], to: trails[1][1]).0 > 40
            if activity.description == "Heading to Café" { heading = true }
            if let until = activity.until, until != lastLingerEnd {
                #expect(activity.description == "Hanging out at Café")
                let end = until.timeIntervalSince(wanderStart)
                #expect((1_500...2_700).contains(end - sample.elapsed))
                #expect(MovementGeodesy.distance(from: sample.onPath, to: wanderPoint(76, 0)) < 0.08)
                if let previous = visits.last { #expect(sample.elapsed >= previous.end + 600) }
                visits.append((sample.elapsed, end))
                lastLingerEnd = until
                heading = false
            }
        }
        #expect(walkedVertical && walkedHorizontal)
        #expect(visits.count >= 2)
    }

    @Test func weakSignalBikeParkWobbleStaysWithinTheCapAndTheTruePathIsUnchanged() throws {
        let trails = [[wanderPoint(-140, 0), wanderPoint(140, 0)], [wanderPoint(0, -130), wanderPoint(0, 130)]]
        let source = try WanderSource(
            area: WanderArea(center: wanderCenter, radiusMeters: 300, mode: .bike, style: .park(paths: trails)),
            settings: .init(), seed: 7, start: wanderStart, signal: .one)
        for _ in 0..<2_000 {
            let sample = source.advance(by: 1)
            let reportedOffset = trails.map { distance(sample.reported, from: $0[0], to: $0[1]).0 }.min()!
            let trueOffset = trails.map { distance(sample.onPath, from: $0[0], to: $0[1]).0 }.min()!
            #expect(reportedOffset <= 8.6)
            #expect(trueOffset < 0.06)
        }
    }

    @Test func identicalSeedsRepeatParkAndTownSamplesAndActivity() throws {
        for style in [WanderStyle.town, .park(paths: [
            [wanderPoint(-80, 0), wanderPoint(80, 0)], [wanderPoint(0, -120), wanderPoint(0, 120)],
        ])] {
            let area = WanderArea(center: wanderCenter, radiusMeters: 300,
                                  favorites: [FavoriteSpot(coordinate: wanderPoint(22, 12), weight: 5)], style: style)
            let a = try WanderSource(area: area, settings: .init(), seed: 42, start: wanderStart)
            let b = try WanderSource(area: area, settings: .init(), seed: 42, start: wanderStart)
            for _ in 0..<500 {
                #expect(a.advance(by: 2.5) == b.advance(by: 2.5))
                #expect(a.activity == b.activity)
            }
        }
    }

    private func town(seed: UInt64, radius: Double = 300, mode: TravelMode = .walk, wobble: Bool = false,
                      favorites: [FavoriteSpot] = []) throws -> WanderSource {
        try WanderSource(area: WanderArea(center: wanderCenter, radiusMeters: radius, favorites: favorites, mode: mode),
                         settings: .init(gpsWobble: wobble), seed: seed, start: wanderStart)
    }

    private func park(seed: UInt64, paths: [[Coordinate]], favorites: [FavoriteSpot]) throws -> WanderSource {
        try WanderSource(area: WanderArea(center: wanderCenter, radiusMeters: 300, favorites: favorites,
                                          style: .park(paths: paths)),
                         settings: .init(), seed: seed, start: wanderStart)
    }
}
