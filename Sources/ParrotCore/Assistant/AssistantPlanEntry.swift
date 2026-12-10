extension AssistantSetup {
    /// The connector's destination, or nil if the current fix can start this setup.
    /// The approved setup itself is preserved for playback.
    public func ambientEntry(from current: Coordinate) throws(ParrotError) -> Coordinate? {
        switch self {
        case let .wander(area):
            switch area.style {
            case .town:
                let range = WanderArea.radiusRange
                let radius = area.radiusMeters.isFinite
                    ? min(range.upperBound, max(range.lowerBound, area.radiusMeters)) : range.lowerBound
                if let start = area.startPoint, start.isValid, MovementGeodesy.distance(from: area.center, to: start) <= radius + 805 {
                    return current == start ? nil : start
                }
                return MovementGeodesy.distance(from: area.center, to: current) > radius ? area.center : nil
            case let .park(paths):
                guard let origin = ParkStreetGraph.startPoint(in: paths) else {
                    throw ParrotError(code: "wander_no_park_paths", message: "This Park Wander needs a usable path.")
                }
                let graph = try ParkStreetGraph.build(paths: paths, near: origin)
                guard !graph.edges.isEmpty else {
                    throw ParrotError(code: "wander_no_park_paths", message: "This Park Wander needs a usable path.")
                }
                let snapped = ParkStreetGraph.snapping([current], onto: graph)
                let entry = snapped.graph.nodes[snapped.nodes[0]]
                // The park graph merges vertices within five centimeters.
                return MovementGeodesy.distance(from: entry, to: current) <= 0.05 ? nil : entry
            }
        case let .house(area):
            let corners = area.outline.filter(\.isValid)
            guard corners.count >= 3, let origin = corners.first else {
                throw ParrotError(code: "house_bad_outline", message: "This House needs a usable outline.")
            }
            let plane = AmbientPlane(origin: origin)
            let polygon = AmbientPolygon(corners.map(plane.local))
            guard polygon.area > 0 else {
                throw ParrotError(code: "house_bad_outline", message: "This House needs a usable outline.")
            }
            if polygon.contains(plane.local(current)) { return nil }
            return plane.coordinate(polygon.poleOfInaccessibility())
        case .teleport, .route, .travel, .stay:
            return nil
        }
    }
}
