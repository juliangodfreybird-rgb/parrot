import Foundation
import ParrotCore

struct RestoreMapCenter: Equatable {
    // PhoneMap supplies fixes that pass the real-location marker's filter.
    struct Fix {
        let coordinate: Coordinate
        let timestamp: Date
        let restoredAt: Date?
    }

    let restoredAt: Date
    let startSpot: Coordinate?

    func target(fix: Fix?, timedOut: Bool) -> Coordinate? {
        if let fix, fix.restoredAt == restoredAt {
            // The marker can display a cached fix while the camera waits for a fresh one.
            return timedOut || fix.timestamp >= restoredAt ? fix.coordinate : nil
        }
        return timedOut ? startSpot ?? fix?.coordinate : nil
    }

    static func cameraDistance(current: Double?, metersPerCameraMeter: Double?) -> Double {
        // Convert a 1 km map width to a camera distance using the current projection.
        let cityBlockDistance = metersPerCameraMeter.map { 1_000 / $0 } ?? 1_000
        return min(current ?? cityBlockDistance, cityBlockDistance)
    }
}
