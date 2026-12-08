import Observation
import ParrotCore

/// Picks the coordinate for the search panel's "Current Location" row.
enum CurrentLocationChoice {
    static func resolve(isFaking: Bool, simulated: Coordinate?, real: Coordinate?,
                        isUpdating: Bool = false, isUncertain: Bool = false) -> Coordinate? {
        guard !isUpdating, !isUncertain else { return nil }
        return isFaking ? simulated : real
    }
}

/// The state of the fresh real-location read for a visible search panel.
@MainActor
@Observable
final class CurrentLocationRead {
    enum State: Equatable {
        case locating
        case ready(Coordinate)
        case unavailable

        var coordinate: Coordinate? {
            if case let .ready(coordinate) = self { return coordinate }
            return nil
        }
    }

    private(set) var state: State = .locating

    func refresh(_ read: (@MainActor () async -> Coordinate?)?) async {
        guard !Task.isCancelled else { return }
        reset()
        guard let read else { return }
        let coordinate = await read()
        guard !Task.isCancelled else { return }
        state = coordinate.map(State.ready) ?? .unavailable
    }

    func reset() {
        state = .locating
    }
}

/// What the search panel needs to offer "Current Location".
struct CurrentLocationSource {
    let isFaking: Bool
    let simulated: Coordinate?
    let isUpdating: Bool
    let isUncertain: Bool
    /// Whether it is OK to read (and possibly prompt for) the real location right now.
    let canReadReal: Bool
    let readReal: @MainActor () async -> Coordinate?
}

/// What the "Home" row under "Current Location" needs.
struct HomeRowSource {
    let saved: SavedHome?
    /// Called when there is no saved Home yet: should open the setup sheet.
    let onAdd: () -> Void
}
