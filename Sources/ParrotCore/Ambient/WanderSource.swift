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
    private let synthetic: StreetGraph?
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
    private var nextIsFetched = false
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

        switch area.style {
        case .town:
            isPark = false
            let request = StreetRequest(center: area.center, radius: area.radiusMeters, mode: area.mode)
            area.favorites = area.favorites.filter { request.contains($0.coordinate) }
            let streets = StreetGraph.synthetic(center: area.center, radius: area.radiusMeters, mode: area.mode)
            graph = streets
            synthetic = streets
            let placed = Self.place(on: streets, from: area.center)!
            node = placed.node
            connector = placed.connector
            origin = placed.origin
            let reach = streets.reachableNodes(from: node)
            component = reach
            componentEdgeCount = streets.edges.filter { reach.contains($0.a) }.count
            favoriteNodes = Self.favoriteNodes(area.favorites, in: streets, component: reach)
        case let .park(paths):
            isPark = true
            synthetic = nil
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

    /// One short connector from `point` to the nearest street, or a direct start on the
    /// street when it is too far to walk across property.
    private static func place(on graph: StreetGraph, from point: Coordinate)
        -> (node: Int, connector: [Coordinate], origin: Coordinate)? {
        guard let snap = graph.snap(point) else { return nil }
        let end = graph.nodes[snap.node]
        if snap.distance > maxSnapDistance { return (snap.node, [end], snap.point) }
        return (snap.node, [snap.point, end], point)
    }

    private static func favoriteNodes(_ favorites: [FavoriteSpot], in graph: StreetGraph,
                                      component: Set<Int>) -> [Int?] {
        favorites.map { graph.snap($0.coordinate, within: component)?.node }
    }

    /// Hold still at the start until the street fetch resolves (`useStreets` or `useSyntheticStreets`).
    func holdForStreets() {
        guard !isPark, !committed, !awaitingStreets else { return }
        awaitingStreets = true
        motion = AmbientMotion(mode: area.mode, at: area.center, settings: settings,
                               seed: motionSeed, signal: signal)
        motion.hold(seed: random.nextSeed())
    }

    /// Real streets are only ever adopted before the walk starts; later arrivals are ignored.
    func useStreets(_ graph: StreetGraph) {
        guard !isPark, !committed, !graph.edges.isEmpty else { return }
        nextGraph = graph
        nextIsFetched = true
        awaitingStreets = false
    }

    /// The fetch failed, timed out or was revoked. Before the walk starts this selects the
    /// synthetic grid; once walking it changes nothing.
    func useSyntheticStreets() {
        guard !isPark, !committed else { return }
        if awaitingStreets {
            nextGraph = synthetic
            nextIsFetched = false
            awaitingStreets = false
        } else if nextIsFetched {
            nextGraph = nil
            nextIsFetched = false
        }
    }

    func advance(by dt: TimeInterval) -> MovementSample {
        var remaining = dt.isFinite ? max(0, dt) : 0
        var sample: MovementSample
        repeat {
            let step = min(1, remaining)
            if resting == nil {
                if !committed {
                    if let nextGraph {
                        switchGraph(to: nextGraph, fetched: nextIsFetched)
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
        while length < area.mode.defaultSpeedMps * 70 || points.count < 2 {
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
                                 expectedDuration: length / area.mode.defaultSpeedMps,
                                 source: usingFetchedStreets ? .roads : .straightLine)
        motion.move(route: route, speedFactor: 1, seed: random.nextSeed())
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
        let strength = Double(weight(index) - 1)
        let duration = isPark
            ? 120 + 135 * strength + random.uniform(in: 0...240)
            : random.uniform(in: (300 + 150 * strength)...(900 + 375 * strength))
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
