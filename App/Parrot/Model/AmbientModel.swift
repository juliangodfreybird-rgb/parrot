import Foundation
import ParrotCore

enum AmbientKind: String, Equatable {
    case wander, house
}

/// What a click on the map does while editing Wander.
enum WanderTool: Equatable {
    case setCenter, addFavorite, drawPath
}

enum WanderStyleChoice: String, CaseIterable {
    case town = "Town"
    case park = "Park"
}

/// What a click on the map does while editing House.
enum HouseTool: Equatable {
    case outline, bedroom
}

/// Editing state for the Wander and House tabs, plus remembering the last setup of each.
/// Starting and stopping playback is done by `AppModel` (it owns the phone-safety rules).
@Observable @MainActor
final class AmbientModel {
    private enum Key {
        static let wander = "ambient.wander.v1"
        static let house = "ambient.house.v1"
    }

    // The stored fields match older WanderArea payloads, with room for an unfinished setup.
    private struct WanderSetup: Codable {
        var center: Coordinate?
        var radiusMeters: Double
        var favorites: [FavoriteSpot]?
        var mode: TravelMode?
        var style: WanderStyle?
        var savedParkPaths: [[Coordinate]]?
        var parkPathIsOpen: Bool?
    }

    static let maxParkPaths = 20
    static let maxParkPathPoints = 200

    static let presets: [(name: String, meters: Double)] = [
        ("Park", 250), ("Neighbourhood", 1_000), ("Town", 5_000),
    ]

    private let defaults: UserDefaults
    private var isLoading = true

    // MARK: Wander

    var wanderCenter: Coordinate? { didSet { saveWander() } }
    var wanderRadius: Double = 500 { didSet { saveWander() } }
    var wanderMode: TravelMode = .walk {
        didSet {
            if wanderMode == .drive { wanderMode = .walk }
            saveWander()
        }
    }
    var wanderStyle: WanderStyleChoice = .town {
        didSet {
            guard oldValue != wanderStyle else { return }
            resetWanderTool()
            saveWander()
        }
    }
    private(set) var parkPaths: [[Coordinate]] = []
    private var parkPathIsOpen = false
    private(set) var favorites: [FavoriteSpot] = [] { didSet { saveWander() } }
    var wanderTool: WanderTool = .setCenter {
        didSet { wanderEditMessage = nil }
    }
    private(set) var wanderEditMessage: String?
    private(set) var selectedFavoriteID: FavoriteSpot.ID?
    private(set) var favoriteSelectionRequest = 0

    // MARK: House

    private(set) var houseOutline: [Coordinate] = [] { didSet { saveHouse() } }
    var bedroom: Coordinate? { didSet { saveHouse() } }
    var houseTool: HouseTool = .outline
    /// 1 (very calm) ... 5 (very active). Night is always near-still.
    private(set) var houseActivityLevel: Int = 3 { didSet { saveHouse() } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.object(forKey: Key.wander) as? Data,
           let setup = try? JSONDecoder().decode(WanderSetup.self, from: data) {
            wanderCenter = setup.center.flatMap { $0.isValid ? $0 : nil }
            wanderRadius = Self.clampedRadius(setup.radiusMeters)
            wanderMode = setup.mode == .bike ? .bike : .walk
            favorites = (setup.favorites ?? []).filter(\.coordinate.isValid).map(Self.sanitized)
            switch setup.style ?? .town {
            case .town:
                parkPaths = Self.sanitizedParkPaths(setup.savedParkPaths ?? [])
            case let .park(paths):
                wanderStyle = .park
                parkPaths = Self.sanitizedParkPaths(paths)
            }
            parkPathIsOpen = !parkPaths.isEmpty && (setup.parkPathIsOpen ?? (parkPaths.last?.count == 1))
            resetWanderTool()
        }
        if let data = (defaults.object(forKey: Key.house) as? Data),
           let area = try? JSONDecoder().decode(HouseArea.self, from: data) {
            houseOutline = area.outline.filter(\.isValid)
            bedroom = area.bedroom.flatMap { $0.isValid ? $0 : nil }
            houseActivityLevel = min(HouseArea.activityRange.upperBound,
                                     max(HouseArea.activityRange.lowerBound, area.activityLevel))
        }
        isLoading = false
    }

    // MARK: Wander editing

    static func clampedRadius(_ meters: Double) -> Double {
        guard meters.isFinite else { return 500 }
        return min(WanderArea.radiusRange.upperBound, max(WanderArea.radiusRange.lowerBound, meters))
    }

    private static func sanitized(_ spot: FavoriteSpot) -> FavoriteSpot {
        var spot = spot
        spot.weight = min(5, max(1, spot.weight))
        return spot
    }

    func setRadius(_ meters: Double) { wanderRadius = Self.clampedRadius(meters) }

    /// Handles a map click or search result while editing Wander.
    @discardableResult
    func wanderClick(_ pin: MapPin) -> Bool {
        guard pin.coordinate.isValid else { return false }
        switch wanderTool {
        case .setCenter:
            wanderCenter = pin.coordinate
            resetWanderTool()
        case .addFavorite:
            guard addFavorite(at: pin.coordinate, name: pin.name == "Dropped pin" ? nil : pin.name) else {
                return false
            }
            resetWanderTool()
        case .drawPath:
            return addParkPoint(pin.coordinate)
        }
        return true
    }

    func resetWanderTool() {
        wanderTool = wanderStyle == .park ? .drawPath : .setCenter
    }

    private func addFavorite(at coordinate: Coordinate, name: String? = nil) -> Bool {
        guard coordinate.isValid else { return false }
        guard let wanderCenter else {
            wanderEditMessage = "Set the middle of the area first."
            return false
        }
        guard AmbientGeometry.meters(from: wanderCenter, to: coordinate) <= wanderRadius else {
            wanderEditMessage = "Favourites must be inside the circle."
            return false
        }
        let spot = FavoriteSpot(coordinate: coordinate, name: name)
        favorites.append(spot)
        selectFavorite(spot.id)
        return true
    }

    func selectFavorite(_ id: FavoriteSpot.ID) {
        guard favorites.contains(where: { $0.id == id }) else { return }
        selectedFavoriteID = id
        favoriteSelectionRequest += 1
        wanderEditMessage = nil
    }

    func removeFavorite(_ id: FavoriteSpot.ID) {
        favorites.removeAll { $0.id == id }
        if selectedFavoriteID == id { selectedFavoriteID = nil }
    }

    func renameFavorite(_ id: FavoriteSpot.ID, to name: String) {
        guard let index = favorites.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        favorites[index].name = trimmed.isEmpty ? nil : name
    }

    func setWeight(_ id: FavoriteSpot.ID, to weight: Int) {
        guard let index = favorites.firstIndex(where: { $0.id == id }) else { return }
        favorites[index].weight = min(5, max(1, weight))
    }

    func clearWander() {
        wanderCenter = nil
        favorites = []
        selectedFavoriteID = nil
        clearParkPaths()
        resetWanderTool()
    }

    var canFinishParkPath: Bool {
        parkPathIsOpen && (parkPaths.last?.count ?? 0) >= 2
    }

    func finishParkPath() {
        guard canFinishParkPath else { return }
        parkPathIsOpen = false
        saveWander()
        resetWanderTool()
    }

    func undoParkPoint() {
        guard let index = parkPaths.indices.last else { return }
        parkPaths[index].removeLast()
        parkPathIsOpen = !parkPaths[index].isEmpty
        if !parkPathIsOpen { parkPaths.removeLast() }
        wanderEditMessage = nil
        saveWander()
    }

    func clearParkPaths() {
        parkPaths = []
        parkPathIsOpen = false
        wanderEditMessage = nil
        saveWander()
    }

    private func addParkPoint(_ coordinate: Coordinate) -> Bool {
        if parkPathIsOpen, let index = parkPaths.indices.last {
            guard parkPaths[index].count < Self.maxParkPathPoints else {
                wanderEditMessage = "This path has \(Self.maxParkPathPoints) points. Finish it to start another."
                return false
            }
            guard parkPaths[index].last != coordinate else { return false }
            parkPaths[index].append(coordinate)
        } else {
            guard parkPaths.count < Self.maxParkPaths else {
                wanderEditMessage = "You can draw up to \(Self.maxParkPaths) paths."
                return false
            }
            parkPaths.append([coordinate])
            parkPathIsOpen = true
        }
        wanderEditMessage = nil
        if wanderCenter == nil {
            wanderCenter = coordinate
        } else {
            saveWander()
        }
        return true
    }

    private static func sanitizedParkPaths(_ paths: [[Coordinate]]) -> [[Coordinate]] {
        let validPaths = paths.lazy.map { path in
            var points: [Coordinate] = []
            for coordinate in path where coordinate.isValid && points.last != coordinate {
                points.append(coordinate)
                if points.count == maxParkPathPoints { break }
            }
            return points
        }.filter { !$0.isEmpty }
        return Array(validPaths.prefix(maxParkPaths))
    }

    private var playableParkPaths: [[Coordinate]] {
        parkPaths.filter { $0.count >= 2 }
    }

    var wanderStartHint: String? {
        if wanderStyle == .park && playableParkPaths.isEmpty { return "Draw at least one path" }
        if wanderCenter == nil { return "Click the map to set the middle of the area first." }
        return nil
    }

    func isOutsideWander(_ spot: FavoriteSpot) -> Bool {
        guard let wanderCenter else { return false }
        return AmbientGeometry.meters(from: wanderCenter, to: spot.coordinate) > wanderRadius
    }

    var wanderArea: WanderArea? {
        guard let wanderCenter else { return nil }
        let style: WanderStyle = wanderStyle == .park ? .park(paths: playableParkPaths) : .town
        return WanderArea(center: wanderCenter, radiusMeters: wanderRadius,
                          favorites: favorites.map { spot in
                              var spot = spot
                              if spot.name?.trimmingCharacters(in: .whitespaces).isEmpty == true { spot.name = nil }
                              return spot
                          }, mode: wanderMode, style: style)
    }

    // MARK: House editing

    /// Handles a map click while editing House. Shows instantly.
    func houseClick(_ pin: MapPin) {
        guard pin.coordinate.isValid else { return }
        switch houseTool {
        case .outline:
            houseOutline.append(pin.coordinate)
        case .bedroom:
            bedroom = pin.coordinate
            houseTool = .outline
        }
    }

    func undoCorner() { if !houseOutline.isEmpty { houseOutline.removeLast() } }

    func clearHouse() {
        houseOutline = []
        bedroom = nil
        houseTool = .outline
    }

    func removeBedroom() { bedroom = nil }

    func setHouseActivity(_ level: Int) {
        houseActivityLevel = min(HouseArea.activityRange.upperBound, max(HouseArea.activityRange.lowerBound, level))
    }

    static let maxHouseCorners = 64
    static let maxHouseSpanMeters = 200.0

    /// At least 3 corners, no more than `maxHouseCorners`, and no two corners more than
    /// `maxHouseSpanMeters` apart (a house, not a block).
    var houseOutlineIsValid: Bool { houseOutline.count >= 3 && !houseOutlineIsTooBig }

    /// True when the outline has too many corners or spans more than `maxHouseSpanMeters`.
    var houseOutlineIsTooBig: Bool {
        guard houseOutline.count <= Self.maxHouseCorners else { return true }
        for (i, a) in houseOutline.enumerated() {
            for b in houseOutline[(i + 1)...] where AmbientGeometry.meters(from: a, to: b) > Self.maxHouseSpanMeters {
                return true
            }
        }
        return false
    }

    /// True when a bedroom is set, the outline is complete, and the bedroom is outside it.
    var bedroomIsOutside: Bool {
        guard let bedroom, houseOutlineIsValid else { return false }
        return !AmbientGeometry.contains(bedroom, in: houseOutline)
    }

    var houseArea: HouseArea? {
        guard houseOutlineIsValid else { return nil }
        return HouseArea(outline: houseOutline, bedroom: bedroom, activityLevel: houseActivityLevel)
    }

    func plan(for kind: AmbientKind) -> AmbientPlan? {
        switch kind {
        case .wander: wanderStartHint == nil ? wanderArea.map(AmbientPlan.wander) : nil
        case .house: houseArea.map(AmbientPlan.house)
        }
    }

    /// Where the phone shows first (used as the "restore" anchor).
    func anchor(for kind: AmbientKind) -> MapPin? {
        switch kind {
        case .wander:
            return wanderCenter.map { MapPin(coordinate: $0, name: "Wander area") }
        case .house:
            guard !houseOutline.isEmpty else { return nil }
            let lat = houseOutline.map(\.latitude).reduce(0, +) / Double(houseOutline.count)
            let lon = houseOutline.map(\.longitude).reduce(0, +) / Double(houseOutline.count)
            return MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "House")
        }
    }

    // MARK: Persistence

    private func saveWander() {
        guard !isLoading else { return }
        let isPark = wanderStyle == .park
        let setup = WanderSetup(center: wanderCenter, radiusMeters: wanderRadius,
                                favorites: favorites, mode: wanderMode,
                                style: isPark ? .park(paths: parkPaths) : .town,
                                savedParkPaths: isPark || parkPaths.isEmpty ? nil : parkPaths,
                                parkPathIsOpen: parkPathIsOpen)
        if let data = try? JSONEncoder().encode(setup) { defaults.set(data, forKey: Key.wander) }
    }

    private func saveHouse() {
        guard !isLoading else { return }
        guard !houseOutline.isEmpty || bedroom != nil || houseActivityLevel != 3 else {
            defaults.set(nil, forKey: Key.house)
            return
        }
        // HouseArea tolerates fewer than 3 corners on disk so a half-drawn outline is kept.
        let area = HouseArea(outline: houseOutline, bedroom: bedroom, activityLevel: houseActivityLevel)
        if let data = try? JSONEncoder().encode(area) { defaults.set(data, forKey: Key.house) }
    }
}

enum AmbientGeometry {
    static func meters(from a: Coordinate, to b: Coordinate) -> Double {
        let r = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * r
        let dLon = (b.longitude - a.longitude) * r
        let h = pow(sin(dLat / 2), 2) + cos(a.latitude * r) * cos(b.latitude * r) * pow(sin(dLon / 2), 2)
        return 12_742_000 * asin(sqrt(min(1, max(0, h))))
    }

    /// Ray-casting point-in-polygon (fine at house scale).
    static func contains(_ point: Coordinate, in polygon: [Coordinate]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.latitude > point.latitude) != (b.latitude > point.latitude),
               point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude)
                   / (b.latitude - a.latitude) + a.longitude {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}
