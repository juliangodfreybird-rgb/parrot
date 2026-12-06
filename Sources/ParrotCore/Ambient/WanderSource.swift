import Foundation

/// Open-ended street exploration or trail walking. RoutePlayer owns the network
/// request and drives this source through the normal preview and phone ticks.
final class WanderSource: AmbientSource {
    private struct Stop {
        let favoriteIndex: Int
        let until: Double
    }

    private struct StreetSpan {
        let end: Double
        let name: String?
    }

    private let area: WanderArea
    private let start: Date
    private let isPark: Bool
    private var graph: StreetGraph
    private var node: Int
    private var favoriteNodes: [Int?]
    private var random: SplitMix64
    private var motion: AmbientMotion
    private var settings: MovementSettings
    private let motionSeed: UInt64
    private let signal: SignalLevel?
    /// Short walk from an off-graph start to the street; the only off-graph movement allowed.
    private var connector: [Coordinate] = []
    private var component: Set<Int> = []
    private var componentEdgeCount = 0
    private static let maxSnapDistance = 150.0
    private var clock = 0.0
    /// Relaxed stroll pace for the whole session (cruise speed, m/s), seeded.
    private let strollSpeed: Double

    private var visited: Set<Int> = []
    private var previousEdge: Int?
    private var coveragePath: ArraySlice<Int> = []
    private var detourPath: ArraySlice<Int> = []
    private var headingTo: Int?
    private var resting: Stop?
    private var availableAfter: [Int: Double] = [:]
    private var checkFavoritesAt: Double
    private var moving = false
    private var streetSpans: [StreetSpan] = []
    private var streetSpan = 0
    private var streetBatchBase = 0.0
    private var nextGraph: StreetGraph?
    private var usingFetchedStreets = false
    /// Town only: waiting for the street fetch to resolve; the walker stays still meanwhile.
    private var awaitingStreets = false
    /// Once walking, the graph never changes for the rest of the session.
    private var committed = false

    init(area: WanderArea, settings: MovementSettings, seed: UInt64, start: Date,
         signal: SignalLevel? = nil) throws(ParrotError) {
        guard area.mode != .drive else {
            throw ParrotError(code: "wander_no_driving", message:
                "Wander is for walking or biking. Choose Walk or Bike to wander around an area.")
        }
        guard area.center.isValid else {
            throw ParrotError(code: "wander_bad_area", message: "Pick a valid spot on the map to wander around.")
        }
        var area = area
        let origin: Coordinate
        let radii = WanderArea.radiusRange
        area.radiusMeters = area.radiusMeters.isFinite
            ? min(radii.upperBound, max(radii.lowerBound, area.radiusMeters)) : radii.lowerBound
        area.favorites = area.favorites.filter { $0.coordinate.isValid }
        self.start = start
        var pace = SplitMix64(state: seed ^ 0x5354_524F_4C4C_0001)
        strollSpeed = area.mode == .bike ? pace.uniform(in: 3.5...5) : pace.uniform(in: 0.9...1.2)

        switch area.style {
        case .town:
            isPark = false
            let request = StreetRequest(center: area.center, radius: area.radiusMeters, mode: area.mode)
            area.favorites = area.favorites.filter { request.contains($0.coordinate) }
            // Town walks real streets only: nothing moves until a fetched graph is adopted.
            graph = StreetGraph.Builder().build()
            node = 0
            origin = area.center
            favoriteNodes = area.favorites.map { _ in nil }
            awaitingStreets = true
        case let .park(paths):
            isPark = true
            let drawn = try ParkStreetGraph.build(paths: paths, near: area.center)
            guard !drawn.edges.isEmpty else {
                throw ParrotError(code: "wander_no_park_paths", message: "Draw at least one path for Park mode.")
            }
            let snapped = ParkStreetGraph.snapping([area.center] + area.favorites.map(\.coordinate), onto: drawn)
            graph = snapped.graph
            node = snapped.nodes[0]
            origin = snapped.graph.nodes[node]
            let reachable = Self.reachable(from: node, in: graph)
            favoriteNodes = snapped.nodes.dropFirst().map { reachable.contains($0) ? $0 : nil }
        }
        self.area = area
        var rng = SplitMix64(state: seed ^ 0x57414E4445520001)
        checkFavoritesAt = rng.uniform(in: 45...90)
        random = rng
        self.settings = settings
        self.signal = signal
        motionSeed = seed ^ 0x1234_5678
        motion = AmbientMotion(mode: area.mode, at: origin, settings: settings,
                               seed: motionSeed, signal: signal)
        Self.calm(&motion)
    }

    /// At a favourite the reported point stays put, re-fixing only every few minutes by a metre or so.
    private static func calm(_ motion: inout AmbientMotion) {
        motion.refixInterval = 120...300
        motion.refixMeters = 1...4
        motion.weakSignalSensitive = false
    }

    var request: StreetRequest? {
        isPark ? nil : StreetRequest(center: area.center, radius: area.radiusMeters, mode: area.mode)
    }

    var activity: AmbientActivity? {
        if awaitingStreets && !committed {
            return AmbientActivity(kind: .planning, description: "Loading streets…")
        }
        if let resting {
            let name = favoriteName(resting.favoriteIndex)
            return AmbientActivity(kind: .lingering, description: "Hanging out at \(name)",
                                   until: start.addingTimeInterval(resting.until))
        }
        if let headingTo {
            return AmbientActivity(kind: .moving, description: "Heading to \(favoriteName(headingTo))")
        }
        if isPark { return AmbientActivity(kind: .moving, description: "Walking the path") }
        let name = streetSpans.indices.contains(streetSpan) ? streetSpans[streetSpan].name : nil
        return AmbientActivity(kind: .moving, description: "Exploring \(name ?? "the streets")")
    }

    func update(settings: MovementSettings) {
        self.settings = settings
        motion.update(settings: settings)
    }

    /// Starts on the nearest real street edge; nil when none is within `maxSnapDistance`.
    /// The only connector is along that edge to its end node, never across property.
    private static func place(on graph: StreetGraph, from point: Coordinate)
        -> (node: Int, connector: [Coordinate], origin: Coordinate)? {
        guard let snap = graph.snap(point), snap.distance <= maxSnapDistance else { return nil }
        return (snap.node, [graph.nodes[snap.node]], snap.point)
    }

    private static func favoriteNodes(_ favorites: [FavoriteSpot], in graph: StreetGraph,
                                      component: Set<Int>) -> [Int?] {
        favorites.map { graph.snap($0.coordinate, within: component)?.node }
    }

    /// Hold still at the start until the street fetch resolves (`useStreets`).
    func holdForStreets() {
        guard !isPark, !committed else { return }
        awaitingStreets = true
        motion = AmbientMotion(mode: area.mode, at: area.center, settings: settings,
                               seed: motionSeed, signal: signal)
        Self.calm(&motion)
        motion.hold(seed: random.nextSeed())
    }

    /// True for a town session that has not yet been given streets (nothing moves).
    var isAwaitingStreets: Bool { !isPark && !committed && awaitingStreets }

    /// Real streets are only ever adopted before the walk starts. Returns false when no
    /// street lies within snapping distance of the start (the session should fail).
    @discardableResult
    func useStreets(_ graph: StreetGraph) -> Bool {
        guard !isPark, !committed, !graph.edges.isEmpty,
              Self.place(on: graph, from: area.center) != nil else { return false }
        nextGraph = graph
        awaitingStreets = false
        return true
    }

    func advance(by dt: TimeInterval) -> MovementSample {
        var remaining = dt.isFinite ? max(0, dt) : 0
        var sample: MovementSample
        repeat {
            let step = min(1, remaining)
            if resting == nil {
                if !committed {
                    if let nextGraph {
                        switchGraph(to: nextGraph, fetched: true)
                    } else if !awaitingStreets {
                        committed = true
                    }
                }
                if !moving && (committed || !awaitingStreets) { startStretch() }
            }
            clock += step
            remaining -= step
            sample = motion.advance(by: step, clock: clock)
            if let resting {
                if clock >= resting.until { self.resting = nil }
            } else if sample.finished && moving {
                moving = false
                if let headingTo, detourPath.isEmpty { arrive(at: headingTo) }
            }
            while streetSpan + 1 < streetSpans.count,
                  sample.distanceCoveredMeters - streetBatchBase >= streetSpans[streetSpan].end {
                streetSpan += 1
            }
        } while remaining > 1e-9

        if !isPark {
            let limit = area.radiusMeters * 1.05
            if MovementGeodesy.distance(from: area.center, to: sample.reported) > limit {
                sample.reported = MovementGeodesy.destination(
                    from: area.center, bearing: MovementGeodesy.bearing(from: area.center, to: sample.reported),
                    distance: limit - 0.000_001)
            }
        }
        sample.finished = false
        sample.progress = 0
        return sample
    }

    private func switchGraph(to next: StreetGraph, fetched: Bool) {
        nextGraph = nil
        committed = true
        guard let placed = Self.place(on: next, from: area.center) else { return }
        motion = AmbientMotion(mode: area.mode, at: placed.origin, settings: settings,
                               seed: motionSeed, signal: signal)
        Self.calm(&motion)
        graph = next
        usingFetchedStreets = fetched
        node = placed.node
        connector = placed.connector
        component = next.reachableNodes(from: node)
        componentEdgeCount = next.edges.filter { component.contains($0.a) }.count
        favoriteNodes = Self.favoriteNodes(area.favorites, in: next, component: component)
        previousEdge = nil
        visited.removeAll()
        coveragePath = []
        detourPath = []
        headingTo = nil
        moving = false
    }

    private func startStretch() {
        if headingTo == nil && connector.isEmpty { considerFavorite() }
        if let headingTo, detourPath.isEmpty {
            arrive(at: headingTo)
            return
        }

        var points = [motion.position]
        var segments: [RouteSegment] = []
        var length = 0.0
        streetSpans.removeAll(keepingCapacity: true)
        streetSpan = 0
        streetBatchBase = motion.lastSample?.distanceCoveredMeters ?? 0

        func append(_ coordinate: Coordinate, kind: RoadKind, name: String?) {
            length += MovementGeodesy.distance(from: points[points.count - 1], to: coordinate)
            segments.append(RouteSegment(startIndex: points.count - 1, endIndex: points.count,
                                         typicalSpeedMps: nil, roadKind: kind))
            points.append(coordinate)
            streetSpans.append(StreetSpan(end: length, name: name))
        }
        for point in connector where MovementGeodesy.distance(from: points[points.count - 1], to: point) >= 0.05 {
            append(point, kind: .footpath, name: nil)
        }
        connector = []
        // Batch nearby junctions to carry speed and GPS wobble through ordinary turns.
        while length < strollSpeed * 70 || points.count < 2 {
            let id: Int
            if headingTo != nil {
                guard let next = detourPath.popFirst() else { break }
                id = next
            } else {
                id = explorationEdge()
            }
            let edge = graph.edges[id]
            node = edge.other(than: node)
            append(graph.nodes[node], kind: edge.kind, name: edge.name)
            if !isPark {
                visited.insert(id)
                if visited.count >= componentEdgeCount {
                    visited.removeAll(keepingCapacity: true)
                    coveragePath = []
                }
            }
            previousEdge = id
            if points.count >= 129 { break }
        }

        let route = PlannedRoute(mode: area.mode, waypoints: [points[0], points[points.count - 1]],
                                 path: points, segments: segments, distanceMeters: length,
                                 expectedDuration: length / strollSpeed,
                                 source: usingFetchedStreets ? .roads : .straightLine)
        // Each stretch drifts a few percent around the session pace; junction batches
        // are short, so these changes read as brief slow-downs at turns.
        let pace = strollSpeed * random.uniform(in: 0.93...1.05)
        motion.move(route: route, speedFactor: pace / (area.mode.defaultSpeedMps * 1.09), seed: random.nextSeed())
        moving = true
    }

    private func explorationEdge() -> Int {
        let options = graph.adjacent[node]
        if isPark { return chooseTurn(from: options) }
        if let next = coveragePath.popFirst() { return next }
        let unvisited = options.filter { !visited.contains($0) }
        if !unvisited.isEmpty { return chooseTurn(from: unvisited) }
        coveragePath = graph.pathToUnvisited(from: node, visited: visited, previous: previousEdge)[...]
        if coveragePath.isEmpty {
            // Component fully covered: begin a new pass. Still only ever walks graph edges.
            visited.removeAll(keepingCapacity: true)
            return chooseTurn(from: options)
        }
        return coveragePath.popFirst()!
    }

    private func chooseTurn(from options: [Int]) -> Int {
        let otherOptions = options.filter { $0 != previousEdge }
        let choices = otherOptions.isEmpty ? options : otherOptions
        guard choices.count > 1 else { return choices[0] }
        let center = graph.nodes[node]
        let incoming = previousEdge.map {
            MovementGeodesy.bearing(from: center, to: graph.nodes[graph.edges[$0].other(than: node)])
        }
        // Gently favor continuing straight while keeping alternative turns possible.
        var best = choices[0]
        var bestScore = -Double.infinity
        for id in choices {
            let outgoing = MovementGeodesy.bearing(from: center, to: graph.nodes[graph.edges[id].other(than: node)])
            let alignment = incoming.map { -cos(($0 - outgoing) * .pi / 180) } ?? 0
            let score = random.uniform() + 0.22 * alignment
            if score > bestScore {
                bestScore = score
                best = id
            }
        }
        return best
    }

    private func considerFavorite() {
        guard clock >= checkFavoritesAt else { return }
        checkFavoritesAt = clock + random.uniform(in: 50...110)
        let candidates = favoriteNodes.indices.filter {
            favoriteNodes[$0] != nil && clock >= availableAfter[$0, default: 0]
        }
        let total = candidates.reduce(0) { $0 + weight($1) }
        guard total > 0, random.uniform() < min(0.82, 0.13 * Double(total)) else { return }
        var pick = random.uniform() * Double(total)
        for index in candidates {
            pick -= Double(weight(index))
            guard pick < 0, let destination = favoriteNodes[index],
                  let path = graph.shortestPath(from: node, to: destination) else { continue }
            headingTo = index
            detourPath = path[...]
            coveragePath = []
            return
        }
    }

    private func arrive(at index: Int) {
        let minutes: ClosedRange<Double>
        switch weight(index) {
        case 1: minutes = 3...8
        case 2: minutes = 6...12
        case 3: minutes = 10...20
        case 4: minutes = 15...30
        default: minutes = 25...45
        }
        let duration = random.uniform(in: minutes) * 60
        let until = clock + duration
        availableAfter[index] = until + random.uniform(in: 600...1_800)
        checkFavoritesAt = until + random.uniform(in: 45...90)
        resting = Stop(favoriteIndex: index, until: until)
        headingTo = nil
        motion.hold(seed: random.nextSeed())
    }

    private func weight(_ index: Int) -> Int { min(5, max(1, area.favorites[index].weight)) }
    private func favoriteName(_ index: Int) -> String { area.favorites[index].name ?? "a favourite spot" }

    private static func reachable(from node: Int, in graph: StreetGraph) -> Set<Int> {
        var seen = Set([node])
        var pending = [node]
        while let current = pending.popLast() {
            for id in graph.adjacent[current] {
                let next = graph.edges[id].other(than: current)
                if seen.insert(next).inserted { pending.append(next) }
            }
        }
        return seen
    }
}
