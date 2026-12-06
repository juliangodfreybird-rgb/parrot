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
    private static let parkPathSpacingMessage = "Paths must stay at least 15 m apart and can't cross."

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
        parkPathsNeedRedrawing ? "Some paths are too close or cross — redraw them" : nil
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
        if let current, !current.canAppend(geometry.projection.point(savedPoint), past: existing) {
            wanderEditMessage = Self.parkPathSpacingMessage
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
    private static let spacing = 15.0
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

    var isValid: Bool {
        for (pathIndex, path) in paths.enumerated() {
            for (index, segment) in path.segments.enumerated() {
                var endpoints: [Point] = []
                if index == 0 { endpoints.append(segment.start) }
                if index == path.segments.count - 1 { endpoints.append(segment.end) }
                if !path.allows(segment, at: index, endpoints: endpoints, past: paths.prefix(pathIndex)) {
                    return false
                }
            }
        }
        return true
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

        init(coordinates: [Coordinate], projection: Projection) {
            self.coordinates = coordinates
            let points = coordinates.map(projection.point)
            self.points = points
            segments = zip(points, points.dropFirst()).map { Segment(start: $0, end: $1) }
        }

        func contains(_ point: Point) -> Bool {
            segments.contains { $0.distanceSquared(to: point) <= contactSquared }
        }

        func canAppend(_ point: Point, past paths: ArraySlice<Path>) -> Bool {
            guard let previous = points.last else { return true }
            guard simd_distance_squared(point, previous) > contactSquared else { return false }
            let segment = Segment(start: previous, end: point)
            let endpoints = segments.isEmpty ? [previous, point] : [point]
            return allows(segment, at: segments.count, endpoints: endpoints, past: paths)
        }

        func allows(_ segment: Segment, at index: Int, endpoints: [Point], past paths: ArraySlice<Path>) -> Bool {
            if index > 0, segment.hasForbiddenContact(with: segments[index - 1], allowing: [segment.start]) {
                return false
            }
            for other in segments.prefix(max(0, index - 1)) where segment.conflicts(with: other, junctions: []) {
                return false
            }
            for path in paths {
                // Only an endpoint of this path may create a junction with an earlier path.
                let junctions = endpoints.filter(path.contains)
                for other in path.segments where segment.conflicts(with: other, junctions: junctions) {
                    return false
                }
            }
            return true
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

        func hasForbiddenContact(with other: Segment, allowing contacts: [Point]) -> Bool {
            func side(of point: Point, on segment: Segment) -> Double {
                let offset = point - segment.start
                let direction = segment.direction
                return direction.x * offset.y - direction.y * offset.x
            }
            let startSide = side(of: start, on: other)
            let endSide = side(of: end, on: other)
            if startSide * endSide < 0,
               side(of: other.start, on: self) * side(of: other.end, on: self) < 0 {
                // Round-tripping a snapped coordinate can put it infinitesimally
                // past the target line. Treat that intersection as an endpoint touch.
                let intersection = point(at: startSide / (startSide - endSide))
                let crossingNearContact = contacts.contains { simd_distance_squared(intersection, $0) <= contactSquared }
                if !crossingNearContact { return true }
            }

            var touch: Point?
            for point in [start, end] where other.distanceSquared(to: point) <= contactSquared {
                if let touch, simd_distance_squared(touch, point) > contactSquared { return true }
                touch = point
            }
            for point in [other.start, other.end] where distanceSquared(to: point) <= contactSquared {
                if let touch, simd_distance_squared(touch, point) > contactSquared { return true }
                touch = point
            }
            guard let touch else { return false }
            return !contacts.contains { simd_distance_squared(touch, $0) <= contactSquared }
        }

        func conflicts(with other: Segment, junctions: [Point]) -> Bool {
            guard max(start.x, end.x) + spacing >= min(other.start.x, other.end.x),
                  max(other.start.x, other.end.x) + spacing >= min(start.x, end.x),
                  max(start.y, end.y) + spacing >= min(other.start.y, other.end.y),
                  max(other.start.y, other.end.y) + spacing >= min(start.y, end.y) else { return false }

            if hasForbiddenContact(with: other, allowing: junctions) { return true }
            if junctions.isEmpty { return endpointDistanceSquared(to: other) < spacingSquared }

            // Compare every pair of portions unless both are inside the same
            // junction's 15 m circle. Contact was checked on the full segments.
            let otherPortions = other.portions(in: junctions)
            for (segment, circles) in portions(in: junctions) {
                for (otherSegment, otherCircles) in otherPortions where circles & otherCircles == 0 {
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
