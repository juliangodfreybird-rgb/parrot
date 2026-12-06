import Foundation

enum StopSignMatching {
    private static let tolerance = 2.5
    private static let controlSpacing = 15.0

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

    private struct Line {
        let position: Double
        let rule: StopSignRule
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
        let existing = route.trafficControls.enumerated().map {
            (position: path.values[$0.element.pathIndex] + MovementTraffic.stopLineSetback,
             index: $0.offset, kind: $0.element.kind)
        }.sorted { $0.position < $1.position }

        var lines: [Double: StopSignRule] = [:]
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
            guard let line = stopLine(for: match, pathLength: path.length, traceEdges: traceEdges,
                                      intersections: intersections) else { continue }

            // Merge colocated OSM nodes while retaining separate signed approaches.
            let newOutbound = line.rule.appliesOutbound && position - previousOutbound > tolerance
            let newReturn = line.rule.appliesOnReturn && position - previousReturn > tolerance
            guard newOutbound || newReturn, lines[line.position] == nil else { continue }
            if newOutbound != line.rule.appliesOutbound || newReturn != line.rule.appliesOnReturn { continue }
            if newOutbound { previousOutbound = position }
            if newReturn { previousReturn = position }
            lines[line.position] = line.rule
            if let traceStop = nearby.min(by: { abs($0.position - position) < abs($1.position - position) }) {
                replaced.insert(traceStop.index)
            }
        }
        guard !lines.isEmpty,
              let (cutPath, oldIndices, cutIndices) = path.inserting(lines.keys.sorted(), pointLimit: pointLimit)
        else { return route }

        var enriched = route
        enriched.path = cutPath
        enriched.trafficControls = route.trafficControls.enumerated().compactMap { index, control in
            guard !replaced.contains(index) else { return nil }
            return TrafficControl(pathIndex: oldIndices[control.pathIndex], kind: control.kind)
        }
        var markers: [RouteSegment] = []
        for (distance, rule) in lines {
            guard let index = cutIndices[distance] else { continue }
            enriched.trafficControls.append(TrafficControl(pathIndex: index, kind: .stopSign))
            if rule != .both { markers.append(rule.marker(at: index)) }
        }
        enriched.trafficControls.sort { $0.pathIndex < $1.pathIndex }
        enriched.segments = remap(route.segments, using: oldIndices, inserting: markers)
        return enriched
    }

    private static func stopLine(for match: Match, pathLength: Double,
                                 traceEdges: [ValhallaTraceAttributes.MatchedEdge], intersections: [Double]) -> Line? {
        let node = match.node
        let position = match.position
        let direction: Bool?
        if node.tags["direction"] == "both" || node.wayForward == nil && node.isAllWay {
            direction = nil
        } else if let wayForward = node.wayForward, let traceForward = wayDirection(at: position, edges: traceEdges) {
            direction = wayForward == traceForward
        } else {
            let index = firstIndex(in: intersections) { $0 >= position }
            let before = index > 0 ? intersections[index - 1] : -.infinity
            let after = index < intersections.count ? intersections[index] : .infinity
            let nearest = position - before < after - position ? before : after
            let separation = nearest - position
            if abs(separation) > 0.5, abs(separation) <= 45 {
                direction = separation > 0
            } else {
                guard node.wayForward == nil else { return nil }
                direction = nil
            }
        }
        let outboundLine = position - MovementTraffic.stopLineSetback
        let outbound = direction != false && outboundLine > 0
        let returnLine = direction != true ? MovementTraffic.returnLine(beforeNode: position, pathLength: pathLength) : nil
        guard let line = outbound ? outboundLine : returnLine else { return nil }
        return Line(position: line,
                    rule: StopSignRule(outbound: outbound, returning: returnLine != nil, allWay: node.isAllWay))
    }

    private static func wayDirection(at position: Double, edges: [ValhallaTraceAttributes.MatchedEdge]) -> Bool? {
        let first = firstIndex(in: edges) { $0.end >= position - 1e-6 }
        var direction: Bool?
        for edge in edges[first...].prefix(while: { $0.start <= position + 1e-6 }) {
            guard let forward = edge.forward, direction == nil || direction == forward else { return nil }
            direction = forward
        }
        return direction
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
