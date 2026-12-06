import Foundation

/// A local metre frame also works for paths around the antimeridian.
struct WanderPlane {
    let origin: Coordinate

    func point(_ coordinate: Coordinate) -> SIMD2<Double> {
        let distance = MovementGeodesy.distance(from: origin, to: coordinate)
        let bearing = MovementGeodesy.bearing(from: origin, to: coordinate) * .pi / 180
        return SIMD2(distance * sin(bearing), distance * cos(bearing))
    }

    func coordinate(_ point: SIMD2<Double>) -> Coordinate {
        MovementGeodesy.offset(from: origin, east: point.x, north: point.y)
    }
}

enum ParkStreetGraph {
    private typealias Point = SIMD2<Double>
    private static let joinDistance = 10.0

    private struct Segment {
        let a: Point
        let b: Point
        let path: Int
        let startsPath: Bool
        let endsPath: Bool
        var minX: Double { min(a.x, b.x) }
        var maxX: Double { max(a.x, b.x) }
        var minY: Double { min(a.y, b.y) }
        var maxY: Double { max(a.y, b.y) }
    }

    private struct Cell: Hashable {
        let x: Int
        let y: Int

        init(_ point: Point, size: Double) {
            x = Int(floor(point.x / size))
            y = Int(floor(point.y / size))
        }

        private init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }

        var neighbors: [Cell] {
            (-1...1).flatMap { dx in (-1...1).map { dy in Cell(x: x + dx, y: y + dy) } }
        }
    }

    private struct Vertex {
        let node: Int
        let path: Int
        let endpoint: Bool
    }

    static func build(paths: [[Coordinate]], near center: Coordinate) -> StreetGraph {
        let plane = WanderPlane(origin: center)
        var segments: [Segment] = []
        for (pathID, path) in paths.enumerated() {
            for index in path.indices.dropLast() {
                guard path[index].isValid, path[index + 1].isValid else { continue }
                let a = plane.point(path[index]), b = plane.point(path[index + 1])
                guard length(b - a) >= 0.05 else { continue }
                segments.append(Segment(a: a, b: b, path: pathID,
                                        startsPath: index == 0 || !path[index - 1].isValid,
                                        endsPath: index + 2 == path.count || !path[index + 2].isValid))
            }
        }

        // Sweep west to east and only compare segments with overlapping bounds.
        var cuts = Array(repeating: [0.0, 1.0], count: segments.count)
        let sorted = segments.indices.sorted {
            let a = segments[$0].minX, b = segments[$1].minX
            return a == b ? $0 < $1 : a < b
        }
        for (offset, first) in sorted.enumerated() {
            let a = segments[first]
            for second in sorted.dropFirst(offset + 1) {
                let b = segments[second]
                if b.minX > a.maxX + 0.03 { break }
                guard b.minY <= a.maxY + 0.03, b.maxY >= a.minY - 0.03 else { continue }
                let (onA, onB) = intersections(a, b)
                cuts[first].append(contentsOf: onA)
                cuts[second].append(contentsOf: onB)
            }
        }

        var builder = StreetGraph.Builder()
        var points: [Point] = []
        var exact: [Cell: [Int]] = [:]
        var near: [Cell: [Vertex]] = [:]
        var joined: Set<[Int]> = []
        for (index, segment) in segments.enumerated() {
            var previous: Int?
            for cut in cuts[index].sorted() {
                let point = segment.a + cut * (segment.b - segment.a)
                let cell = Cell(point, size: 0.05)
                let matches = cell.neighbors.flatMap { exact[$0] ?? [] }
                let node: Int
                if let match = matches.first(where: { length(points[$0] - point) < 0.035 }) {
                    node = match
                } else {
                    node = builder.node(plane.coordinate(point))
                    points.append(point)
                    exact[cell, default: []].append(node)
                }
                if let previous { builder.connect(previous, node) }
                previous = node
                guard cut == 0 || cut == 1, joined.insert([node, segment.path]).inserted else { continue }
                let endpoint = cut == 0 ? segment.startsPath : segment.endsPath
                let location = Cell(point, size: joinDistance)
                for neighbor in location.neighbors.flatMap({ near[$0] ?? [] }) {
                    guard segment.path != neighbor.path || (endpoint && neighbor.endpoint),
                          length(points[neighbor.node] - point) <= joinDistance else { continue }
                    // Keep both original vertices. A short join preserves the drawn geometry.
                    builder.connect(neighbor.node, node, drawn: false)
                }
                near[location, default: []].append(Vertex(node: node, path: segment.path, endpoint: endpoint))
            }
        }
        return builder.build()
    }

    /// Insert the snapped spots as vertices, so a visit can end partway along a path.
    static func snapping(_ coordinates: [Coordinate], onto graph: StreetGraph)
        -> (graph: StreetGraph, nodes: [Int]) {
        var nodes = Array(repeating: -1, count: coordinates.count)
        var cuts: [Int: [(favorite: Int, fraction: Double)]] = [:]
        for (index, coordinate) in coordinates.enumerated() {
            let plane = WanderPlane(origin: coordinate)
            var best = Double.infinity
            var match: (edge: Int, fraction: Double)?
            for (id, edge) in graph.edges.enumerated() where edge.drawn {
                let a = plane.point(graph.nodes[edge.a])
                let b = plane.point(graph.nodes[edge.b])
                let delta = b - a
                let fraction = min(1, max(0, -dot(a, delta) / dot(delta, delta)))
                let distance = length(a + fraction * delta)
                if distance < best {
                    best = distance
                    match = (id, fraction)
                }
            }
            if let match { cuts[match.edge, default: []].append((index, match.fraction)) }
        }

        var builder = StreetGraph.Builder()
        builder.nodes = graph.nodes
        for (id, edge) in graph.edges.enumerated() {
            let start = graph.nodes[edge.a], end = graph.nodes[edge.b]
            let bearing = MovementGeodesy.bearing(from: start, to: end)
            var previous = edge.a
            var previousDistance = 0.0
            for cut in (cuts[id] ?? []).sorted(by: { $0.fraction < $1.fraction }) {
                let distance = edge.length * cut.fraction
                if distance - previousDistance < 0.05 {
                    nodes[cut.favorite] = previous
                } else if edge.length - distance < 0.05 {
                    nodes[cut.favorite] = edge.b
                } else {
                    let node = builder.node(MovementGeodesy.destination(from: start, bearing: bearing, distance: distance))
                    builder.connect(previous, node)
                    previous = node
                    previousDistance = distance
                    nodes[cut.favorite] = node
                }
            }
            builder.connect(previous, edge.b, drawn: edge.drawn)
        }
        return (builder.build(), nodes)
    }

    private static func intersections(_ a: Segment, _ b: Segment) -> ([Double], [Double]) {
        let u = a.b - a.a, v = b.b - b.a
        let delta = b.a - a.a
        let denominator = cross(u, v)
        if abs(denominator) > 1e-9 * length(u) * length(v) {
            let t = cross(delta, v) / denominator
            let s = cross(delta, u) / denominator
            if (-1e-8...1 + 1e-8).contains(t), (-1e-8...1 + 1e-8).contains(s) {
                return ([min(1, max(0, t))], [min(1, max(0, s))])
            }
            return ([], [])
        }
        // Overlapping straight paths share every endpoint that falls on the other segment.
        func cuts(_ points: [Point], on segment: Segment) -> [Double] {
            let direction = segment.b - segment.a
            return points.compactMap {
                let offset = $0 - segment.a
                let fraction = dot(offset, direction) / dot(direction, direction)
                return (0...1).contains(fraction) && abs(cross(offset, direction)) / length(direction) < 0.03
                    ? fraction : nil
            }
        }
        return (cuts([b.a, b.b], on: a), cuts([a.a, a.b], on: b))
    }

    private static func dot(_ a: Point, _ b: Point) -> Double { a.x * b.x + a.y * b.y }
    private static func cross(_ a: Point, _ b: Point) -> Double { a.x * b.y - a.y * b.x }
    private static func length(_ a: Point) -> Double { hypot(a.x, a.y) }
}
