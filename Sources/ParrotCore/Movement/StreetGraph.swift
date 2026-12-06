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

        func other(than node: Int) -> Int { node == a ? b : a }
    }

    let nodes: [Coordinate]
    let edges: [Edge]
    let adjacent: [[Int]]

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
                              drawn: Bool = true) {
            guard a != b else { return }
            let length = MovementGeodesy.distance(from: nodes[a], to: nodes[b])
            guard length >= minimumEdgeLength, pairs.insert([min(a, b), max(a, b)]).inserted else { return }
            edges.append(Edge(a: a, b: b, name: name, kind: kind, length: length, drawn: drawn))
        }

        func build() -> StreetGraph { StreetGraph(nodes: nodes, edges: edges) }
    }

    private init(nodes: [Coordinate], edges: [Edge]) {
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
        return StreetGraph(nodes: nodes, edges: edges.enumerated().compactMap { best.contains($0.offset) ? $0.element : nil })
    }

    /// Hop distance finds the nearest unexplored street through streets already covered.
    func pathToUnvisited(from start: Int, visited: Set<Int>, previous: Int?) -> [Int] {
        var parent = [start: -1]
        var queue = [start]
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            if let edge = adjacent[node].first(where: { !visited.contains($0) }) {
                return path(to: node, from: start, parent: parent) + [edge]
            }
            // Queue the reverse direction last when equally short approaches are available.
            let options = node == start
                ? adjacent[node].filter { $0 != previous } + adjacent[node].filter { $0 == previous }
                : adjacent[node]
            for id in options {
                let next = edges[id].other(than: node)
                guard parent[next] == nil else { continue }
                parent[next] = id
                queue.append(next)
            }
        }
        return []
    }

    func shortestPath(from start: Int, to destination: Int) -> [Int]? {
        var parent: [Int: Int] = [:]
        var distance = [start: 0.0]
        var queue = DistanceQueue()
        queue.push((node: start, distance: 0))
        while let entry = queue.pop() {
            if entry.node == destination { return path(to: destination, from: start, parent: parent) }
            guard entry.distance == distance[entry.node] else { continue }
            for id in adjacent[entry.node] {
                let edge = edges[id]
                let next = edge.other(than: entry.node)
                let candidate = entry.distance + edge.length
                guard candidate < distance[next, default: .infinity] else { continue }
                distance[next] = candidate
                parent[next] = id
                queue.push((node: next, distance: candidate))
            }
        }
        return nil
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

    func contains(_ coordinate: Coordinate) -> Bool {
        coordinate.isValid && MovementGeodesy.distance(from: center, to: coordinate) <= radius
    }
}
