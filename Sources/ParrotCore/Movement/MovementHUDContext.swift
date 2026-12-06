import Foundation

/// Resolves display information from the route and playback samples.
public struct MovementHUDContext: Sendable {
    private let distance: Double
    private let retraces: Bool
    private let limits: [Limit]
    private let signalLines: [Coordinate: [Double]]

    private struct Limit: Sendable {
        let end: Double
        let speed: Double?
        let source: SpeedLimitSource
    }

    public init(route: PlannedRoute, repeatMode: RepeatMode) {
        let path = PathDistances(route.path)
        distance = path.length
        let closingLoop = repeatMode == .loop && route.path.count >= 2
            && MovementGeodesy.distance(from: route.path[0], to: route.path[route.path.count - 1]) <= 30
        retraces = repeatMode != .once && !closingLoop
        limits = route.segments.compactMap { segment in
            guard segment.startIndex < segment.endIndex, path.values.indices.contains(segment.endIndex) else { return nil }
            return Limit(end: path.values[segment.endIndex], speed: segment.speedLimitMps, source: segment.speedLimitSource)
        }
        var lines: [Coordinate: [Double]] = [:]
        if route.mode == .drive {
            for control in route.trafficControls where control.kind == .trafficSignal {
                guard route.path.indices.contains(control.pathIndex) else { continue }
                lines[route.path[control.pathIndex], default: []].append(path.values[control.pathIndex])
            }
        }
        signalLines = lines
    }

    public func speedLimitSource(for sample: MovementSample) -> SpeedLimitSource? {
        guard let speed = sample.speedLimitMps else { return nil }
        let position = position(for: sample)
        var lower = 0
        var upper = limits.count
        while lower < upper {
            let middle = (lower + upper) / 2
            let end = limits[middle].end
            let passed = position.reversed ? end < position.distance - 1e-6 : end <= position.distance + 1e-6
            if passed { lower = middle + 1 } else { upper = middle }
        }
        // A fix at a segment boundary can round to either side. Use the sample's
        // actual sign value to resolve the neighboring segment in that case.
        for index in [lower, lower - 1, lower + 1] where limits.indices.contains(index) {
            if limits[index].speed == speed { return limits[index].source }
        }
        return .estimated
    }

    public func isStoppedAtRedLight(_ sample: MovementSample) -> Bool {
        guard !sample.finished, sample.speedMps == 0, sample.distanceCoveredMeters > 0,
              let positions = signalLines[sample.onPath] else { return false }
        let distanceAlongRoute = position(for: sample).distance
        return positions.contains { abs($0 - distanceAlongRoute) < 1e-5 }
    }

    private func position(for sample: MovementSample) -> (distance: Double, reversed: Bool) {
        let progress = sample.progress * distance
        if retraces, distance > 0 {
            let previousPasses = ((sample.distanceCoveredMeters - progress) / distance).rounded()
            if previousPasses.truncatingRemainder(dividingBy: 2) == 1 {
                return (distance - progress, true)
            }
        }
        return (progress, false)
    }
}
