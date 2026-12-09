import MapKit
import ParrotCore
import simd

/// Cached MapKit objects keep their identity when SwiftUI updates the map.
struct RouteMapGeometry: Equatable {
    struct Line: Equatable, Identifiable {
        let id: Int
        let signal: SignalLevel?
        let polyline: MKPolyline
    }

    let mode: TravelMode
    let showsSignal: Bool
    let lines: [Line]

    struct PreparedLine: Sendable {
        let signal: SignalLevel?
        let coordinates: [Coordinate]
    }

    private struct SignalRun {
        var indices: ClosedRange<Int>
        let signal: SignalLevel?
    }

    @concurrent
    static func prepare(_ route: PlannedRoute) async -> (lines: [PreparedLine], showsSignal: Bool) {
        guard route.path.count >= 2 else { return ([], false) }
        var runs: [SignalRun] = []
        var showsSignal = false
        for segment in route.segments {
            guard segment.startIndex < segment.endIndex,
                  route.path.indices.contains(segment.startIndex),
                  route.path.indices.contains(segment.endIndex) else { continue }
            showsSignal = showsSignal || segment.signalEstimate != nil
            let signal = segment.signalEstimate ?? .three
            if let last = runs.last, last.signal == signal, last.indices.upperBound == segment.startIndex {
                runs[runs.count - 1].indices = last.indices.lowerBound...segment.endIndex
            } else {
                runs.append(SignalRun(indices: segment.startIndex...segment.endIndex, signal: signal))
            }
        }
        // Draw a single line if the signal boundaries alone exceed the vertex budget.
        let minimum = runs.reduce(0) { $0 + DisplayPath.minimumPoints(in: route.path[$1.indices]) }
        if runs.isEmpty || minimum > DisplayPath.pointLimit {
            runs = [SignalRun(indices: 0...(route.path.count - 1), signal: nil)]
            showsSignal = false
        }
        let paths = DisplayPath.simplify(runs.map { route.path[$0.indices] })
        let lines = zip(runs, paths).map { PreparedLine(signal: $0.signal, coordinates: $1) }
        return (lines, showsSignal)
    }
}

struct ParkMapPath: Equatable, Identifiable {
    let id: Int
    let polyline: MKPolyline?
    let start: Coordinate?

    static func prepare(_ paths: [[Coordinate]]) -> [Self] {
        // Park drawings are already bounded by the editor. Preserve their joins and small bevels.
        paths.enumerated().map { index, path in
            if path.count >= 2 {
                return Self(id: index, polyline: DisplayPath.polyline(path), start: nil)
            }
            return Self(id: index, polyline: nil, start: path.first)
        }
    }
}

enum DisplayPath {
    static let pointLimit = 2_000
    private static let toleranceMeters = 1.5

    static func polyline(_ path: [Coordinate]) -> MKPolyline {
        MKPolyline(coordinates: path.map(\.mapCoordinate), count: path.count)
    }

    static func minimumPoints(in path: some BidirectionalCollection<Coordinate>) -> Int {
        let isClosed = path.count >= 4 && path.first == path.last
        return min(path.count, isClosed ? 4 : 2)
    }

    static func simplify(_ paths: [ArraySlice<Coordinate>]) -> [[Coordinate]] {
        var lines = paths.map { simplify($0, toleranceMeters: toleranceMeters) }
        // Allocate the remaining vertices proportionally, keeping each line's endpoints.
        let minimumCounts = lines.map { minimumPoints(in: $0) }
        let minimumTotal = minimumCounts.reduce(0, +)
        var remaining = lines.reduce(0) { $0 + $1.count } - minimumTotal
        var budget = pointLimit - minimumTotal
        guard remaining > budget, budget >= 0 else { return lines }
        for index in lines.indices {
            let line = lines[index]
            let minimum = minimumCounts[index]
            let extra = line.count - minimum
            guard extra > 0 else { continue }
            let allocation = budget * extra / remaining
            remaining -= extra
            budget -= allocation
            let count = minimum + allocation
            if count < line.count {
                lines[index] = (0..<count).map { line[$0 * (line.count - 1) / (count - 1)] }
            }
        }
        return lines
    }

    /// Douglas–Peucker in projected metres. Unwrap map points across the date line.
    private static func simplify(_ path: ArraySlice<Coordinate>, toleranceMeters: Double) -> [Coordinate] {
        guard path.count > 2, let first = path.first else { return Array(path) }
        let metersPerPoint = MKMetersPerMapPointAtLatitude(first.latitude)
        let worldWidth = MKMapSize.world.width
        var previousX = MKMapPoint(first.mapCoordinate).x
        let points = path.map { coordinate in
            let point = MKMapPoint(coordinate.mapCoordinate)
            let x = previousX + (point.x - previousX).remainder(dividingBy: worldWidth)
            previousX = x
            return SIMD2(x, point.y) * metersPerPoint
        }
        let last = points.count - 1
        var keep = Array(repeating: false, count: points.count)
        keep[0] = true
        keep[last] = true
        var ranges = [0...last]
        while let range = ranges.popLast() {
            guard !Task.isCancelled else { return [] }
            let start = range.lowerBound
            let end = range.upperBound
            let baseline = points[end] - points[start]
            let lengthSquared = simd_length_squared(baseline)
            var furthest = start
            var maxError = toleranceMeters * toleranceMeters
            for index in (start + 1)..<end {
                let offset = points[index] - points[start]
                let fraction = lengthSquared > 0 ? min(1, max(0, simd_dot(offset, baseline) / lengthSquared)) : 0
                let error = simd_length_squared(offset - baseline * fraction)
                if error > maxError {
                    furthest = index
                    maxError = error
                }
            }
            if furthest != start {
                keep[furthest] = true
                ranges.append(start...furthest)
                ranges.append(furthest...end)
            }
        }
        return zip(path, keep).compactMap { $1 ? $0 : nil }
    }
}
