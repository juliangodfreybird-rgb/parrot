import Foundation
import ParrotCore

struct RestoreMapCenter: Equatable {
    // PhoneMap supplies fixes that pass the real-location marker's filter.
    struct Fix: Equatable {
        let coordinate: Coordinate
        let timestamp: Date
        let restoredAt: Date?

        func isRecent(at now: Date = Date()) -> Bool {
            abs(timestamp.timeIntervalSince(now)) <= 5
        }

        static func newest(_ first: Self?, _ second: Self?) -> Self? {
            guard let first, let second else { return first ?? second }
            return first.timestamp >= second.timestamp ? first : second
        }
    }

    let restoredAt: Date
    let startSpot: Coordinate?
    var simulated: Coordinate? = nil

    func target(fix: Fix?, timedOut: Bool) -> Coordinate? {
        let safeFix: Fix? = fix.flatMap { $0.coordinate == simulated ? nil : $0 }
        if let safeFix, safeFix.restoredAt == restoredAt {
            return timedOut || safeFix.timestamp >= restoredAt ? safeFix.coordinate : nil
        }
        guard timedOut else { return nil }
        if let startSpot, startSpot != simulated { return startSpot }
        return safeFix?.coordinate
    }

    static func showsMarker(trackingAllowed: Bool, awaitingRestore: Bool,
                            locationRestoredAt: Date?, restoredAt: Date?) -> Bool {
        trackingAllowed && !awaitingRestore && locationRestoredAt == restoredAt
    }

    static func cameraDistance(current: Double?, metersPerCameraMeter: Double?) -> Double {
        // Convert a 1 km map width to a camera distance using the current projection.
        let cityBlockDistance = metersPerCameraMeter.map { 1_000 / $0 } ?? 1_000
        return min(current ?? cityBlockDistance, cityBlockDistance)
    }
}

enum LaunchMapCenter {
    static func target(isFaking: Bool, simulated: Coordinate?, realFix: Coordinate?,
                       authorized: Bool, tutorialPending: Bool, userMoved: Bool) -> Coordinate? {
        guard !userMoved else { return nil }
        if isFaking { return simulated.flatMap { $0.isValid ? $0 : nil } }
        guard authorized, !tutorialPending else { return nil }
        return realFix.flatMap { $0.isValid ? $0 : nil }
    }
}

enum CurrentSpotMapCenter {
    static func target(simulated: Coordinate?, pin: Coordinate?, realFix: Coordinate?) -> Coordinate? {
        simulated ?? pin ?? realFix
    }
}
