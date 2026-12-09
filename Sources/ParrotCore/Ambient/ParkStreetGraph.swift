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
    private static let minimumDrawnSegment = 0.05

    static func startPoint(in paths: [[Coordinate]]) -> Coordinate? {
        for path in paths {
            var previous: Coordinate?
            for point in path {
                guard point.isValid else {
                    previous = nil
                    continue
                }
                if let previous {
                    if MovementGeodesy.distance(from: previous, to: point) >= minimumDrawnSegment {
                        return previous
                    }
                } else {
                    previous = point
                }
            }
        }
        return nil
    }
    private static let intersectionTolerance = 1e-5
    private static let maxSegments = 20_000
    private static let maxCandidatePairs = 250_000
    private static let maxIntersectionCuts = 50_000
    private static let tooComplex = ParrotError(code: "wander_park_paths_too_complex",
        message: "These paths are too complex — simplify the drawing.")

    private struct Span: Hashable {
        let a: Point
        let b: Point

        init(_ from: Point, _ to: Point) {
            let forward = from.x == to.x ? from.y < to.y : from.x < to.x
            a = forward ? from : to
            b = forward ? to : from
        }

        var direction: Point { b - a }
        var length: Double { ParkStreetGraph.length(direction) }
        var lower: Point { SIMD2(a.x, min(a.y, b.y)) }
        var upper: Point { SIMD2(b.x, max(a.y, b.y)) }

        func point(at fraction: Double) -> Point {
            if fraction == 0 { return a }
            if fraction == 1 { return b }
            return a + fraction * direction
        }

        func cut(_ fraction: Double) -> Double {
            let tolerance = ParkStreetGraph.intersectionTolerance / length
            if fraction < tolerance { return 0 }
            if fraction > 1 - tolerance { return 1 }
            return fraction
        }
    }

    private struct Segment {
        let span: Span
        let path: Int
        var shared = false
    }

    private struct Snap {
        let segment: Int
        let fraction: Double
        let distance: Double
    }

    private struct Cell: Hashable {
        let x: Int
        let y: Int

        init(_ point: Point) {
            x = Int(floor(point.x / ParkStreetGraph.intersectionTolerance))
            y = Int(floor(point.y / ParkStreetGraph.intersectionTolerance))
        }

        private init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }

        var neighbors: [Cell] {
            (-1...1).flatMap { dx in (-1...1).map { dy in Cell(x: x + dx, y: y + dy) } }
        }
    }

    static func build(paths: [[Coordinate]], near center: Coordinate) throws(ParrotError) -> StreetGraph {
        let plane = WanderPlane(origin: center)
        var segments: [Segment] = []
        var segmentIndices: [Span: Int] = [:]
        var endpoints: Set<Point> = []
        var degree: [Point: Int] = [:]
        for (pathID, path) in paths.enumerated() {
            var start: Point?
            var previous: Point?
            for coordinate in path {
                guard coordinate.isValid else {
                    if let start, let previous, start != previous { endpoints.formUnion([start, previous]) }
                    start = nil
                    previous = nil
                    continue
                }
                let point = plane.point(coordinate)
                guard let from = previous else {
                    start = point
                    previous = point
                    continue
                }
                guard length(point - from) >= minimumDrawnSegment else { continue }
                previous = point
                let span = Span(from, point)
                if let id = segmentIndices[span] {
                    if segments[id].path != pathID { segments[id].shared = true }
                    continue
                }
                guard segments.count < maxSegments else { throw tooComplex }
                degree[span.a, default: 0] += 1
                degree[span.b, default: 0] += 1
                segmentIndices[span] = segments.count
                segments.append(Segment(span: span, path: pathID))
            }
            if let start, let previous, start != previous { endpoints.formUnion([start, previous]) }
        }
        guard !segments.isEmpty else { return StreetGraph.Builder().build() }
        endpoints = endpoints.filter { degree[$0] == 1 }

        var cuts = Array(repeating: [Int: Double](), count: segments.count)
        var junctions: Set<Point> = []
        var snaps: [Point: Snap] = [:]
        var candidatePairs = 0
        var intersectionCuts = 0

        func addCut(_ fraction: Double, to id: Int) {
            let span = segments[id].span
            let fraction = span.cut(fraction)
            if fraction == 0 || fraction == 1 {
                junctions.insert(span.point(at: fraction))
            } else {
                let bin = Int((fraction * span.length / intersectionTolerance).rounded())
                if cuts[id][bin] == nil { cuts[id][bin] = fraction }
            }
        }

        func considerSnap(from point: Point, outward: Point, onto target: Int) {
            guard endpoints.contains(point) else { return }
            let span = segments[target].span
            let delta = span.direction
            let projection = dot(point - span.a, delta) / dot(delta, delta)
            let fraction = span.cut(min(1, max(0, projection)))
            let gap = span.point(at: fraction) - point
            let distance = length(gap)
            guard distance <= joinDistance, distance < (snaps[point]?.distance ?? .infinity) else { return }
            // Parallel trails alongside each other do not form junctions. Facing ends
            // of an interrupted trail can still meet across a short gap.
            let parallel = abs(cross(outward, span.direction)) < 0.1 * length(outward) * span.length
            if parallel && abs(cross(outward, gap)) > abs(dot(outward, gap)) { return }
            snaps[point] = Snap(segment: target, fraction: fraction, distance: distance)
        }

        // Sweep on the axis with sparser projected spans. Count even pairs
        // whose bounds on the other axis rule out an intersection or join.
        var lower = Point(repeating: .infinity)
        var upper = Point(repeating: -.infinity)
        var widths = Point.zero
        for segment in segments {
            let span = segment.span
            lower = SIMD2(min(lower.x, span.lower.x), min(lower.y, span.lower.y))
            upper = SIMD2(max(upper.x, span.upper.x), max(upper.y, span.upper.y))
            widths += span.upper - span.lower + Point(repeating: joinDistance)
        }
        let extent = upper - lower + Point(repeating: joinDistance)
        let axis = widths.x / extent.x <= widths.y / extent.y ? 0 : 1
        let other = 1 - axis
        let sorted = segments.indices.sorted {
            let a = segments[$0].span.lower[axis], b = segments[$1].span.lower[axis]
            return a == b ? $0 < $1 : a < b
        }
        for (offset, first) in sorted.enumerated() {
            let a = segments[first]
            let minA = a.span.lower, maxA = a.span.upper
            for second in sorted.dropFirst(offset + 1) {
                let b = segments[second]
                let minB = b.span.lower, maxB = b.span.upper
                if minB[axis] > maxA[axis] + joinDistance { break }
                candidatePairs += 1
                guard candidatePairs <= maxCandidatePairs else { throw tooComplex }

                if minB[axis] <= maxA[axis] + intersectionTolerance,
                   minB[other] <= maxA[other] + intersectionTolerance,
                   maxB[other] >= minA[other] - intersectionTolerance {
                    let (onA, onB) = intersections(a.span, b.span)
                    intersectionCuts += onA.count + onB.count
                    guard intersectionCuts <= maxIntersectionCuts else { throw tooComplex }
                    for cut in onA { addCut(cut, to: first) }
                    for cut in onB { addCut(cut, to: second) }
                }

                guard a.path != b.path || a.shared || b.shared,
                      minB[other] <= maxA[other] + joinDistance,
                      maxB[other] >= minA[other] - joinDistance else { continue }
                considerSnap(from: a.span.a, outward: -a.span.direction, onto: second)
                considerSnap(from: a.span.b, outward: a.span.direction, onto: second)
                considerSnap(from: b.span.a, outward: -b.span.direction, onto: first)
                considerSnap(from: b.span.b, outward: b.span.direction, onto: first)
            }
        }

        var snappedPoints: [Point: Point] = [:]
        // Resolve the closest joins first. Once an endpoint receives a join it
        // stays in place, so mutual snaps cannot swap the two endpoints.
        for (point, snap) in snaps.sorted(by: {
            if $0.value.distance != $1.value.distance { return $0.value.distance < $1.value.distance }
            return $0.key.x == $1.key.x ? $0.key.y < $1.key.y : $0.key.x < $1.key.x
        }) where !junctions.contains(point) {
            let target = segments[snap.segment].span.point(at: snap.fraction)
            guard snappedPoints[target] == nil else { continue }
            snappedPoints[point] = target
            addCut(snap.fraction, to: snap.segment)
        }

        var builder = StreetGraph.Builder()
        builder.minimumEdgeLength = intersectionTolerance
        var points: [Point] = []
        var exact: [Cell: [Int]] = [:]
        for (index, segment) in segments.enumerated() {
            var previous: Int?
            for cut in [0.0] + cuts[index].values.sorted() + [1.0] {
                let original = segment.span.point(at: cut)
                let point = cut == 0 || cut == 1 ? snappedPoints[original] ?? original : original
                let cell = Cell(point)
                let matches = cell.neighbors.lazy.flatMap { exact[$0] ?? [] }
                let node: Int
                if let match = matches.first(where: { length(points[$0] - point) < intersectionTolerance }) {
                    node = match
                } else {
                    node = builder.node(plane.coordinate(point))
                    points.append(point)
                    exact[cell, default: []].append(node)
                }
                if let previous { builder.connect(previous, node) }
                previous = node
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
        builder.minimumEdgeLength = intersectionTolerance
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

    private static func intersections(_ a: Span, _ b: Span) -> ([Double], [Double]) {
        let u = a.b - a.a, v = b.b - b.a
        let delta = b.a - a.a
        let denominator = cross(u, v)
        if abs(denominator) > 1e-9 * length(u) * length(v) {
            let t = cross(delta, v) / denominator
            let s = cross(delta, u) / denominator
            let toleranceA = intersectionTolerance / a.length
            let toleranceB = intersectionTolerance / b.length
            if (-toleranceA...1 + toleranceA).contains(t), (-toleranceB...1 + toleranceB).contains(s) {
                return ([min(1, max(0, t))], [min(1, max(0, s))])
            }
            return ([], [])
        }
        // Overlapping straight paths share every endpoint that falls on the other segment.
        func cuts(_ points: [Point], on segment: Span) -> [Double] {
            let direction = segment.b - segment.a
            return points.compactMap {
                let offset = $0 - segment.a
                let fraction = dot(offset, direction) / dot(direction, direction)
                return (0...1).contains(fraction) && abs(cross(offset, direction)) / segment.length < intersectionTolerance
                    ? fraction : nil
            }
        }
        return (cuts([b.a, b.b], on: a), cuts([a.a, a.b], on: b))
    }

    private static func dot(_ a: Point, _ b: Point) -> Double { a.x * b.x + a.y * b.y }
    private static func cross(_ a: Point, _ b: Point) -> Double { a.x * b.y - a.y * b.x }
    private static func length(_ a: Point) -> Double { hypot(a.x, a.y) }
}
