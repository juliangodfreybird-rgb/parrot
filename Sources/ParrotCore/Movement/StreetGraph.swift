import Foundation

/// Edges join consecutive points of a street or drawn path. Shared nodes are junctions.
struct StreetGraph: Sendable {
    struct Edge: Sendable {
        let a: Int
        let b: Int
        let name: String?
        let kind: RoadKind
        let length: Double
        let drawn: Bool
        let walkingCost: Double
        let busyRoad: Bool
        let parkTrail: Bool

        func other(than node: Int) -> Int { node == a ? b : a }
    }

    let nodes: [Coordinate]
    let edges: [Edge]
    let adjacent: [[Int]]
    let places: [TownPlace]
    let buildings: [TownBuilding]

    struct Builder {
        var nodes: [Coordinate] = []
        var minimumEdgeLength = 0.05
        private var edges: [Edge] = []
        private var pairs: Set<[Int]> = []

        mutating func node(_ coordinate: Coordinate) -> Int {
            nodes.append(coordinate)
            return nodes.count - 1
        }

        mutating func connect(_ a: Int, _ b: Int, name: String? = nil, kind: RoadKind = .footpath,
                              drawn: Bool = true, walkingCost: Double = 1, busyRoad: Bool = false,
                              parkTrail: Bool = false) {
            guard a != b else { return }
            let length = MovementGeodesy.distance(from: nodes[a], to: nodes[b])
            guard length >= minimumEdgeLength, pairs.insert([min(a, b), max(a, b)]).inserted else { return }
            edges.append(Edge(a: a, b: b, name: name, kind: kind, length: length, drawn: drawn,
                              walkingCost: walkingCost, busyRoad: busyRoad, parkTrail: parkTrail))
        }

        func build(places: [TownPlace] = [], buildings: [TownBuilding] = []) -> StreetGraph {
            StreetGraph(nodes: nodes, edges: edges, places: places, buildings: buildings)
        }
    }

    private init(nodes: [Coordinate], edges: [Edge], places: [TownPlace], buildings: [TownBuilding]) {
        self.places = places
        self.buildings = buildings
        self.nodes = nodes
        self.edges = edges
        var adjacent = Array(repeating: [Int](), count: nodes.count)
        for (id, edge) in edges.enumerated() {
            adjacent[edge.a].append(id)
            adjacent[edge.b].append(id)
        }
        self.adjacent = adjacent
    }

    func nearestNode(to coordinate: Coordinate) -> Int? {
        var best: Int?
        var distance = Double.infinity
        for node in nodes.indices where !adjacent[node].isEmpty {
            let candidate = MovementGeodesy.distance(from: coordinate, to: nodes[node])
            if candidate < distance {
                best = node
                distance = candidate
            }
        }
        return best
    }

    /// A walk can only cover one road component without leaving the network.
    func largestComponent(near center: Coordinate) -> StreetGraph {
        var seen = Set<Int>()
        var best = Set<Int>()
        var bestDistance = Double.infinity
        for node in nodes.indices where !adjacent[node].isEmpty && !seen.contains(node) {
            var queue = [node]
            var component = Set<Int>()
            var nearest = Double.infinity
            seen.insert(node)
            var head = 0
            while head < queue.count {
                let current = queue[head]
                head += 1
                nearest = min(nearest, MovementGeodesy.distance(from: center, to: nodes[current]))
                for id in adjacent[current] {
                    component.insert(id)
                    let other = edges[id].other(than: current)
                    if seen.insert(other).inserted { queue.append(other) }
                }
            }
            if component.count > best.count || (component.count == best.count && nearest < bestDistance) {
                best = component
                bestDistance = nearest
            }
        }
        return StreetGraph(nodes: nodes, edges: edges.enumerated().compactMap { best.contains($0.offset) ? $0.element : nil }, places: places, buildings: buildings)
    }

    /// Shortest walk (both directions, U-turns allowed) to the nearest node touching an
    /// unvisited edge, followed by that edge. Empty when nothing is left in this component.
    func pathToUnvisited(from start: Int, visited: Set<Int>, previous: Int?) -> [Int] {
        var parent: [Int: Int] = [:]
        var distance = [start: 0.0]
        var queue = DistanceQueue()
        queue.push((node: start, distance: 0))
        while let entry = queue.pop() {
            guard entry.distance == distance[entry.node] else { continue }
            if let edge = adjacent[entry.node].first(where: { !visited.contains($0) }) {
                return path(to: entry.node, from: start, parent: parent) + [edge]
            }
            for id in adjacent[entry.node] {
                let next = edges[id].other(than: entry.node)
                let candidate = entry.distance + edges[id].length
                guard candidate < distance[next, default: .infinity] else { continue }
                distance[next] = candidate
                parent[next] = id
                queue.push((node: next, distance: candidate))
            }
        }
        return []
    }

    /// Every node reachable from `start` along edges.
    func reachableNodes(from start: Int) -> Set<Int> {
        var seen = Set([start])
        var pending = [start]
        while let current = pending.popLast() {
            for id in adjacent[current] {
                let next = edges[id].other(than: current)
                if seen.insert(next).inserted { pending.append(next) }
            }
        }
        return seen
    }

    struct Snap {
        let point: Coordinate
        let edge: Int
        let distance: Double
        /// The edge end closest to `point`.
        let node: Int
    }

    /// Nearest point on any edge (optionally only edges from the given component).
    func snap(_ coordinate: Coordinate, within nodes: Set<Int>? = nil) -> Snap? {
        snaps(near: coordinate, touching: nodes).min { $0.distance < $1.distance }
    }

    func snaps(near coordinate: Coordinate, touching nodes: Set<Int>? = nil,
               within radius: Double = .infinity) -> [Snap] {
        let frame = WanderPlane(origin: coordinate)
        let projected = self.nodes.map(frame.point)
        return edges.indices.compactMap { id in
            let edge = edges[id]
            if let nodes, !nodes.contains(edge.a) { return nil }
            let a = projected[edge.a], delta = projected[edge.b] - a
            let squaredLength = delta.x * delta.x + delta.y * delta.y
            let t = squaredLength > 0 ? min(1, max(0, -(a.x * delta.x + a.y * delta.y) / squaredLength)) : 0
            let offset = a + t * delta
            let distance = hypot(offset.x, offset.y)
            guard distance <= radius else { return nil }
            let point = if t == 0 { self.nodes[edge.a] } else if t == 1 { self.nodes[edge.b] }
                        else { frame.coordinate(offset) }
            return Snap(point: point, edge: id, distance: distance, node: t < 0.5 ? edge.a : edge.b)
        }
    }

    /// Give a street that crosses the circle an interior junction even when
    /// its original OSM nodes lie outside on both sides.
    func addingInteriorJunctions(in area: StreetRequest) -> StreetGraph {
        let interior = Set(nodes.indices.filter { area.contains(nodes[$0]) })
        let cuts = snaps(near: area.center, within: area.radius).filter {
            !interior.contains(edges[$0.edge].a) && !interior.contains(edges[$0.edge].b) && area.contains($0.point)
        }
        guard !cuts.isEmpty else { return self }
        let points = Dictionary(uniqueKeysWithValues: cuts.map { ($0.edge, $0.point) })
        var builder = Builder()
        builder.nodes = nodes
        builder.minimumEdgeLength = 0.000_001
        for (id, edge) in edges.enumerated() {
            let chain = points[id].map { [edge.a, builder.node($0), edge.b] } ?? [edge.a, edge.b]
            for (a, b) in zip(chain, chain.dropFirst()) {
                builder.connect(a, b, name: edge.name, kind: edge.kind, drawn: edge.drawn,
                                walkingCost: edge.walkingCost, busyRoad: edge.busyRoad, parkTrail: edge.parkTrail)
            }
        }
        return builder.build(places: places, buildings: buildings)
    }

    func shortestPath(from start: Int, to destination: Int, avoiding excludedEdge: Int? = nil,
                      maximumCost: Double = .infinity) -> [Int]? {
        paths(from: start, stoppingAt: destination, avoiding: excludedEdge, maximumCost: maximumCost)
            .route(to: destination, in: self)
    }

    struct Paths {
        let start: Int
        let parent: [Int: Int]
        let costs: [Int: Double]
        let lengths: [Int: Double]

        func route(to destination: Int, in graph: StreetGraph) -> [Int]? {
            guard costs[destination] != nil else { return nil }
            return graph.path(to: destination, from: start, parent: parent)
        }
    }

    func paths(from start: Int, stoppingAt destination: Int? = nil, avoiding excludedEdge: Int? = nil,
               maximumCost: Double = .infinity, within nodes: Set<Int>? = nil) -> Paths {
        var parent: [Int: Int] = [:]
        var costs = [start: 0.0]
        var lengths = [start: 0.0]
        var queue = DistanceQueue()
        queue.push((node: start, distance: 0))
        while let entry = queue.pop() {
            guard entry.distance == costs[entry.node] else { continue }
            if entry.node == destination { break }
            for id in adjacent[entry.node] where id != excludedEdge {
                let edge = edges[id]
                let next = edge.other(than: entry.node)
                guard nodes?.contains(next) != false else { continue }
                let candidate = entry.distance + edge.length * edge.walkingCost
                guard candidate <= maximumCost, candidate < costs[next, default: .infinity] else { continue }
                costs[next] = candidate
                lengths[next] = lengths[entry.node, default: 0] + edge.length
                parent[next] = id
                queue.push((node: next, distance: candidate))
            }
        }
        return Paths(start: start, parent: parent, costs: costs, lengths: lengths)
    }

    private func path(to end: Int, from start: Int, parent: [Int: Int]) -> [Int] {
        var result: [Int] = []
        var node = end
        while node != start, let id = parent[node] {
            result.append(id)
            node = edges[id].other(than: node)
        }
        return result.reversed()
    }

    /// Parallel passes linked at alternating ends, kept clear of the circle boundary.
    static func synthetic(center: Coordinate, radius: Double, mode: TravelMode) -> StreetGraph {
        let rows = min(81, max(5, Int(radius / 45) | 1))
        let envelope = radius * 0.92
        let spacing = max(15, radius / 50)
        var builder = Builder()
        var previous: Int?
        for row in 0..<rows {
            let north = envelope * 0.94 * (2 * Double(row) / Double(rows - 1) - 1)
            let halfWidth = sqrt(envelope * envelope - north * north)
            let columns = max(2, Int(ceil(2 * halfWidth / spacing)))
            let direction = row.isMultiple(of: 2) ? 1.0 : -1.0
            for column in 0...columns {
                let east = direction * halfWidth * (2 * Double(column) / Double(columns) - 1)
                let node = builder.node(MovementGeodesy.offset(from: center, east: east, north: north))
                if let previous { builder.connect(previous, node, kind: mode == .walk ? .footpath : .urbanStreet) }
                previous = node
            }
        }
        return builder.build()
    }

    static func fromRoute(_ route: PlannedRoute, inside request: StreetRequest) -> StreetGraph {
        var builder = Builder()
        var previous: Int?
        for point in route.path {
            guard request.contains(point) else { previous = nil; continue }
            let node = builder.node(point)
            if let previous { builder.connect(previous, node, kind: route.mode == .walk ? .footpath : .urbanStreet) }
            previous = node
        }
        return builder.build().largestComponent(near: request.center)
    }
}

private struct DistanceQueue {
    typealias Entry = (node: Int, distance: Double)
    private var heap: [Entry] = []

    mutating func push(_ entry: Entry) {
        heap.append(entry)
        var index = heap.count - 1
        while index > 0 {
            let parent = (index - 1) / 2
            guard earlier(heap[index], heap[parent]) else { break }
            heap.swapAt(index, parent)
            index = parent
        }
    }

    mutating func pop() -> Entry? {
        guard let first = heap.first else { return nil }
        let last = heap.removeLast()
        guard !heap.isEmpty else { return first }
        heap[0] = last
        var index = 0
        while 2 * index + 1 < heap.count {
            var next = 2 * index + 1
            if next + 1 < heap.count && earlier(heap[next + 1], heap[next]) { next += 1 }
            guard earlier(heap[next], heap[index]) else { break }
            heap.swapAt(index, next)
            index = next
        }
        return first
    }

    private func earlier(_ a: Entry, _ b: Entry) -> Bool {
        a.distance == b.distance ? a.node < b.node : a.distance < b.distance
    }
}

struct StreetRequest: Sendable {
    let center: Coordinate
    let radius: Double
    let mode: TravelMode
    var startPoint: Coordinate? = nil

    var streetRadius: Double { radius + min(150, max(35, radius * 0.15)) }

    var downloadStreetRadius: Double { radius + 150 }

    var fetchRadius: Double {
        guard let startPoint, startPoint.isValid else { return streetRadius }
        let distance = MovementGeodesy.distance(from: center, to: startPoint)
        return max(streetRadius, min(radius + 805, distance) + 150)
    }

    func containsStreet(_ coordinate: Coordinate) -> Bool {
        coordinate.isValid && MovementGeodesy.distance(from: center, to: coordinate) <= fetchRadius
    }

    func contains(_ coordinate: Coordinate) -> Bool {
        coordinate.isValid && MovementGeodesy.distance(from: center, to: coordinate) <= radius
    }
}
