import Foundation
import ParrotCore

/// A Home the user saved on purpose (as opposed to the automatic start spot).
struct SavedHome: Equatable, Sendable {
    var coordinate: Coordinate
    /// Display name or address.
    var name: String

    var needsAddressMigration: Bool { name == "Current Location" }

    static func coordinateFallback(_ coordinate: Coordinate) -> Self {
        .init(coordinate: coordinate,
              name: String(format: "%.4f, %.4f", locale: Locale(identifier: "en_US_POSIX"),
                           coordinate.latitude, coordinate.longitude))
    }

    static func streetAddress(number: String?, street: String?, town: String?) -> String? {
        func nonempty(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        guard let street = nonempty(street) else { return nil }
        let line = [nonempty(number), street].compactMap { $0 }.joined(separator: " ")
        return [line, nonempty(town)].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Where the Home button drives to: the saved Home, else where faking began, else nowhere.
enum GoHomeTarget: Equatable, Sendable {
    case savedHome(Coordinate)
    case startSpot(Coordinate)

    var coordinate: Coordinate {
        switch self {
        case let .savedHome(c), let .startSpot(c): c
        }
    }

    var isSavedHome: Bool {
        if case .savedHome = self { return true }
        return false
    }

    static func choose(savedHome: SavedHome?, startSpot: Coordinate?) -> GoHomeTarget? {
        if let savedHome { return .savedHome(savedHome.coordinate) }
        if let startSpot { return .startSpot(startSpot) }
        return nil
    }
}
