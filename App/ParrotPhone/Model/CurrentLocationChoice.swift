import ParrotCore

/// Picks the coordinate for the search panel's "Current Location" row.
enum CurrentLocationChoice {
    /// Faking means where the phone appears to be; otherwise the real fix. Nil means unavailable.
    static func resolve(isSimulating: Bool, simulated: Coordinate?, real: Coordinate?) -> Coordinate? {
        isSimulating ? simulated : real
    }
}

/// What the search panel needs to offer "Current Location".
struct CurrentLocationSource {
    let isSimulating: Bool
    let simulated: Coordinate?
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
