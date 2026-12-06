import Foundation

enum StopSignMatching {
    private static let tolerance = 2.5
    private static let controlSpacing = 15.0
    private static let wayTolerance = 3.0
    private static let minimumWayOverlap = 24.0
    private static let waySampleSpacing = 2.0

    private struct Match {
        let node: OverpassStopSigns.Node
        let position: Double
        let offset: Double
    }

    private struct Cell: Hashable {
        static let size = 25.0
        let x: Int
        let y: Int

        init(_ point: SIMD2<Double>) {
            x = Int(floor(point.x / Self.size))
            y = Int(floor(point.y / Self.size))
        }

        init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }

    static func insert(_ nodes: [OverpassStopSigns.Node], into route: PlannedRoute,
                       traceEdges: [ValhallaTraceAttributes.MatchedEdge], roadSpan: ClosedRange<Double>,
                       pointLimit: Int) -> PlannedRoute {
        guard !nodes.isEmpty, roadSpan.upperBound > roadSpan.lowerBound else { return route }
        let path = PathDistances(route.path)
        let matches = matches(of: nodes, on: path, roadSpan: roadSpan)
        guard !matches.isEmpty else { return route }

        let intersections = (traceEdges.flatMap { [$0.start, $0.end] } + corners(of: path))
            .filter { $0 > roadSpan.lowerBound + 1e-6 && $0 < roadSpan.upperBound - 1e-6 }
            .sorted()
        let nodeIndices = MovementTraffic.nodeIndices(in: route)
        let existing = route.trafficControls.enumerated().map { index, control in
            let offset = nodeIndices.contains(control.pathIndex) ? 0 : MovementTraffic.stopLineSetback
            return (position: path.values[control.pathIndex] + offset, index: index, kind: control.kind)
        }.sorted { $0.position < $1.position }

        var controls: [Double: StopSignRule] = [:]
        var replaced: Set<Int> = []
        var previousOutbound = -Double.infinity
        var previousReturn = -Double.infinity
        var firstExisting = 0
        for match in matches {
            guard !Task.isCancelled else { return route }
            let position = match.position
            while firstExisting < existing.count, existing[firstExisting].position < position - controlSpacing {
                firstExisting += 1
            }
            let nearby = existing[firstExisting...].prefix { $0.position <= position + controlSpacing }
            guard nearby.allSatisfy({ $0.kind == .stopSign }) else { continue }
            let wayDirections = matchingWayDirections(for: match, on: path, roadSpan: roadSpan, traceEdges: traceEdges)
            guard !wayDirections.isEmpty,
                  let rule = stopRule(for: match, wayDirections: wayDirections, intersections: intersections)
            else { continue }
            let lines = MovementTraffic.approachLines(at: position, isNode: true, rule: rule, pathLength: path.length)

            // Merge colocated OSM nodes while retaining separate signed approaches.
            let newOutbound = lines.outbound != nil && position - previousOutbound > tolerance
            let newReturn = lines.returning != nil && position - previousReturn > tolerance
            guard newOutbound || newReturn else { continue }
            if newOutbound != (lines.outbound != nil) || newReturn != (lines.returning != nil) { continue }
            if newOutbound { previousOutbound = position }
            if newReturn { previousReturn = position }
            if let previous = controls[position] {
                controls[position] = StopSignRule(outbound: previous.appliesOutbound || rule.appliesOutbound,
                    returning: previous.appliesOnReturn || rule.appliesOnReturn, allWay: previous.isAllWay || rule.isAllWay)
            } else {
                controls[position] = rule
            }
            if let traceStop = nearby.min(by: { abs($0.position - position) < abs($1.position - position) }) {
                replaced.insert(traceStop.index)
            }
        }
        guard !controls.isEmpty,
              let (cutPath, oldIndices, cutIndices) = path.inserting(controls.keys.sorted(), pointLimit: pointLimit)
        else { return route }

        var enriched = route
        enriched.path = cutPath
        enriched.trafficControls = route.trafficControls.enumerated().compactMap { index, control in
            guard !replaced.contains(index) else { return nil }
            return TrafficControl(pathIndex: oldIndices[control.pathIndex], kind: control.kind)
        }
        var markers: [RouteSegment] = []
        for (distance, rule) in controls {
            guard let index = cutIndices[distance] else { continue }
            enriched.trafficControls.append(TrafficControl(pathIndex: index, kind: .stopSign))
            markers.append(MovementTraffic.marker(at: index))
            if rule != .both { markers.append(rule.marker(at: index)) }
        }
        enriched.trafficControls.sort { $0.pathIndex < $1.pathIndex }
        let replacedIndices = Set(replaced.map { route.trafficControls[$0].pathIndex })
        let segments = route.segments.filter {
            $0.startIndex != $0.endIndex || !replacedIndices.contains($0.startIndex)
        }
        enriched.segments = remap(segments, using: oldIndices, inserting: markers)
        return enriched
    }

    private static func stopRule(for match: Match, wayDirections: Set<Bool>, intersections: [Double]) -> StopSignRule? {
        let node = match.node
        let direction: Bool?
        if let wayForward = node.wayForward {
            guard wayDirections.count == 1, let routeForward = wayDirections.first else { return nil }
            direction = wayForward == routeForward
        } else if node.isAllWay || node.tags["direction"] == "both" {
            direction = nil
        } else {
            guard node.tags["direction"] == nil else { return nil }
            let position = match.position
            let index = firstIndex(in: intersections) { $0 >= position }
            let before = index > 0 ? intersections[index - 1] : -.infinity
            let after = index < intersections.count ? intersections[index] : .infinity
            let nearest = position - before < after - position ? before : after
            let separation = nearest - position
            direction = abs(separation) > 0.5 && abs(separation) <= 45 ? separation > 0 : nil
        }
        return StopSignRule(outbound: direction != false, returning: direction != true, allWay: node.isAllWay)
    }

    private static func matchingWayDirections(for match: Match, on path: PathDistances,
                                              roadSpan: ClosedRange<Double>,
                                              traceEdges: [ValhallaTraceAttributes.MatchedEdge]) -> Set<Bool> {
        // Only a shared endpoint (within rounding error) can belong to adjacent edges.
        let first = firstIndex(in: traceEdges) { $0.end >= match.position - 1e-6 }
        let covering = traceEdges[first...].prefix { $0.start <= match.position + 1e-6 }
        let unidentified = covering.filter { ($0.wayID ?? 0) <= 0 }

        var directions: Set<Bool> = []
        for way in match.node.ways {
            for edge in covering where edge.wayID == way.id {
                let local = localWayDirections(at: match.position, on: path, span: edge.start...edge.end, way: way)
                directions.formUnion(local.isEmpty ? [true, false] : local)
            }

            guard covering.isEmpty || !unidentified.isEmpty else { continue }
            let required = min(minimumWayOverlap, way.path.length)
            guard required > 0 else { continue }
            let candidates: Set<Bool>
            if unidentified.count < covering.count {
                // At a shared endpoint, anchor the fallback on the side without a way ID.
                candidates = unidentified.reduce(into: []) { directions, edge in
                    directions.formUnion(localWayDirections(at: match.position, on: path,
                                                            span: edge.start...edge.end, way: way))
                }
            } else if required < minimumWayOverlap {
                candidates = localWayDirections(at: match.position, on: path, span: roadSpan, way: way)
            } else {
                candidates = [true, false]
            }
            for forward in candidates where !directions.contains(forward) {
                let orientation = forward ? 1.0 : -1.0
                func overlap(_ direction: Double) -> Double {
                    let wayDirection = direction * orientation
                    let routeAvailable = direction > 0 ? roadSpan.upperBound - match.position
                        : match.position - roadSpan.lowerBound
                    let wayAvailable = wayDirection > 0 ? way.path.length - way.position : way.position
                    let limit = min(required, routeAvailable, wayAvailable)
                    var covered = 0.0
                    while covered < limit {
                        let next = min(limit, covered + waySampleSpacing)
                        let routePoint = path.coordinate(at: match.position + direction * next)
                        let wayPoint = way.path.coordinate(at: way.position + wayDirection * next)
                        guard MovementGeodesy.distance(from: routePoint, to: wayPoint) <= wayTolerance else { break }
                        covered = next
                    }
                    return covered
                }
                let overlapTolerance = required < minimumWayOverlap ? 0.1 : 1e-6
                if overlap(-1) + overlap(1) >= required - overlapTolerance {
                    directions.insert(forward)
                }
            }
        }
        return directions
    }

    private static func localWayDirections(at distance: Double, on path: PathDistances, span: ClosedRange<Double>,
                                           way: OverpassStopSigns.WayPosition) -> Set<Bool> {
        let position = min(span.upperBound, max(span.lowerBound, distance))
        let routePoint = path.coordinate(at: position)
        let wayPoint = way.path.coordinate(at: way.position)
        var directions: Set<Bool> = []
        for side in [-1.0, 1.0] {
            let routeAvailable = side > 0 ? span.upperBound - position : position - span.lowerBound
            guard routeAvailable > 0.01 else { continue }
            func alignment(forward: Bool) -> Double {
                let waySide = forward ? side : -side
                let wayAvailable = waySide > 0 ? way.path.length - way.position : way.position
                let distance = min(5, routeAvailable, wayAvailable)
                guard distance > 0.01 else { return -1 }
                let routeHeading = MovementGeodesy.bearing(from: routePoint, to: path.coordinate(at: position + side * distance))
                let wayHeading = MovementGeodesy.bearing(from: wayPoint, to: way.path.coordinate(at: way.position + waySide * distance))
                return cos((routeHeading - wayHeading) * .pi / 180)
            }
            let forward = alignment(forward: true)
            let backward = alignment(forward: false)
            if forward >= 0.5, forward >= backward - 0.01 { directions.insert(true) }
            if backward >= 0.5, backward >= forward - 0.01 { directions.insert(false) }
        }
        return directions
    }

    private static func firstIndex<Element>(in values: [Element], where isAtOrAfter: (Element) -> Bool) -> Int {
        var lower = 0
        var upper = values.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if isAtOrAfter(values[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    private static func corners(of path: PathDistances) -> [Double] {
        guard path.points.count >= 3 else { return [] }
        return (1..<(path.points.count - 1)).compactMap { index in
            let a = path.points[index - 1]
            let b = path.points[index]
            let c = path.points[index + 1]
            guard a != b, b != c else { return nil }
            let approach = MovementGeodesy.bearing(from: b, to: a) + 180
            let departure = MovementGeodesy.bearing(from: b, to: c)
            let angle = abs((departure - approach).remainder(dividingBy: 360))
            return angle >= 25 ? path.values[index] : nil
        }
    }

    private static func matches(of nodes: [OverpassStopSigns.Node], on path: PathDistances,
                                roadSpan: ClosedRange<Double>) -> [Match] {
        guard let origin = path.points.first else { return [] }
        func project(_ coordinate: Coordinate) -> SIMD2<Double> {
            let distance = MovementGeodesy.distance(from: origin, to: coordinate)
            let bearing = MovementGeodesy.bearing(from: origin, to: coordinate) * .pi / 180
            return SIMD2(distance * sin(bearing), distance * cos(bearing))
        }
        var grid: [Cell: [OverpassStopSigns.Node]] = [:]
        var seen: Set<Int64> = []
        for node in nodes where seen.insert(node.id).inserted {
            grid[Cell(project(node.coordinate)), default: []].append(node)
        }

        var matches: [Int64: [Match]] = [:]
        // Restrict each lookup to grid cells crossed by a short piece of the route.
        // Long source edges are split here only for matching.
        let margin = tolerance + 0.01
        for index in path.points.indices.dropLast() {
            guard !Task.isCancelled else { return [] }
            let start = max(path.values[index], roadSpan.lowerBound)
            let end = min(path.values[index + 1], roadSpan.upperBound)
            guard end - start > 1e-6 else { continue }
            var lower = start
            var from = path.coordinate(at: lower)
            while lower < end {
                let upper = min(end, lower + Cell.size)
                let to = path.coordinate(at: upper)
                let a = project(from)
                let b = project(to)
                let southwest = Cell(SIMD2(min(a.x, b.x) - margin, min(a.y, b.y) - margin))
                let northeast = Cell(SIMD2(max(a.x, b.x) + margin, max(a.y, b.y) + margin))
                let heading = MovementGeodesy.bearing(from: from, to: to)
                for x in southwest.x...northeast.x {
                    for y in southwest.y...northeast.y {
                        for node in grid[Cell(x: x, y: y)] ?? [] {
                            let along = MovementGeodesy.forwardDistance(from: from, to: node.coordinate, heading: heading)
                            let clamped = min(upper - lower, max(0, along))
                            let closest = MovementGeodesy.destination(from: from, bearing: heading, distance: clamped)
                            let offset = MovementGeodesy.distance(from: closest, to: node.coordinate)
                            guard offset <= tolerance else { continue }
                            let match = Match(node: node, position: lower + clamped, offset: offset)
                            if let last = matches[node.id]?.last, match.position - last.position <= 2 * tolerance {
                                if offset < last.offset { matches[node.id]?.removeLast() } else { continue }
                            }
                            matches[node.id, default: []].append(match)
                        }
                    }
                }
                lower = upper
                from = to
            }
        }
        return matches.values.flatMap { $0 }.sorted {
            $0.position == $1.position ? $0.node.id < $1.node.id : $0.position < $1.position
        }
    }

    private static func remap(_ segments: [RouteSegment], using indices: [Int],
                              inserting markers: [RouteSegment]) -> [RouteSegment] {
        let markers = markers.sorted { $0.startIndex < $1.startIndex }
        var nextMarker = 0
        var result: [RouteSegment] = []
        for original in segments {
            var segment = original
            segment.startIndex = indices[original.startIndex]
            segment.endIndex = indices[original.endIndex]
            while nextMarker < markers.count, markers[nextMarker].startIndex <= segment.endIndex {
                let marker = markers[nextMarker]
                if segment.startIndex < marker.startIndex {
                    var leading = segment
                    leading.endIndex = marker.startIndex
                    result.append(leading)
                    segment.startIndex = marker.startIndex
                }
                result.append(marker)
                nextMarker += 1
            }
            if segment.startIndex < segment.endIndex || original.startIndex == original.endIndex {
                result.append(segment)
            }
        }
        result.append(contentsOf: markers[nextMarker...])
        return result
    }
}
