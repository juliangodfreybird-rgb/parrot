import Foundation

// TODO-replace: these minimal local types stand in for ParrotCore's Coordinate/TravelMode
// until ParrotCore builds for iOS. Swap for `import ParrotCore` then.

struct Coordinate: Codable, Sendable, Hashable {
    var latitude: Double
    var longitude: Double

    /// Great-circle distance in meters.
    func distance(to other: Coordinate) -> Double {
        let r = 6_371_000.0
        let p1 = latitude * .pi / 180, p2 = other.latitude * .pi / 180
        let dp = p2 - p1, dl = (other.longitude - longitude) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, sqrt(a)))
    }

    /// Move `meters` along `heading` (degrees clockwise from north).
    func moved(meters: Double, heading: Double) -> Coordinate {
        let h = heading * .pi / 180
        let dLat = meters * cos(h) / 111_320
        let dLon = meters * sin(h) / (111_320 * max(0.01, cos(latitude * .pi / 180)))
        return Coordinate(latitude: latitude + dLat, longitude: longitude + dLon)
    }

    func interpolated(to other: Coordinate, fraction f: Double) -> Coordinate {
        Coordinate(latitude: latitude + (other.latitude - latitude) * f,
                   longitude: longitude + (other.longitude - longitude) * f)
    }
}

enum TravelMode: String, CaseIterable, Identifiable, Sendable {
    case walk, bike, drive
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self { case .walk: "figure.walk"; case .bike: "bicycle"; case .drive: "car.fill" }
    }
    /// Realistic speed range in meters per second.
    var speedRange: ClosedRange<Double> {
        switch self { case .walk: 0.9...1.6; case .bike: 3.5...7; case .drive: 5...30 }
    }
}

enum SpeedUnit: String, CaseIterable, Identifiable {
    case mph, kmh
    var id: String { rawValue }
    var label: String { self == .mph ? "mph" : "km/h" }
    func format(metersPerSecond v: Double) -> String {
        let x = self == .mph ? v * 2.23694 : v * 3.6
        return String(format: "%.1f %@", x, label)
    }
}
