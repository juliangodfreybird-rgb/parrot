import Foundation

/// Open-ended street exploration or trail walking. RoutePlayer owns the network
/// request and drives this source through the normal preview and phone ticks.
final class WanderSource: AmbientSource {
    private let source: any AmbientSource
    private var town: TownWander? { source as? TownWander }

    init(area: WanderArea, settings: MovementSettings, seed: UInt64, start: Date,
         signal: SignalLevel? = nil, startingAt entry: Coordinate? = nil) throws(ParrotError) {
        guard area.mode != .drive else {
            throw ParrotLog.recorded(.wander, code: "wander_no_driving", message:
                "Wander is for walking or biking. Choose Walk or Bike to wander around an area.")
        }
        switch area.style {
        case .town:
            var area = area
            if let entry { area.startPoint = entry }
            source = try TownWander(area: area, settings: settings, seed: seed, start: start, signal: signal,
                                    preservingStart: entry != nil)
        case let .park(paths):
            source = try ParkWander(area: area, paths: paths, settings: settings, seed: seed, start: start, signal: signal, startingAt: entry)
        }
    }

    var request: StreetRequest? { town?.request }
    var activity: AmbientActivity? { source.activity }
    var isAwaitingStreets: Bool { town?.isAwaitingStreets ?? false }
    var hasAdoptedStreets: Bool { town?.hasAdoptedStreets ?? false }
    var walkingDirectionsExhausted: Bool { town?.walkingDirectionsExhausted ?? false }

    func useApplePlaces(_ places: [TownPlace]) { town?.useApplePlaces(places) }
    func useWalkingDirections(osm: [TownPlace]) { town?.useWalkingDirections(osm: osm) }
    func requestWalkingLeg() -> TownDirections.Leg? { town?.requestWalkingLeg() }
    func useWalkingPath(_ points: [Coordinate]?, for leg: TownDirections.Leg) { town?.useWalkingPath(points, for: leg) }

    func holdForStreets() { town?.holdForStreets() }
    func update(settings: MovementSettings) { source.update(settings: settings) }
    func advance(by dt: TimeInterval) -> MovementSample { source.advance(by: dt) }

    @discardableResult
    func useStreets(_ graph: StreetGraph) -> Bool { town?.useStreets(graph) ?? false }
}

private final class ParkWander: AmbientSource {
    private struct Stop {
        let favoriteIndex: Int
        let until: Double
    }

    private let area: WanderArea
    private let start: Date
    private let graph: StreetGraph
    private var node: Int
    private let favoriteNodes: [Int?]
    private var random: SplitMix64
    private var motion: AmbientMotion
    private let componentEdgeCount: Int
    private var clock = 0.0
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

    init(area: WanderArea, paths: [[Coordinate]], settings: MovementSettings, seed: UInt64, start: Date,
         signal: SignalLevel?, startingAt entry: Coordinate?) throws(ParrotError) {
        var area = area
        area.favorites = area.favorites.filter { $0.coordinate.isValid }
        self.area = area
        self.start = start
        var pace = SplitMix64(state: seed ^ 0x5354_524F_4C4C_0001)
        strollSpeed = area.mode == .bike ? pace.uniform(in: 3.5...5) : pace.uniform(in: 0.9...1.2)
        // Use the drawing's metre frame so a saved endpoint snap stays on its segment.
        guard let origin = ParkStreetGraph.startPoint(in: paths) else {
            throw ParrotLog.recorded(.wander, code: "wander_no_park_paths", message: "Draw at least one path for Park mode.")
        }
        let drawn = try ParkStreetGraph.build(paths: paths, near: origin)
        guard !drawn.edges.isEmpty else {
            throw ParrotLog.recorded(.wander, code: "wander_no_park_paths", message: "Draw at least one path for Park mode.")
        }
        let snapped = ParkStreetGraph.snapping([entry ?? origin] + area.favorites.map(\.coordinate), onto: drawn)
        graph = snapped.graph
        node = snapped.nodes[0]
        let reachable = graph.reachableNodes(from: node)
        componentEdgeCount = graph.edges.filter { reachable.contains($0.a) }.count
        favoriteNodes = snapped.nodes.dropFirst().map { reachable.contains($0) ? $0 : nil }
        var rng = SplitMix64(state: seed ^ 0x57414E4445520001)
        checkFavoritesAt = rng.uniform(in: 45...90)
        random = rng
        let startNode = graph.nodes[node]
        motion = AmbientMotion(mode: area.mode, at: entry ?? startNode, settings: settings,
                               seed: seed ^ 0x1234_5678, signal: signal)
        motion.useCalmRefixes()
        if let entry, entry != startNode {
            let approach = AmbientRoutes.straight(mode: area.mode, from: entry, to: startNode)
            motion.move(route: approach, speedFactor: 1, seed: random.nextSeed())
            moving = true
        }
    }

    var activity: AmbientActivity? {
        if let resting {
            return AmbientActivity(kind: .lingering, description: "Hanging out at \(favoriteName(resting.favoriteIndex))",
                                   until: start.addingTimeInterval(resting.until))
        }
        if let headingTo {
            return AmbientActivity(kind: .moving, description: "Heading to \(favoriteName(headingTo))")
        }
        return AmbientActivity(kind: .moving, description: "Walking the path")
    }

    func update(settings: MovementSettings) { motion.update(settings: settings) }

    func advance(by dt: TimeInterval) -> MovementSample {
        var remaining = dt.isFinite ? max(0, dt) : 0
        var sample: MovementSample
        repeat {
            let step = min(1, remaining)
            if resting == nil && !moving { startStretch() }
            clock += step
            remaining -= step
            sample = motion.advance(by: step, clock: clock)
            if let resting {
                if clock >= resting.until { self.resting = nil }
            } else if sample.finished && moving {
                moving = false
                if let headingTo, detourPath.isEmpty { arrive(at: headingTo) }
            }
        } while remaining > 1e-9
        sample.finished = false
        sample.progress = 0
        return sample
    }

    private func startStretch() {
        if headingTo == nil { considerFavorite() }
        if let headingTo, detourPath.isEmpty {
            arrive(at: headingTo)
            return
        }

        var points = [motion.position]
        var segments: [RouteSegment] = []
        var length = 0.0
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
            let point = graph.nodes[node]
            length += MovementGeodesy.distance(from: points[points.count - 1], to: point)
            segments.append(RouteSegment(startIndex: points.count - 1, endIndex: points.count,
                                         typicalSpeedMps: nil, roadKind: edge.kind))
            points.append(point)
            visited.insert(id)
            if visited.count >= componentEdgeCount {
                visited.removeAll(keepingCapacity: true)
                coveragePath = []
            }
            previousEdge = id
            if points.count >= 129 { break }
        }

        let route = PlannedRoute(mode: area.mode, waypoints: [points[0], points[points.count - 1]],
                                 path: points, segments: segments, distanceMeters: length,
                                 expectedDuration: length / strollSpeed, source: .straightLine)
        let pace = strollSpeed * random.uniform(in: 0.93...1.05)
        motion.move(route: route, speedFactor: pace / (area.mode.defaultSpeedMps * 1.09), seed: random.nextSeed())
        moving = true
    }

    private func explorationEdge() -> Int {
        let options = graph.adjacent[node]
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
}
