import Foundation

public struct LocalSignalEstimator: SignalEstimator {
    private let store: OpenCellIDStore?
    private static let samplingDistance = 400.0
    private static let minimumStretch = 200.0

    public init(towers: (any CellTowerData)?) {
        // CellTowerData is the download/settings interface. The local store can
        // also hand out immutable map snapshots for synchronous, offline lookups.
        store = towers as? OpenCellIDStore
    }

    public func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        guard !Task.isCancelled, !route.segments.isEmpty else { return route }
        let indexes = await store?.towerIndexes() ?? []
        guard !Task.isCancelled, let distances = Self.distances(for: route.path) else { return route }
        var spans: [Span] = []
        for (index, segment) in route.segments.enumerated() {
            guard !Task.isCancelled else { return route }
            let start = segment.startIndex
            let end = segment.endIndex
            let fallback = Self.roadSignal(segment.roadKind)
            guard distances.indices.contains(start), distances.indices.contains(end), end >= start else {
                spans.append(Span(segment: index, start: start, end: end, signal: fallback))
                continue
            }
            if indexes.isEmpty || segment.roadKind == .tunnel || end == start {
                let signal = end == start && segment.roadKind != .tunnel
                    ? Self.estimate(at: route.path[start], kind: segment.roadKind, indexes: indexes) : fallback
                spans.append(Span(segment: index, start: start, end: end, signal: signal))
                continue
            }
            var lower = start
            while lower < end {
                guard !Task.isCancelled else { return route }
                var upper = lower + 1
                while upper < end && distances[upper] - distances[lower] < Self.samplingDistance {
                    guard !Task.isCancelled else { return route }
                    upper += 1
                }
                guard let point = Self.midpoint(of: lower...upper, path: route.path, distances: distances)
                else { return route }
                let signal = Self.estimate(at: point, kind: segment.roadKind, indexes: indexes)
                spans.append(Span(segment: index, start: lower, end: upper, signal: signal))
                lower = upper
            }
        }

        Self.smooth(&spans, segments: route.segments, distances: distances)
        var annotated = route
        var segments: [RouteSegment] = []
        var originalIndex: Int?
        for span in spans {
            guard !Task.isCancelled else { return route }
            if originalIndex == span.segment, let last = segments.last,
               last.endIndex == span.start && last.signalEstimate == span.signal {
                segments[segments.count - 1].endIndex = span.end
            } else {
                var segment = route.segments[span.segment]
                segment.startIndex = span.start
                segment.endIndex = span.end
                segment.signalEstimate = span.signal
                segments.append(segment)
                originalIndex = span.segment
            }
        }
        guard !Task.isCancelled else { return route }
        annotated.segments = segments
        return annotated
    }

    private static func roadSignal(_ kind: RoadKind) -> SignalLevel {
        switch kind {
        case .urbanStreet: .four
        case .highway, .ruralRoad, .unknown: .three
        case .track, .footpath, .ferry: .two
        case .tunnel: .one
        }
    }

    private static func estimate(at point: Coordinate, kind: RoadKind, indexes: [CellTowerIndex]) -> SignalLevel {
        guard point.isValid else { return roadSignal(kind) }
        var covered = false
        var combined = CellTowerIndex.Observations()
        for index in indexes where index.covers(point) {
            guard !Task.isCancelled else { return roadSignal(kind) }
            covered = true
            let found = index.observations(near: point)
            combined.count += found.count
            combined.nearest = min(combined.nearest, found.nearest)
            if combined.isDenseAndClose { return .four }
        }
        guard covered else { return roadSignal(kind) }
        if !combined.nearest.isFinite { return .one }
        if combined.count >= 3 || (combined.nearest <= 1_500 && (kind == .urbanStreet || kind == .highway)) {
            return .three
        }
        return .two
    }

    private static func distances(for path: [Coordinate]) -> [Double]? {
        guard !path.isEmpty else { return [] }
        var distances = [0.0]
        distances.reserveCapacity(path.count)
        var total = 0.0
        for (start, end) in zip(path, path.dropFirst()) {
            guard !Task.isCancelled else { return nil }
            if start.isValid && end.isValid { total += MovementGeodesy.distance(from: start, to: end) }
            distances.append(total)
        }
        return distances
    }

    private static func midpoint(of range: ClosedRange<Int>, path: [Coordinate], distances: [Double]) -> Coordinate? {
        let middle = (distances[range.lowerBound] + distances[range.upperBound]) / 2
        var index = range.lowerBound
        while index < range.upperBound && distances[index + 1] < middle {
            guard !Task.isCancelled else { return nil }
            index += 1
        }
        guard index < range.upperBound, distances[index] < middle, path[index].isValid, path[index + 1].isValid else {
            return path[index]
        }
        return MovementGeodesy.destination(from: path[index], bearing: MovementGeodesy.bearing(
            from: path[index], to: path[index + 1]
        ), distance: middle - distances[index])
    }

    private struct Span {
        let segment: Int
        let start: Int
        let end: Int
        var signal: SignalLevel
    }

    private struct Run {
        var spans: Range<Int>
        let signal: SignalLevel
        let start: Double
        var end: Double
        var length: Double { end - start }
    }

    private static func smooth(_ spans: inout [Span], segments: [RouteSegment], distances: [Double]) {
        var runs: [Run] = []
        var previousEnd: Int?
        for index in spans.indices {
            guard !Task.isCancelled else { return }
            let span = spans[index]
            if previousEnd != span.start || segments[span.segment].roadKind == .tunnel ||
                !distances.indices.contains(span.start) || !distances.indices.contains(span.end) {
                smoothRuns(runs, into: &spans)
                runs.removeAll(keepingCapacity: true)
            }
            previousEnd = nil
            guard segments[span.segment].roadKind != .tunnel,
                  distances.indices.contains(span.start), distances.indices.contains(span.end), span.end >= span.start
            else { continue }
            previousEnd = span.end
            if let last = runs.indices.last, runs[last].signal == span.signal {
                runs[last].spans = runs[last].spans.lowerBound..<(index + 1)
                runs[last].end = distances[span.end]
            } else {
                runs.append(Run(spans: index..<(index + 1), signal: span.signal,
                                start: distances[span.start], end: distances[span.end]))
            }
        }
        smoothRuns(runs, into: &spans)
    }

    private static func smoothRuns(_ runs: [Run], into spans: inout [Span]) {
        guard runs.count > 1 else { return }
        var sustained: [Run] = []
        var longest = runs[0]
        for run in runs {
            guard !Task.isCancelled else { return }
            if run.length >= minimumStretch { sustained.append(run) }
            if run.length > longest.length { longest = run }
        }
        let stable = sustained.isEmpty ? [longest] : sustained
        var following = 0
        for run in runs {
            guard !Task.isCancelled else { return }
            let middle = (run.start + run.end) / 2
            while following < stable.count - 1 && stable[following].end < middle {
                guard !Task.isCancelled else { return }
                following += 1
            }
            var signal = stable[following].signal
            if following > 0 && middle - stable[following - 1].end <= stable[following].start - middle {
                signal = stable[following - 1].signal
            }
            for index in run.spans {
                guard !Task.isCancelled else { return }
                spans[index].signal = signal
            }
        }
    }
}
