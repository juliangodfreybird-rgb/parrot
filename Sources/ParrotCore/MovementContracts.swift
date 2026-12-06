// MovementContracts.swift: shared interfaces for Phase 2 (walk / bike / drive routes).
//
//   App (SwiftUI)  ──uses──▶  RoutePlanner   (real paths for a travel mode)
//                  ──uses──▶  RoutePlaying   (plays a route in Preview or on the phone)
//
// The movement layer implements these in Sources/ParrotCore/Movement/.
// The UI depends ONLY on this file plus Contracts.swift. Changing this file is an
// architecture decision: coordinate it, don't edit it unilaterally.

import Foundation

// MARK: - Travel modes

public enum TravelMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case walk, bike, drive
    public var id: String { rawValue }
}

// MARK: - Planned routes

/// Where a route's geometry came from.
public enum RouteSource: String, Codable, Sendable, Equatable {
    /// Followed real paths/roads for the mode (from the routing service).
    case roads
    /// Straight lines between the user's points, including when online routing is disabled.
    case straightLine
}

/// A stretch of the path that shares one typical travel speed.
public struct RouteSegment: Codable, Sendable, Equatable {
    /// Indices into `PlannedRoute.path` (inclusive start, inclusive end).
    public var startIndex: Int
    public var endIndex: Int
    /// Typical speed for this stretch in metres/second (e.g. from the road's
    /// expected travel time). `nil` = use the mode's default speed.
    public var typicalSpeedMps: Double?

    public init(startIndex: Int, endIndex: Int, typicalSpeedMps: Double?) {
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.typicalSpeedMps = typicalSpeedMps
    }
}

public struct PlannedRoute: Codable, Sendable, Equatable {
    public var mode: TravelMode
    /// The points the user placed (start, stops, end), in order. At least 2.
    public var waypoints: [Coordinate]
    /// The full line to travel, densified enough to draw smoothly. Starts at the
    /// first waypoint and ends at the last.
    public var path: [Coordinate]
    /// Covers `path` contiguously from index 0 to path.count - 1.
    public var segments: [RouteSegment]
    public var distanceMeters: Double
    /// Expected travel time at typical speeds, in seconds (no realism delays).
    public var expectedDuration: TimeInterval
    public var source: RouteSource

    public init(mode: TravelMode, waypoints: [Coordinate], path: [Coordinate],
                segments: [RouteSegment], distanceMeters: Double,
                expectedDuration: TimeInterval, source: RouteSource) {
        self.mode = mode
        self.waypoints = waypoints
        self.path = path
        self.segments = segments
        self.distanceMeters = distanceMeters
        self.expectedDuration = expectedDuration
        self.source = source
    }
}

/// Plans movement for the travel mode. An online planner uses straight lines when
/// the service is unavailable or returns no usable route. Invalid or oversized routes
/// and cancelled planning can throw.
public protocol RoutePlanner: Sendable {
    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute
}

// MARK: - Playback

public enum RepeatMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case once, loop, backAndForth
    public var id: String { rawValue }
}

public struct MovementSettings: Codable, Sendable, Equatable {
    public var repeatMode: RepeatMode
    /// Realistic GPS drift of a few metres (smooth, not jumpy).
    public var gpsWobble: Bool

    public init(repeatMode: RepeatMode = .once, gpsWobble: Bool = true) {
        self.repeatMode = repeatMode
        self.gpsWobble = gpsWobble
    }
}

/// One moment of movement.
public struct MovementSample: Sendable, Equatable {
    /// Where the traveller actually is on the path.
    public var onPath: Coordinate
    /// What gets reported to the phone (onPath + GPS wobble when enabled).
    public var reported: Coordinate
    public var speedMps: Double
    /// Degrees clockwise from north, 0..<360.
    public var headingDegrees: Double
    /// 0...1 through the current pass of the route.
    public var progress: Double
    public var distanceCoveredMeters: Double
    /// Simulated seconds since playback started (not wall-clock).
    public var elapsed: TimeInterval
    /// True once a `.once` route has reached the end (playback then holds there).
    public var finished: Bool

    public init(onPath: Coordinate, reported: Coordinate, speedMps: Double, headingDegrees: Double,
                progress: Double, distanceCoveredMeters: Double, elapsed: TimeInterval, finished: Bool) {
        self.onPath = onPath
        self.reported = reported
        self.speedMps = speedMps
        self.headingDegrees = headingDegrees
        self.progress = progress
        self.distanceCoveredMeters = distanceCoveredMeters
        self.elapsed = elapsed
        self.finished = finished
    }
}

/// A phone position confirmed by a successful route write.
public struct AcknowledgedRouteFix: Sendable, Equatable {
    public let coordinate: Coordinate
    public let udid: String
    public let session: LocationSessionID

    public init(coordinate: Coordinate, udid: String, session: LocationSessionID) {
        self.coordinate = coordinate
        self.udid = udid
        self.session = session
    }
}

/// Where playback goes.
public enum PlaybackTarget: Sendable, Equatable {
    /// Map only; nothing is sent to a phone. `timeScale` speeds it up (1, 5, 20).
    case preview(timeScale: Double)
    /// Real time, sent to this phone through the LocationService about once per second.
    case phone(udid: String)
}

public enum PlaybackState: Sendable, Equatable {
    case idle
    case playing(PlaybackTarget)
    case paused(PlaybackTarget)
    /// A `.once` route reached its end. On a phone, the final point is still held
    /// (with wobble) until stop() or a Restore.
    case finished(PlaybackTarget)
    case failed(ParrotError)
}

/// Plays a route. The simulation itself must be deterministic for a given seed so it
/// can be unit-tested without a clock or a phone.
public protocol RoutePlaying: AnyObject, Sendable {
    var state: PlaybackState { get async }
    /// Every sample (about 1 per simulated second; faster in sped-up preview) and
    /// every state change. Single consumer (the app model).
    var samples: AsyncStream<MovementSample> { get }
    var stateUpdates: AsyncStream<PlaybackState> { get }
    var acknowledgedFixes: AsyncStream<AcknowledgedRouteFix> { get }
    var lastAcknowledgedFix: AcknowledgedRouteFix? { get async }

    /// Starts (or replaces) playback. For `.phone`, sends positions with
    /// `LocationService.setRouteLocation`, never queuing more than one in-flight update
    /// (skip a tick rather than pile up). A phone failure moves to `.failed`.
    func start(route: PlannedRoute, settings: MovementSettings, target: PlaybackTarget) async
    /// Handles helper events forwarded by the app's single event consumer.
    func handleEngineEvent(_ event: EngineEvent) async
    func pause() async
    func resume() async
    /// Stops moving. Does NOT restore the phone's real location; the app does that
    /// explicitly with LocationService.clearLocation.
    func stop() async
}
