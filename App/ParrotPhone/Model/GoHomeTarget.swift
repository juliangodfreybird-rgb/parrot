import ParrotCore

/// A Home the user saved on purpose (as opposed to the automatic start spot).
struct SavedHome: Equatable, Sendable {
    var coordinate: Coordinate
    /// Display name or address.
    var name: String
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
