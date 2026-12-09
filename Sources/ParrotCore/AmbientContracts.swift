// AmbientContracts.swift: "someone hanging around" modes — Wander and House.
//
//   App (SwiftUI)  ──uses──▶  RoutePlaying.startAmbient(...)  (same player, same
//                             phone-safety machinery as routes: fence, binding,
//                             single in-flight write, signal lag)
//
// Implemented in Sources/ParrotCore/Ambient/ plus RoutePlayer. Changing this file
// is an architecture decision: coordinate it.

import Foundation

/// A place inside a Wander area where the person likes to linger.
public struct FavoriteSpot: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var coordinate: Coordinate
    /// Optional label shown on the map and in status text ("Café").
    public var name: String?
    /// How strongly the person is drawn here, 1 (a little) ... 5 (a lot).
    public var weight: Int

    public init(id: UUID = UUID(), coordinate: Coordinate, name: String? = nil, weight: Int = 3) {
        self.id = id
        self.coordinate = coordinate
        self.name = name
        self.weight = weight
    }
}

/// Wander: walk or bike along streets in a circle or along drawn park paths.
public struct WanderArea: Codable, Sendable, Equatable {
    /// Town's circle center. Park uses its paths to determine where to start.
    public var center: Coordinate
    /// Town's radius, 50 m ... 10 km.
    public var radiusMeters: Double
    /// Optional Town departure point. Park starts on its drawing.
    public var startPoint: Coordinate?
    public var favorites: [FavoriteSpot]
    /// `.walk` or `.bike` only (Wander never drives).
    public var mode: TravelMode
    /// Town = explore the streets inside the circle; Park = follow paths the user drew.
    public var style: WanderStyle

    public static let radiusRange: ClosedRange<Double> = 50...10_000

    public init(center: Coordinate, radiusMeters: Double, favorites: [FavoriteSpot] = [],
                mode: TravelMode = .walk, style: WanderStyle = .town, startPoint: Coordinate? = nil) {
        self.center = center
        self.radiusMeters = radiusMeters
        self.favorites = favorites
        self.mode = mode
        self.style = style
        self.startPoint = startPoint
    }

    public init?(parkPaths: [[Coordinate]], favorites: [FavoriteSpot] = [], mode: TravelMode = .walk) {
        guard let start = ParkStreetGraph.startPoint(in: parkPaths) else { return nil }
        // Populate the existing saved-area fields for compatibility with older versions.
        self.init(center: start, radiusMeters: Self.radiusRange.lowerBound,
                  favorites: favorites, mode: mode, style: .park(paths: parkPaths))
    }

    private enum CodingKeys: String, CodingKey { case center, radiusMeters, favorites, mode, style, startPoint }

    // Tolerant decoding so Wander setups saved before `style` existed still load.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        center = try c.decode(Coordinate.self, forKey: .center)
        radiusMeters = try c.decode(Double.self, forKey: .radiusMeters)
        favorites = try c.decodeIfPresent([FavoriteSpot].self, forKey: .favorites) ?? []
        mode = try c.decodeIfPresent(TravelMode.self, forKey: .mode) ?? .walk
        style = try c.decodeIfPresent(WanderStyle.self, forKey: .style) ?? .town
        startPoint = try c.decodeIfPresent(Coordinate.self, forKey: .startPoint)
    }
}

public enum WanderStyle: Codable, Sendable, Equatable {
    /// Walks town streets between errands and places to rest.
    case town
    /// The user drew one or more paths (e.g. park trails). The person walks only
    /// along them, choosing directions at junctions/ends, and returns to favourite
    /// spots placed on the paths. Paths whose ends are within ~10 m are joined.
    case park(paths: [[Coordinate]])
}

/// House: someone at home, moving slowly and somewhat randomly inside an outline.
public struct HouseArea: Codable, Sendable, Equatable {
    /// Outline corners in order (at least 3). The person never leaves it.
    public var outline: [Coordinate]
    /// Optional bedroom: at night (about 23:00–07:00 local time at the house)
    /// the person stays here.
    public var bedroom: Coordinate?
    /// How lively the person is during the day, 1 (very calm, phone mostly left
    /// on a table) ... 5 (very active, up and about). Night is always near-still.
    public var activityLevel: Int

    public static let activityRange: ClosedRange<Int> = 1...5

    public init(outline: [Coordinate], bedroom: Coordinate? = nil, activityLevel: Int = 3) {
        self.outline = outline
        self.bedroom = bedroom
        self.activityLevel = activityLevel
    }

    private enum CodingKeys: String, CodingKey { case outline, bedroom, activityLevel }

    // Tolerant decoding so House setups saved before activityLevel existed still load.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outline = try c.decode([Coordinate].self, forKey: .outline)
        bedroom = try c.decodeIfPresent(Coordinate.self, forKey: .bedroom)
        activityLevel = try c.decodeIfPresent(Int.self, forKey: .activityLevel) ?? 3
    }
}

public enum AmbientPlan: Codable, Sendable, Equatable {
    case wander(WanderArea)
    case house(HouseArea)
}

/// What the person is doing right now, for the HUD ("Walking to Café",
/// "Hanging out at Café", "Asleep in bedroom").
public struct AmbientActivity: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case moving, lingering, sleeping, planning
    }
    public var kind: Kind
    /// Plain-English status line.
    public var description: String
    /// When the current linger/sleep is expected to end (simulated time), if known.
    public var until: Date?

    public init(kind: Kind, description: String, until: Date? = nil) {
        self.kind = kind
        self.description = description
        self.until = until
    }
}
