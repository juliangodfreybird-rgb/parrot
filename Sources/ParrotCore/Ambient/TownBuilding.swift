import Foundation

struct TownBuilding: Codable, Sendable {
    let id: Int64
    let outline: [Coordinate]
}

/// Local polygons make direct entry and exit use the same obstruction check.
struct TownBuildingMap {
    private struct Footprint {
        let id: Int64
        let points: [SIMD2<Double>]
        let x: ClosedRange<Double>
        let y: ClosedRange<Double>

        init?(_ building: TownBuilding, frame: WanderPlane) {
            guard building.outline.count >= 3, building.outline.allSatisfy(\.isValid) else { return nil }
            let points = building.outline.map(frame.point)
            self.id = building.id
            self.points = points
            x = points.map(\.x).min()!...points.map(\.x).max()!
            y = points.map(\.y).min()!...points.map(\.y).max()!
        }

        func contains(_ point: SIMD2<Double>) -> Bool {
            guard x.contains(point.x), y.contains(point.y) else { return false }
            var inside = false
            for (a, b) in zip(points, points.dropFirst() + points.prefix(1)) {
                if (a.y > point.y) != (b.y > point.y),
                   point.x < a.x + (b.x - a.x) * (point.y - a.y) / (b.y - a.y) {
                    inside.toggle()
                }
            }
            return inside
        }

        func blocks(from a: SIMD2<Double>, to b: SIMD2<Double>) -> Bool {
            guard x.overlaps(min(a.x, b.x)...max(a.x, b.x)),
                  y.overlaps(min(a.y, b.y)...max(a.y, b.y)) else { return false }
            if contains(a) || contains(b) { return true }
            func cross(_ p: SIMD2<Double>, _ q: SIMD2<Double>) -> Double { p.x * q.y - p.y * q.x }
            for (c, d) in zip(points, points.dropFirst() + points.prefix(1)) {
                let ab = b - a, cd = d - c
                let denominator = cross(ab, cd)
                guard abs(denominator) > 1e-8 else { continue }
                let t = cross(c - a, cd) / denominator
                let u = cross(c - a, ab) / denominator
                if (0...1).contains(t), (0...1).contains(u) { return true }
            }
            return false
        }
    }

    let frame: WanderPlane
    private let footprints: [Footprint]

    init(_ buildings: [TownBuilding], frame: WanderPlane) {
        self.frame = frame
        footprints = buildings.compactMap { Footprint($0, frame: frame) }
    }

    func obstructionCheck(for place: TownPlace, entry: Coordinate) -> (Coordinate) -> Bool {
        let end = frame.point(entry)
        let point = frame.point(place.coordinate)
        let ownBuilding = place.buildingID ?? footprints.filter { $0.contains(point) }.min {
            ($0.x.upperBound - $0.x.lowerBound) * ($0.y.upperBound - $0.y.lowerBound)
                < ($1.x.upperBound - $1.x.lowerBound) * ($1.y.upperBound - $1.y.lowerBound)
        }?.id
        return { start in
            let begin = frame.point(start)
            return !footprints.contains { $0.id != ownBuilding && $0.blocks(from: begin, to: end) }
        }
    }
}
