// LibraryContracts.swift: saved setups (routes, Wander areas, houses) and GPX files.
//
//   App (SwiftUI)  ──uses──▶  GPX.parse / GPX.export   (Sources/ParrotCore/GPX/)
//                  ──owns──▶  the saved-library store   (App/Parrot/Model/)
//
// Changing this file is an architecture decision: coordinate it.

import Foundation

/// One saved thing the user can reload later.
public struct SavedItem: Codable, Sendable, Equatable, Identifiable {
    public enum Content: Codable, Sendable, Equatable {
        /// A Route-tab setup: travel mode + the user's waypoints (re-planned on load).
        case route(mode: TravelMode, waypoints: [Coordinate])
        case wander(WanderArea)
        case house(HouseArea)
    }

    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var content: Content

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), content: Content) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.content = content
    }
}

/// What a GPX file contained, in file order.
public struct GPXContents: Sendable, Equatable {
    public struct Track: Sendable, Equatable {
        public var name: String?
        /// All track points / route points in order (segments concatenated).
        public var points: [Coordinate]
        public init(name: String?, points: [Coordinate]) { self.name = name; self.points = points }
    }
    public struct Waypoint: Sendable, Equatable {
        public var name: String?
        public var coordinate: Coordinate
        public init(name: String?, coordinate: Coordinate) { self.name = name; self.coordinate = coordinate }
    }

    /// `<trk>` and `<rte>` entries.
    public var tracks: [Track]
    /// Standalone `<wpt>` entries.
    public var waypoints: [Waypoint]

    public init(tracks: [Track], waypoints: [Waypoint]) {
        self.tracks = tracks
        self.waypoints = waypoints
    }
}

public enum GPXError: Error, Sendable, Equatable {
    /// Not readable GPX. `message` is plain English for the user.
    case invalid(message: String)
    /// Larger than the safety limits (file size / point count).
    case tooLarge(message: String)
}

/// GPX 1.0 / 1.1 reading and writing. Implemented in Sources/ParrotCore/GPX/.
/// Must never touch the network, must reject DTDs/external entities, and must cap
/// work (e.g. 20 MB file, 200,000 points) so a hostile file can't hang the app.
public protocol GPXCoding: Sendable {
    func parse(_ data: Data) throws(GPXError) -> GPXContents
    /// Writes one track (the planned path, or the user's waypoints) as GPX 1.1.
    /// `times`, if given, has one timestamp per point.
    func export(name: String, points: [Coordinate], times: [Date]?) -> Data
    /// Picks at most `maxWaypoints` points (keeping first and last and the most
    /// significant turns) so a long track can be re-planned along real roads.
    func simplifyForRouting(_ points: [Coordinate], maxWaypoints: Int) -> [Coordinate]
}
