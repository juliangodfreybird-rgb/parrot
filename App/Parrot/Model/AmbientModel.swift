import Foundation
import ParrotCore
import simd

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
    private static let parkPathSpacingMessage = "Paths must stay at least 15 m apart (except at crossings)."
    private static let parkCrossingMessage = "Too many crossings here — keep crossings at least 40 m apart."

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
            parkPathsNeedRedrawing = !ParkPathGeometry(paths: parkPaths).isValid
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

    func clearWander() {
        wanderCenter = nil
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
            wanderEditMessage = failure == .crossings ? Self.parkCrossingMessage : Self.parkPathSpacingMessage
            return false
        }
        parkPaths = candidate
        parkPathIsOpen = false
        wanderEditMessage = nil
        saveWander()
        resetWanderTool()
        return true
    }

    func finishParkPath() {
        guard canFinishParkPath else { return }
        if parkPaths.last?.count == 1 { parkPaths.removeLast() }
        parkPathIsOpen = false
        saveWander()
        resetWanderTool()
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
            wanderEditMessage = failure == .crossings ? Self.parkCrossingMessage : Self.parkPathSpacingMessage
            return false
        }

        if parkPathIsOpen {
            parkPaths[parkPaths.count - 1].append(savedPoint)
        } else {
            parkPaths.append([savedPoint])
            parkPathIsOpen = true
        }
        wanderEditMessage = nil
        if wanderCenter == nil {
            wanderCenter = savedPoint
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
        if wanderStyle == .park {
            if let parkPathWarning { return parkPathWarning }
            if playableParkPaths.isEmpty { return "Draw at least one path" }
        }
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

    /// Set by `AppModel`: false while loading a saved item would be unsafe.
    var loadAllowed: () -> Bool = { true }
    var onLoadMessage: (String?) -> Void = { _ in }
    static let maxFavorites = 50
    static let houseTooBigMessage = "This saved house is too big to load (max 200 m)."

    /// Replaces the whole Wander setup with a saved one, checked like UI edits.
    func load(_ area: WanderArea) {
        guard loadAllowed() else { onLoadMessage(RouteModel.loadBlockedMessage); return }
        onLoadMessage(nil)
        wanderCenter = area.center.isValid ? area.center : nil
        wanderRadius = Self.clampedRadius(area.radiusMeters)
        wanderMode = area.mode == .bike ? .bike : .walk
        let center = wanderCenter
        let radius = wanderRadius
        favorites = Array(area.favorites.filter { spot in
            guard spot.coordinate.isValid, let center else { return false }
            return AmbientGeometry.meters(from: center, to: spot.coordinate) <= radius
        }.prefix(Self.maxFavorites)).map(Self.sanitized)
        selectedFavoriteID = nil
        switch area.style {
        case .town:
            wanderStyle = .town
            parkPaths = []
        case let .park(paths):
            wanderStyle = .park
            parkPaths = Self.sanitizedParkPaths(paths)
        }
        parkPathIsOpen = false
        parkPathsNeedRedrawing = !ParkPathGeometry(paths: parkPaths).isValid
        resetWanderTool()
        saveWander()
    }

    /// Replaces the whole House setup with a saved one, checked like UI edits.
    func load(_ area: HouseArea) {
        guard loadAllowed() else { onLoadMessage(RouteModel.loadBlockedMessage); return }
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

private struct ParkPathGeometry {
    typealias Point = SIMD2<Double>
    enum Failure { case spacing, crossings }

    private static let spacing = 15.0
    private static let junctionSpacing = 40.0
    private static let tolerance = 1e-5
    private static let contactSquared = tolerance * tolerance
    private static let spacingSquared = (spacing - tolerance) * (spacing - tolerance)

    let projection: Projection
    let paths: [Path]

    init(paths: [[Coordinate]], fallback: Coordinate = Coordinate(latitude: 0, longitude: 0)) {
        let projection = Projection(origin: paths.first?.first ?? fallback)
        self.projection = projection
        self.paths = paths.map { Path(coordinates: $0, projection: projection) }
    }

    var isValid: Bool { failure == nil }

    /// Crossings and endpoint snaps are junctions. Junctions must be 40 m apart along every
    /// path, and paths must stay 15 m apart except within 15 m of a junction.
    var failure: Failure? {
        var along = Array(repeating: [Double](), count: paths.count)
        var junctions: [Point] = []
        var failure: Failure?

        func record(_ point: Point, _ a: Int, _ aArc: Double, _ b: Int, _ bArc: Double) {
            junctions.append(point)
            for (path, arc) in [(a, aArc), (b, bArc)] where !along[path].contains(where: { abs($0 - arc) < 0.01 }) {
                along[path].append(arc)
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
                                // End-to-end contact of collinear segments.
                                if !a.isEndpoint(i + touch.vertexA) && !b.isEndpoint(j + touch.vertexB) {
                                    failure = failure ?? .spacing
                                } else {
                                    record(touch.point, ai, a.arc(at: i, fraction: touch.fractionA),
                                           bi, b.arc(at: j, fraction: touch.fractionB))
                                }
                            }
                            continue
                        }
                        if adjacent { continue }
                        let delta = o.start - s.start
                        let t = (delta.x * v.y - delta.y * v.x) / denominator
                        let r = (delta.x * u.y - delta.y * u.x) / denominator
                        let tEps = Self.tolerance / simd_length(u), rEps = Self.tolerance / simd_length(v)
                        guard t >= -tEps, t <= 1 + tEps, r >= -rEps, r <= 1 + rEps else { continue }
                        let atStart = t <= tEps, atEnd = t >= 1 - tEps
                        let otherStart = r <= rEps, otherEnd = r >= 1 - rEps
                        let point = s.point(at: min(1, max(0, t)))
                        if (atStart || atEnd) || (otherStart || otherEnd) {
                            // A touch: allowed only as a snap of a path endpoint.
                            let sEnd = (atStart && a.isEndpoint(i)) || (atEnd && a.isEndpoint(i + 1))
                            let oEnd = (otherStart && b.isEndpoint(j)) || (otherEnd && b.isEndpoint(j + 1))
                            if !(sEnd || oEnd) { failure = failure ?? .spacing; continue }
                        }
                        record(point, ai, a.arc(at: i, fraction: min(1, max(0, t))),
                               bi, b.arc(at: j, fraction: min(1, max(0, r))))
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

        for (ai, a) in paths.enumerated() {
            for (bi, b) in paths.enumerated() where bi >= ai {
                for (i, s) in a.segments.enumerated() {
                    for (j, o) in b.segments.enumerated() {
                        if ai == bi && j < i + 1 { continue }
                        if ai == bi && j == i + 1 {
                            if s.cornerPinches(o) { return .spacing }
                            continue
                        }
                        if s.conflicts(with: o, junctions: junctions) { return .spacing }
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

        /// True when vertex `vertex` is the first or last point of the path.
        func isEndpoint(_ vertex: Int) -> Bool {
            vertex == 0 || vertex == points.count - 1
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
            -> (point: Point, vertexA: Int, vertexB: Int, fractionA: Double, fractionB: Double)? {
            for (a, p) in [start, end].enumerated() {
                for (b, q) in [other.start, other.end].enumerated()
                where simd_distance_squared(p, q) <= contactSquared {
                    return (p, a, b, Double(a), Double(b))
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

        func conflicts(with other: Segment, junctions: [Point]) -> Bool {
            guard boundsOverlap(other, margin: spacing) else { return false }
            let nearby = junctions.filter {
                distanceSquared(to: $0) <= spacing * spacing || other.distanceSquared(to: $0) <= spacing * spacing
            }.prefix(60)
            if nearby.isEmpty { return endpointDistanceSquared(to: other) < spacingSquared }

            // Compare every pair of portions unless both are inside the same
            // junction's 15 m circle.
            let circles = Array(nearby)
            let otherPortions = other.portions(in: circles)
            for (segment, mask) in portions(in: circles) {
                for (otherSegment, otherMask) in otherPortions where mask & otherMask == 0 {
                    if segment.endpointDistanceSquared(to: otherSegment) < spacingSquared { return true }
                }
            }
            return false
        }

        private func portions(in junctions: [Point]) -> [(Segment, Int)] {
            var cuts = [0.0, 1.0]
            let lengthSquared = simd_length_squared(direction)
            if lengthSquared > 0 {
                for junction in junctions {
                    let center = simd_dot(junction - start, direction) / lengthSquared
                    let remaining = spacing * spacing - simd_distance_squared(junction, point(at: center))
                    guard remaining > 0 else { continue }
                    let halfWidth = sqrt(remaining / lengthSquared)
                    for cut in [center - halfWidth, center + halfWidth] where cut > 0 && cut < 1 {
                        cuts.append(cut)
                    }
                }
            }
            cuts.sort()
            return zip(cuts, cuts.dropFirst()).compactMap { lower, upper in
                guard upper > lower else { return nil }
                let midpoint = point(at: (lower + upper) / 2)
                var circles = 0
                for (index, junction) in junctions.enumerated()
                    where simd_distance_squared(midpoint, junction) <= spacing * spacing {
                    circles |= 1 << index
                }
                return (Segment(start: point(at: lower), end: point(at: upper)), circles)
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
