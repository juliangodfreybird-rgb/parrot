import Foundation
import ParrotCore

extension Coordinate {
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
}

extension TravelMode {
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self { case .walk: "figure.walk"; case .bike: "bicycle"; case .drive: "car.fill" }
    }
    /// Realistic speed range in meters per second.
    var speedRange: ClosedRange<Double> {
        switch self { case .walk: 0.9...1.6; case .bike: 3.5...7; case .drive: 5...30 }
    }
    /// Joystick acceleration / braking limits (m/s^2); same values ParrotCore's simulator uses.
    var accelerationLimit: Double { switch self { case .walk: 0.5; case .bike: 1.0; case .drive: 2.0 } }
    var decelerationLimit: Double { switch self { case .walk: 0.5; case .bike: 1.0; case .drive: 3.0 } }
}

enum SpeedUnit: String, CaseIterable, Identifiable {
    case mph, kmh
    var id: String { rawValue }
    var label: String { self == .mph ? "mph" : "km/h" }
    func format(metersPerSecond v: Double) -> String {
        let x = self == .mph ? v * 2.23694 : v * 3.6
        return String(format: "%.1f %@", x, label)
    }
    /// "0.4 mi" / "650 ft" / "3.2 km" / "800 m".
    func formatDistance(meters m: Double) -> String {
        switch self {
        case .mph:
            let mi = m / 1609.344
            return mi >= 0.1 ? String(format: "%.1f mi", mi) : String(format: "%.0f ft", m * 3.28084)
        case .kmh:
            return m >= 1000 ? String(format: "%.1f km", m / 1000) : String(format: "%.0f m", m)
        }
    }
}

func formatDuration(_ seconds: Double) -> String {
    let mins = max(1, Int((seconds / 60).rounded(.up)))
    if mins < 60 { return "\(mins) min" }
    return "\(mins / 60) h \(mins % 60) min"
}
