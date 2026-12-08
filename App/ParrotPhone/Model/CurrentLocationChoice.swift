import ParrotCore

/// Picks the coordinate for the search panel's "Current Location" row.
enum CurrentLocationChoice {
    static func resolve(isFaking: Bool, simulated: Coordinate?, real: Coordinate?,
                        isUpdating: Bool = false, isUncertain: Bool = false) -> Coordinate? {
        guard !isUpdating, !isUncertain else { return nil }
        return isFaking ? simulated : real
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
