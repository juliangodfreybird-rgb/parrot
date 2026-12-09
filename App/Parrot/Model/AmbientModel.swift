import Foundation
import ParrotCore
import simd

enum AmbientKind: String, Equatable {
    case wander, house
}

/// What a click on the map does while editing Wander.
enum WanderTool: Equatable {
    case setCenter, setStartPoint, addFavorite, drawPath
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
        var startPoint: Coordinate?
    }

    static let maxParkPaths = 20
    static let maxParkPathPoints = 200

    static let presets: [(name: String, meters: Double)] = [
        ("Park", 250), ("Neighbourhood", 1_000), ("Town", 5_000),
    ]

    private let defaults: UserDefaults
    private var isLoading = true

    // MARK: Wander

    var wanderCenter: Coordinate? { didSet { wanderBoundsChanged() } }
    var wanderRadius: Double = 500 { didSet { wanderBoundsChanged() } }
    private(set) var wanderStartPoint: Coordinate?
    static let wanderStartAllowanceMeters = 805.0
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
    private var parkPathsNeedRedrawing = false
    var parkPathWarning: String? {
        parkPathsNeedRedrawing ? "Some paths are too close or have crossings too near each other — redraw them" : nil
    }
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

    let townCache: TownCache?

    var townDownloadArea: WanderArea? { wanderStyle == .town ? wanderArea : nil }

    init(defaults: UserDefaults = .standard, townCache: TownCache? = nil) {
        self.townCache = townCache
        self.defaults = defaults
        if let data = defaults.object(forKey: Key.wander) as? Data,
           let setup = ParrotLog.optional(.ambient, "AmbientModel.init", operation: { try JSONDecoder().decode(WanderSetup.self, from: data) }) {
            wanderCenter = setup.center.flatMap { $0.isValid ? $0 : nil }
            wanderRadius = Self.clampedRadius(setup.radiusMeters)
            wanderStartPoint = validWanderStartPoint(setup.startPoint)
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
            parkPathsNeedRedrawing = !ParkPathGeometry(paths: parkPaths).isValid
            resetWanderTool()
        }
        if let data = (defaults.object(forKey: Key.house) as? Data),
           let area = ParrotLog.optional(.ambient, "AmbientModel.init", operation: { try JSONDecoder().decode(HouseArea.self, from: data) }) {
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

    var isPlacingWanderCenter: Bool {
        wanderStyle != .park && wanderTool == .setCenter
    }

    var isPlacingWanderStartPoint: Bool {
        wanderStyle == .town && wanderTool == .setStartPoint
    }

    func clearWanderStartPoint() {
        wanderStartPoint = nil
        if isPlacingWanderStartPoint { resetWanderTool() }
        saveWander()
    }

    private func validWanderStartPoint(_ point: Coordinate?) -> Coordinate? {
        guard let point, point.isValid, let wanderCenter,
              AmbientGeometry.meters(from: wanderCenter, to: point) <= wanderRadius + Self.wanderStartAllowanceMeters
        else { return nil }
        return point
    }

    private func wanderBoundsChanged() {
        if wanderStartPoint != nil, validWanderStartPoint(wanderStartPoint) == nil {
            wanderStartPoint = nil
        }
        if wanderCenter == nil, isPlacingWanderStartPoint { resetWanderTool() }
        saveWander()
    }

    /// Edits Wander and returns the regular dropped pin, if the map should show one.
    @discardableResult
    func wanderMapTap(at coordinate: Coordinate) -> MapPin? {
        guard coordinate.isValid else { return nil }
        let pin = MapPin(coordinate: coordinate, name: "Dropped pin")
        let placesWithoutPin = isPlacingWanderCenter || isPlacingWanderStartPoint
        wanderClick(pin)
        return placesWithoutPin ? nil : pin
    }

    /// Handles a map click or search result while editing Wander.
    @discardableResult
    func wanderClick(_ pin: MapPin) -> Bool {
        guard pin.coordinate.isValid else { return false }
        switch wanderTool {
        case .setCenter:
            guard isPlacingWanderCenter else { return false }
            wanderCenter = pin.coordinate
        case .setStartPoint:
            guard isPlacingWanderStartPoint else { return false }
            guard let point = validWanderStartPoint(pin.coordinate) else {
                wanderEditMessage = "Start point must be within half a mile of the wander area"
                return false
            }
            wanderStartPoint = point
            wanderEditMessage = nil
            saveWander()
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
        if wanderStyle == .park {
            let geometry = ParkPathGeometry(paths: playableParkPaths)
            guard geometry.snapped(coordinate, to: geometry.paths[...]) != nil else {
                wanderEditMessage = "Place favourites near a drawn path."
                return false
            }
        } else {
            guard let wanderCenter else {
                wanderEditMessage = "Set the middle of the area first."
                return false
            }
            guard AmbientGeometry.meters(from: wanderCenter, to: coordinate) <= wanderRadius else {
                wanderEditMessage = "Favourites must be inside the circle."
                return false
            }
        }
        guard favorites.count < Self.maxFavorites else {
            wanderEditMessage = "You can add up to \(Self.maxFavorites) favourites."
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

    var canClearWander: Bool {
        wanderStyle == .park ? !parkPaths.isEmpty || !favorites.isEmpty : wanderCenter != nil
    }

    func clearWander() {
        if wanderStyle == .town { wanderCenter = nil }
        favorites = []
        selectedFavoriteID = nil
        clearParkPaths()
        resetWanderTool()
    }

    var canFinishParkPath: Bool {
        parkPathIsOpen
    }

    private static let minimumLoopLength = 60.0
    private static let loopTooSmallMessage = "Make the loop a bit bigger before closing it."

    /// The open path has enough points and length to close back onto its own start.
    var canCloseParkLoop: Bool {
        guard parkPathIsOpen, let path = parkPaths.last, path.count >= 3, path.first != path.last else { return false }
        return ParkPathGeometry(paths: [path]).paths[0].length >= Self.minimumLoopLength
    }

    func closeParkLoop() {
        guard let first = parkPaths.last?.first, canCloseParkLoop else { return }
        _ = closeParkLoop(at: first)
    }

    private func closeParkLoop(at first: Coordinate) -> Bool {
        var candidate = parkPaths
        candidate[candidate.count - 1].append(first)
        if let failure = ParkPathGeometry(paths: candidate).failure {
            wanderEditMessage = failure.message
            return false
        }
        parkPaths = Self.roundingLastParkPath(in: candidate)
        parkPathIsOpen = false
        wanderEditMessage = nil
        saveWander()
        resetWanderTool()
        return true
    }

    func finishParkPath() {
        guard canFinishParkPath else { return }
        if parkPaths.last?.count == 1 {
            parkPaths.removeLast()
        } else {
            parkPaths = Self.roundingLastParkPath(in: parkPaths)
        }
        parkPathIsOpen = false
        saveWander()
        resetWanderTool()
    }

    private static func roundingLastParkPath(in paths: [[Coordinate]]) -> [[Coordinate]] {
        guard let last = paths.last, last.count >= 3, last.count < maxParkPathPoints else { return paths }
        let geometry = ParkPathGeometry(paths: paths)
        var junctions: [ParkPathGeometry.Junction] = []
        guard geometry.validate(junctions: &junctions) == nil else { return paths }

        var candidate = paths
        var rounded = last
        for index in (1..<(last.count - 1)).reversed() {
            guard rounded.count < maxParkPathPoints else { break }
            let points = geometry.paths[paths.count - 1].points
            let corner = points[index]
            let incoming = points[index - 1] - corner, outgoing = points[index + 1] - corner
            let before = simd_length(incoming), after = simd_length(outgoing)
            let trim = min(5, before / 5, after / 5)
            guard trim >= 1 else { continue }
            let a = incoming / before, b = outgoing / after
            // Skip straight vertices and leave tight bends to the original geometry.
            let alignment = simd_dot(a, b)
            guard alignment > -0.985, alignment < 0.7071 else { continue }

            candidate[candidate.count - 1] = rounded
            candidate[candidate.count - 1].replaceSubrange(index...index, with: [
                geometry.projection.coordinate(corner + trim * a),
                geometry.projection.coordinate(corner + trim * b),
            ])
            var updated: [ParkPathGeometry.Junction] = []
            let revised = ParkPathGeometry(paths: candidate)
            guard revised.validate(junctions: &updated) == nil, updated.count == junctions.count,
                  junctions.allSatisfy({ old in
                      updated.contains { new in
                          simd_distance_squared(old.point, new.point) <= ParkPathGeometry.contactSquared
                              && old.branches.count == new.branches.count
                      }
                  }) else { continue }
            rounded = candidate[candidate.count - 1]
        }
        return Array(paths.dropLast()) + [rounded]
    }

    func undoParkPoint() {
        guard let index = parkPaths.indices.last else { return }
        parkPaths[index].removeLast()
        parkPathIsOpen = !parkPaths[index].isEmpty
        if !parkPathIsOpen { parkPaths.removeLast() }
        if parkPathsNeedRedrawing {
            parkPathsNeedRedrawing = !ParkPathGeometry(paths: parkPaths).isValid
        }
        wanderEditMessage = nil
        saveWander()
    }

    func clearParkPaths() {
        parkPaths = []
        parkPathIsOpen = false
        parkPathsNeedRedrawing = false
        wanderEditMessage = nil
        saveWander()
    }

    private func addParkPoint(_ coordinate: Coordinate) -> Bool {
        if parkPathIsOpen, let path = parkPaths.last, path.count >= 3, let first = path.first, path.last != first,
           ParkPathGeometry(paths: [path]).isWithinSpacing(coordinate, of: first) {
            guard canCloseParkLoop else {
                wanderEditMessage = Self.loopTooSmallMessage
                return false
            }
            return closeParkLoop(at: first)
        }
        if parkPathIsOpen && parkPaths.last?.count == Self.maxParkPathPoints {
            wanderEditMessage = "This path has \(Self.maxParkPathPoints) points. Finish it to start another."
            return false
        }
        if !parkPathIsOpen && parkPaths.count >= Self.maxParkPaths {
            wanderEditMessage = "You can draw up to \(Self.maxParkPaths) paths."
            return false
        }

        let geometry = ParkPathGeometry(paths: parkPaths, fallback: coordinate)
        let existing = parkPathIsOpen ? geometry.paths.dropLast() : geometry.paths[...]
        let current = parkPathIsOpen ? geometry.paths.last : nil
        if let current, current.points.count >= 2, let end = current.points.last,
           ParkPathGeometry.isOnPath(end, in: existing) {
            wanderEditMessage = "Finish this path at the junction or undo the last point."
            return false
        }

        let savedPoint = geometry.snapped(coordinate, to: existing) ?? coordinate
        var candidate = parkPaths
        if parkPathIsOpen {
            guard let last = candidate.last, last.last != savedPoint else { return false }
            candidate[candidate.count - 1].append(savedPoint)
        } else {
            candidate.append([savedPoint])
        }
        if let failure = ParkPathGeometry(paths: candidate).failure {
            wanderEditMessage = failure.message
            return false
        }

        if parkPathIsOpen {
            parkPaths[parkPaths.count - 1].append(savedPoint)
        } else {
            parkPaths.append([savedPoint])
            parkPathIsOpen = true
        }
        wanderEditMessage = nil
        saveWander()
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
        if wanderStyle == .park {
            if let parkPathWarning { return parkPathWarning }
            return wanderArea == nil ? "Draw at least one path" : nil
        }
        if wanderCenter == nil { return "Click the map to set the middle of the area first." }
        return nil
    }

    var canAddWanderFavorite: Bool {
        wanderStyle == .park ? wanderStartHint == nil : wanderCenter != nil
    }

    func isOutsideWander(_ spot: FavoriteSpot) -> Bool {
        if wanderStyle == .park {
            let geometry = ParkPathGeometry(paths: playableParkPaths)
            return geometry.snapped(spot.coordinate, to: geometry.paths[...]) == nil
        }
        guard let wanderCenter else { return false }
        return AmbientGeometry.meters(from: wanderCenter, to: spot.coordinate) > wanderRadius
    }

    var wanderArea: WanderArea? {
        let namedFavorites = favorites.map { spot in
            var spot = spot
            if spot.name?.trimmingCharacters(in: .whitespaces).isEmpty == true { spot.name = nil }
            return spot
        }
        if wanderStyle == .park {
            return WanderArea(parkPaths: playableParkPaths, favorites: namedFavorites, mode: wanderMode)
        }
        guard let wanderCenter else { return nil }
        return WanderArea(center: wanderCenter, radiusMeters: wanderRadius, favorites: namedFavorites,
                          mode: wanderMode, style: .town, startPoint: wanderStartPoint)
    }

    /// Set by `AppModel`: false while loading a saved item would be unsafe.
    var loadAllowed: () -> Bool = { true }
    var onLoadMessage: (String?) -> Void = { _ in }
    static let maxFavorites = 50
    static let houseTooBigMessage = "This saved house is too big to load (max 200 m)."

    /// Replaces the whole Wander setup with a saved one, checked like UI edits.
    func load(_ area: WanderArea, persist: Bool = true) {
        guard loadAllowed() else { onLoadMessage(SavedLoad.blockedMessage); return }
        let wasLoading = isLoading
        isLoading = wasLoading || !persist
        defer { isLoading = wasLoading }
        onLoadMessage(nil)
        wanderMode = area.mode == .bike ? .bike : .walk
        selectedFavoriteID = nil
        wanderStartPoint = nil
        switch area.style {
        case .town:
            let center = area.center.isValid ? area.center : nil
            let radius = Self.clampedRadius(area.radiusMeters)
            wanderCenter = center
            wanderRadius = radius
            wanderStartPoint = validWanderStartPoint(area.startPoint)
            favorites = Array(area.favorites.filter { spot in
                guard spot.coordinate.isValid, let center else { return false }
                return AmbientGeometry.meters(from: center, to: spot.coordinate) <= radius
            }.prefix(Self.maxFavorites)).map(Self.sanitized)
            wanderStyle = .town
            parkPaths = []
        case let .park(paths):
            wanderStyle = .park
            parkPaths = Self.sanitizedParkPaths(paths)
            favorites = Array(area.favorites.filter { $0.coordinate.isValid }.prefix(Self.maxFavorites))
                .map(Self.sanitized)
        }
        parkPathIsOpen = false
        parkPathsNeedRedrawing = !ParkPathGeometry(paths: parkPaths).isValid
        resetWanderTool()
        saveWander()
    }

    /// Replaces the whole House setup with a saved one, checked like UI edits.
    func load(_ area: HouseArea, persist: Bool = true) {
        guard loadAllowed() else { onLoadMessage(SavedLoad.blockedMessage); return }
        var outline = area.outline.filter(\.isValid)
        guard outline.count >= 3 else {
            onLoadMessage("This saved house needs at least 3 corners.")
            return
        }
        outline = Array(outline.prefix(Self.maxHouseCorners))
        let tooBig = outline.enumerated().contains { i, a in
            outline[(i + 1)...].contains { AmbientGeometry.meters(from: a, to: $0) > Self.maxHouseSpanMeters }
        }
        guard !tooBig else { onLoadMessage(Self.houseTooBigMessage); return }
        let wasLoading = isLoading
        isLoading = wasLoading || !persist
        defer { isLoading = wasLoading }
        onLoadMessage(nil)
        houseOutline = outline
        bedroom = area.bedroom.flatMap { $0.isValid && AmbientGeometry.contains($0, in: outline) ? $0 : nil }
        houseActivityLevel = min(HouseArea.activityRange.upperBound,
                                 max(HouseArea.activityRange.lowerBound, area.activityLevel))
        houseTool = .outline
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
            let start = wanderStyle == .park ? wanderArea?.center : (wanderStartPoint ?? wanderCenter)
            return start.map { MapPin(coordinate: $0, name: "Wander area") }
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
                                parkPathIsOpen: parkPathIsOpen, startPoint: wanderStartPoint)
        if let data = ParrotLog.optional(.ambient, "Encode Wander settings", operation: { try JSONEncoder().encode(setup) }) {
            defaults.set(data, forKey: Key.wander)
            ParrotLog.write(.settings, "Wander style=\(wanderStyle) mode=\(wanderMode) radiusMeters=\(wanderRadius) favorites=\(favorites.count) paths=\(parkPaths.count) hasStart=\(wanderStartPoint != nil)", level: .debug)
        }
    }

    private func saveHouse() {
        guard !isLoading else { return }
        guard !houseOutline.isEmpty || bedroom != nil || houseActivityLevel != 3 else {
            defaults.set(nil, forKey: Key.house)
            return
        }
        // HouseArea tolerates fewer than 3 corners on disk so a half-drawn outline is kept.
        let area = HouseArea(outline: houseOutline, bedroom: bedroom, activityLevel: houseActivityLevel)
        if let data = ParrotLog.optional(.ambient, "Encode House settings", operation: { try JSONEncoder().encode(area) }) {
            defaults.set(data, forKey: Key.house)
            ParrotLog.write(.settings, "House activityLevel=\(houseActivityLevel) corners=\(houseOutline.count) hasBedroom=\(bedroom != nil)", level: .debug)
        }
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

private struct ParkPathGeometry {
    typealias Point = SIMD2<Double>
    enum Failure {
        case spacing, crossings, angle

        var message: String {
            switch self {
            case .spacing: "Paths must stay at least 15 m apart (except at crossings)."
            case .crossings: "Too many crossings here — keep crossings at least 40 m apart."
            case .angle: "Cross at a wider angle — paths must meet at more than 40 degrees."
            }
        }
    }

    struct Junction {
        struct Branch: Hashable {
            let path: Int
            let segment: Int
            let forward: Bool
        }

        let point: Point
        var visits: [Int: [Double]] = [:]
        var branches: [Branch: Point] = [:]
    }

    private static let spacing = 15.0
    private static let junctionSpacing = 40.0
    private static let tolerance = 1e-5
    static let contactSquared = tolerance * tolerance
    // At 40 degrees an arm is 15 m from the other arm after about 23.3 m.
    private static let minimumAngle = 40.0 * .pi / 180
    private static let junctionClearance = spacing / sin(minimumAngle)
    private static let spacingSquared = (spacing - tolerance) * (spacing - tolerance)

    let projection: Projection
    let paths: [Path]

    init(paths: [[Coordinate]], fallback: Coordinate = Coordinate(latitude: 0, longitude: 0)) {
        let projection = Projection(origin: paths.first?.first ?? fallback)
        self.projection = projection
        self.paths = paths.map { Path(coordinates: $0, projection: projection) }
    }

    var isValid: Bool { failure == nil }

    var failure: Failure? {
        var junctions: [Junction] = []
        return validate(junctions: &junctions)
    }

    func validate(junctions: inout [Junction]) -> Failure? {
        var along = Array(repeating: [Double](), count: paths.count)
        var failure: Failure?

        func record(_ point: Point, _ a: Int, _ i: Int, _ t: Double, _ b: Int, _ j: Int, _ r: Double) {
            let index = junctions.firstIndex { simd_distance_squared($0.point, point) <= Self.contactSquared }
                ?? junctions.count
            if index == junctions.count { junctions.append(Junction(point: point)) }
            for (path, segment, fraction) in [(a, i, t), (b, j, r)] {
                let leg = paths[path].segments[segment]
                let arc = paths[path].arc(at: segment, fraction: fraction)
                if !junctions[index].visits[path, default: []].contains(where: { abs($0 - arc) < Self.tolerance }) {
                    junctions[index].visits[path, default: []].append(arc)
                    along[path].append(arc)
                }
                for (forward, vector) in [(true, leg.end - point), (false, leg.start - point)] {
                    let length = simd_length(vector)
                    if length > Self.tolerance {
                        junctions[index].branches[.init(path: path, segment: segment, forward: forward)] = vector / length
                    }
                }
            }
        }

        for (ai, a) in paths.enumerated() {
            for (bi, b) in paths.enumerated() where bi >= ai {
                for (i, s) in a.segments.enumerated() {
                    for (j, o) in b.segments.enumerated() {
                        if ai == bi && j <= i { continue }
                        guard s.boundsOverlap(o, margin: Self.tolerance) else { continue }
                        let u = s.end - s.start, v = o.end - o.start
                        let denominator = u.x * v.y - u.y * v.x
                        let lengths = simd_length(u) * simd_length(v)
                        guard lengths > 0 else { continue }
                        let adjacent = ai == bi && j == i + 1
                        if abs(denominator) <= 1e-9 * lengths {
                            if adjacent {
                                if simd_dot(u, v) < 0 { failure = failure ?? .spacing }
                            } else if s.overlaps(o) {
                                failure = failure ?? .spacing
                            } else if let touch = s.touch(o) {
                                record(touch.point, ai, i, touch.fractionA, bi, j, touch.fractionB)
                            }
                            continue
                        }
                        if adjacent { continue }
                        let delta = o.start - s.start
                        let t = (delta.x * v.y - delta.y * v.x) / denominator
                        let r = (delta.x * u.y - delta.y * u.x) / denominator
                        let tEps = Self.tolerance / simd_length(u), rEps = Self.tolerance / simd_length(v)
                        guard t >= -tEps, t <= 1 + tEps, r >= -rEps, r <= 1 + rEps else { continue }
                        let point = s.point(at: min(1, max(0, t)))
                        record(point, ai, i, min(1, max(0, t)), bi, j, min(1, max(0, r)))
                    }
                }
            }
        }

        for arcs in along where arcs.count > 1 {
            let sorted = arcs.sorted()
            for (previous, next) in zip(sorted, sorted.dropFirst()) where next - previous < Self.junctionSpacing - 1e-6 {
                return .crossings
            }
        }
        if let failure { return failure }
        let maximumAlignment = cos(Self.minimumAngle + 1e-8)
        for junction in junctions {
            let branches = Array(junction.branches.values)
            for (index, branch) in branches.enumerated() {
                if branches.dropFirst(index + 1).contains(where: { simd_dot(branch, $0) >= maximumAlignment }) {
                    return .angle
                }
            }
        }

        for (ai, a) in paths.enumerated() {
            for (bi, b) in paths.enumerated() where bi >= ai {
                for (i, s) in a.segments.enumerated() {
                    for (j, o) in b.segments.enumerated() {
                        if ai == bi && j <= i { continue }
                        if ai == bi && j == i + 1 {
                            if s.cornerPinches(o) { return .spacing }
                            continue
                        }
                        guard s.boundsOverlap(o, margin: Self.spacing) else { continue }
                        // A small chamfer creates two local corners. Treat the outer legs
                        // like adjacent segments at their original bend for self-spacing.
                        if ai == bi && j == i + 2, let pinch = s.chamferPinches(o) {
                            if pinch { return .spacing }
                            continue
                        }
                        let aArc = a.arc(at: i, fraction: 0), bArc = b.arc(at: j, fraction: 0)
                        let aEnd = a.arc(at: i, fraction: 1), bEnd = b.arc(at: j, fraction: 1)
                        let nearby = junctions.enumerated().compactMap { index, junction -> (Int, [Double], [Double])? in
                            let aVisits = (junction.visits[ai] ?? []).filter {
                                $0 >= aArc - Self.junctionClearance && $0 <= aEnd + Self.junctionClearance
                            }
                            let bVisits = (junction.visits[bi] ?? []).filter {
                                $0 >= bArc - Self.junctionClearance && $0 <= bEnd + Self.junctionClearance
                            }
                            return aVisits.isEmpty || bVisits.isEmpty ? nil : (index, aVisits, bVisits)
                        }
                        let aVisits = nearby.flatMap { index, visits, _ in visits.map { (index, $0 - aArc) } }
                        let bVisits = nearby.flatMap { index, _, visits in visits.map { (index, $0 - bArc) } }
                        if s.conflicts(with: o, visits: aVisits, otherVisits: bVisits) { return .spacing }
                    }
                }
            }
        }
        return nil
    }

    func isWithinSpacing(_ coordinate: Coordinate, of other: Coordinate) -> Bool {
        simd_distance_squared(projection.point(coordinate), projection.point(other)) <= Self.spacing * Self.spacing
    }

    func snapped(_ coordinate: Coordinate, to paths: ArraySlice<Path>) -> Coordinate? {
        let point = projection.point(coordinate)
        var nearest: Coordinate?
        var best = Self.spacing * Self.spacing
        for path in paths {
            for (index, segment) in path.segments.enumerated() {
                let fraction = segment.closestFraction(to: point)
                let projected = segment.point(at: fraction)
                let distance = simd_distance_squared(point, projected)
                guard distance <= best, nearest == nil || distance < best else { continue }
                best = distance
                switch fraction {
                case 0: nearest = path.coordinates[index]
                case 1: nearest = path.coordinates[index + 1]
                default: nearest = projection.coordinate(projected)
                }
            }
        }
        return nearest
    }

    static func isOnPath(_ point: Point, in paths: ArraySlice<Path>) -> Bool {
        paths.contains { $0.contains(point) }
    }

    struct Path {
        let coordinates: [Coordinate]
        let points: [Point]
        let segments: [Segment]
        private let cumulative: [Double]
        let length: Double

        init(coordinates: [Coordinate], projection: Projection) {
            self.coordinates = coordinates
            let points = coordinates.map(projection.point)
            self.points = points
            segments = zip(points, points.dropFirst()).map { Segment(start: $0, end: $1) }
            var total = 0.0
            var offsets: [Double] = []
            for segment in segments {
                offsets.append(total)
                total += simd_length(segment.end - segment.start)
            }
            cumulative = offsets
            length = total
        }

        func contains(_ point: Point) -> Bool {
            segments.contains { $0.distanceSquared(to: point) <= contactSquared }
        }

        /// Distance along the path to a point on segment `index`.
        func arc(at index: Int, fraction: Double) -> Double {
            cumulative[index] + fraction * simd_length(segments[index].end - segments[index].start)
        }
    }

    struct Segment {
        let start: Point
        let end: Point
        private var direction: Point { end - start }

        func point(at fraction: Double) -> Point {
            if fraction == 1 { return end }
            return start + fraction * direction
        }

        func closestFraction(to point: Point) -> Double {
            let lengthSquared = simd_length_squared(direction)
            guard lengthSquared > 0 else { return 0 }
            return min(1, max(0, simd_dot(point - start, direction) / lengthSquared))
        }

        func distanceSquared(to point: Point) -> Double {
            simd_distance_squared(point, self.point(at: closestFraction(to: point)))
        }

        private func endpointDistanceSquared(to other: Segment) -> Double {
            min(distanceSquared(to: other.start), distanceSquared(to: other.end),
                other.distanceSquared(to: start), other.distanceSquared(to: end))
        }

        func boundsOverlap(_ other: Segment, margin: Double) -> Bool {
            max(start.x, end.x) + margin >= min(other.start.x, other.end.x)
                && max(other.start.x, other.end.x) + margin >= min(start.x, end.x)
                && max(start.y, end.y) + margin >= min(other.start.y, other.end.y)
                && max(other.start.y, other.end.y) + margin >= min(start.y, end.y)
        }

        /// Collinear segments that share more than a single point.
        func overlaps(_ other: Segment) -> Bool {
            let length = simd_length(direction)
            guard length > 0 else { return false }
            let unit = direction / length
            let offsets = [other.start, other.end].map { simd_dot($0 - start, unit) }
            let perpendicular = [other.start, other.end].map { abs((($0 - start).x * unit.y) - (($0 - start).y * unit.x)) }
            guard perpendicular.allSatisfy({ $0 <= tolerance }) else { return false }
            return min(length, offsets.max() ?? 0) - max(0, offsets.min() ?? 0) > tolerance
        }

        /// A shared end vertex of two collinear, non-overlapping segments.
        func touch(_ other: Segment)
            -> (point: Point, fractionA: Double, fractionB: Double)? {
            for (a, p) in [start, end].enumerated() {
                for (b, q) in [other.start, other.end].enumerated()
                where simd_distance_squared(p, q) <= contactSquared {
                    return (p, Double(a), Double(b))
                }
            }
            return nil
        }

        /// Adjacent segments (this one ending where `next` starts) share a vertex that acts
        /// like a junction: nothing is checked within 15 m of it. Beyond that the legs must not
        /// fold back on each other, so the remaining parts must stay at least half the usual
        /// spacing apart (a 45 degree corner opens to ~11.5 m at 15 m out; a hairpin does not).
        func cornerPinches(_ next: Segment) -> Bool {
            let length = simd_length(direction), nextLength = simd_length(next.direction)
            guard length > spacing, nextLength > spacing else { return false }
            let near = Segment(start: start, end: point(at: 1 - spacing / length))
            let far = Segment(start: next.point(at: spacing / nextLength), end: next.end)
            let limit = spacing / 2 - tolerance
            return near.endpointDistanceSquared(to: far) < limit * limit
        }

        func chamferPinches(_ next: Segment) -> Bool? {
            guard simd_distance_squared(end, next.start) <= 100.001 else { return nil }
            let u = simd_normalize(direction), v = simd_normalize(next.direction)
            let alignment = simd_dot(u, v)
            guard alignment > -0.7071, alignment < 0.985 else { return nil }
            let delta = next.start - end
            let denominator = u.x * v.y - u.y * v.x
            let before = (delta.x * v.y - delta.y * v.x) / denominator
            let after = (u.x * delta.y - u.y * delta.x) / denominator
            guard before > 0, before <= 5 + tolerance, after > 0, after <= 5 + tolerance else { return nil }
            let corner = end + before * u
            return Segment(start: start, end: corner).cornerPinches(Segment(start: corner, end: next.end))
        }

        func conflicts(with other: Segment, visits: [(Int, Double)], otherVisits: [(Int, Double)]) -> Bool {
            if visits.isEmpty { return endpointDistanceSquared(to: other) < spacingSquared }

            // Exempt portions only when both are on an approach to the same junction.
            let otherPortions = other.portions(near: otherVisits)
            for (segment, junctions) in portions(near: visits) {
                for (otherSegment, otherJunctions) in otherPortions where junctions.isDisjoint(with: otherJunctions) {
                    if segment.endpointDistanceSquared(to: otherSegment) < spacingSquared { return true }
                }
            }
            return false
        }

        private func portions(near visits: [(Int, Double)]) -> [(Segment, Set<Int>)] {
            let length = simd_length(direction)
            guard length > 0 else { return [(self, [])] }
            var cuts = [0.0, length]
            for (_, arc) in visits {
                for cut in [arc - junctionClearance, arc + junctionClearance] where cut > 0 && cut < length {
                    cuts.append(cut)
                }
            }
            cuts.sort()
            return zip(cuts, cuts.dropFirst()).compactMap { lower, upper in
                guard upper > lower else { return nil }
                let midpoint = (lower + upper) / 2
                let junctions = Set(visits.compactMap { index, arc in
                    abs(midpoint - arc) <= junctionClearance ? index : nil
                })
                return (Segment(start: point(at: lower / length), end: point(at: upper / length)), junctions)
            }
        }
    }

    /// A local east/north metre plane, anchored consistently while paths are edited and reloaded.
    struct Projection {
        let origin: Coordinate

        private let radians = Double.pi / 180
        private let earthRadius = 6_371_000.0

        func point(_ coordinate: Coordinate) -> Point {
            let latitude = origin.latitude * radians
            let targetLatitude = coordinate.latitude * radians
            let delta = (coordinate.longitude - origin.longitude) * radians
            let bearing = atan2(sin(delta) * cos(targetLatitude),
                                cos(latitude) * sin(targetLatitude) - sin(latitude) * cos(targetLatitude) * cos(delta))
            let distance = AmbientGeometry.meters(from: origin, to: coordinate)
            return Point(distance * sin(bearing), distance * cos(bearing))
        }

        func coordinate(_ point: Point) -> Coordinate {
            let distance = simd_length(point)
            guard distance > 0 else { return origin }
            let latitude = origin.latitude * radians
            let angle = distance / earthRadius
            let north = point.y / distance * sin(angle)
            let east = point.x / distance * sin(angle)
            let up = cos(angle)
            let horizontal = up * cos(latitude) - north * sin(latitude)
            let longitude = origin.longitude + atan2(east, horizontal) / radians
            return Coordinate(latitude: atan2(up * sin(latitude) + north * cos(latitude), hypot(horizontal, east))
                              / radians,
                              longitude: (longitude + 540).truncatingRemainder(dividingBy: 360) - 180)
        }
    }
}
