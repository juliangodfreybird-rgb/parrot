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
    /// Speed shown on the speed-limit sign for this stretch (an estimate: the
    /// road's typical speed rounded like a real sign). `nil` = no sign.
    public var speedLimitMps: Double?
    /// Road/path character used to estimate signal (set by the planner).
    public var roadKind: RoadKind
    /// Estimated cell signal for this stretch (set by a SignalEstimator).
    /// `nil` = not estimated yet; playback then treats it as `.three`.
    public var signalEstimate: SignalLevel?
    /// Where `speedLimitMps` came from.
    public var speedLimitSource: SpeedLimitSource
    /// Motorway/trunk/primary-class or long fast stretches, where drivers may go
    /// up to ~8 mph over the limit. False = suburban/residential: at or slightly under.
    public var isMajorRoad: Bool

    public init(startIndex: Int, endIndex: Int, typicalSpeedMps: Double?,
                speedLimitMps: Double? = nil, roadKind: RoadKind = .unknown,
                signalEstimate: SignalLevel? = nil,
                speedLimitSource: SpeedLimitSource = .estimated, isMajorRoad: Bool = false) {
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.typicalSpeedMps = typicalSpeedMps
        self.speedLimitMps = speedLimitMps
        self.roadKind = roadKind
        self.signalEstimate = signalEstimate
        self.speedLimitSource = speedLimitSource
        self.isMajorRoad = isMajorRoad
    }
}

public enum SpeedLimitSource: String, Codable, Sendable, Equatable {
    /// A real posted limit from OpenStreetMap.
    case posted
    /// The standard default for the road type (OSM had no limit).
    case roadDefault
    /// Guessed from typical travel speed.
    case estimated
}

/// A traffic control along the path that may make the traveller stop.
public struct TrafficControl: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case trafficSignal, stopSign, pedestrianCrossing
    }
    /// Index into `PlannedRoute.path` where the stop line is.
    public var pathIndex: Int
    public var kind: Kind

    public init(pathIndex: Int, kind: Kind) {
        self.pathIndex = pathIndex
        self.kind = kind
    }
}

/// Coarse road/path character, from the route planner. Drives the road-type
/// part of automatic signal estimation.
public enum RoadKind: String, Codable, Sendable, Equatable, CaseIterable {
    case highway, urbanStreet, ruralRoad, track, footpath, tunnel, ferry, unknown
}

// MARK: - Signal (cell bars)

/// Cell signal as bars. 4 = strong (little lag) ... 1 = very weak (a lot of lag).
public enum SignalLevel: Int, Codable, Sendable, CaseIterable, Comparable, Identifiable {
    case one = 1, two, three, four
    public var id: Int { rawValue }
    public static func < (a: SignalLevel, b: SignalLevel) -> Bool { a.rawValue < b.rawValue }
}

public enum SignalSetting: Codable, Sendable, Equatable {
    /// Parrot picks the bars from road type and (if downloaded) cell towers.
    case auto
    /// The user picked fixed bars (Advanced mode only).
    case manual(SignalLevel)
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
    /// Traffic lights / stop signs / crossings along `path`, in path order.
    public var trafficControls: [TrafficControl]

    public init(mode: TravelMode, waypoints: [Coordinate], path: [Coordinate],
                segments: [RouteSegment], distanceMeters: Double,
                expectedDuration: TimeInterval, source: RouteSource,
                trafficControls: [TrafficControl] = []) {
        self.trafficControls = trafficControls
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
    /// Percent of the automatic speed, 10...300. 100 = Parrot's realistic speed.
    /// Out-of-range values are clamped by the player.
    public var speedPercent: Int
    public var signal: SignalSetting

    public static let speedPercentRange: ClosedRange<Int> = 10...300

    public init(repeatMode: RepeatMode = .once, gpsWobble: Bool = true,
                speedPercent: Int = 100, signal: SignalSetting = .auto) {
        self.repeatMode = repeatMode
        self.gpsWobble = gpsWobble
        self.speedPercent = speedPercent
        self.signal = signal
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
    /// Speed-limit sign value for where the traveller is (nil = no sign).
    public var speedLimitMps: Double?
    /// Signal bars in effect right now (auto estimate or manual choice).
    public var signalLevel: SignalLevel
    /// True while signal lag is holding the reported position (the phone is not
    /// being updated this tick; it will jump ahead when the lag clears).
    public var lagging: Bool

    public init(onPath: Coordinate, reported: Coordinate, speedMps: Double, headingDegrees: Double,
                progress: Double, distanceCoveredMeters: Double, elapsed: TimeInterval, finished: Bool,
                speedLimitMps: Double? = nil, signalLevel: SignalLevel = .four, lagging: Bool = false) {
        self.speedLimitMps = speedLimitMps
        self.signalLevel = signalLevel
        self.lagging = lagging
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
    /// Changes speed percent / signal / wobble while playing or paused, without
    /// restarting. Speed changes are eased by the mode's acceleration limits.
    /// `repeatMode` changes are ignored until the next start().
    func update(settings: MovementSettings) async
    /// Starts (or replaces) an open-ended Wander/House session with the same
    /// phone-safety guarantees as start(route:). Runs until stop(); `repeatMode`
    /// is ignored. Wander plans its legs with the player's RoutePlanner (respecting
    /// the user's real-roads privacy choice); House never uses the network.
    func startAmbient(_ plan: AmbientPlan, settings: MovementSettings, target: PlaybackTarget) async
    /// Cancels any request for the next Wander leg after road consent is revoked.
    func cancelRoadPlanning() async
    /// Invalidates pending starts and prevents new playback. Call stop() after draining
    /// the current command to reconcile any submitted phone writes.
    func invalidateForShutdown() async
    /// Latest ambient status (nil when playing a normal route or idle).
    var ambientActivity: AsyncStream<AmbientActivity?> { get }
    /// Stops moving. Does NOT restore the phone's real location; the app does that
    /// explicitly with LocationService.clearLocation.
    func stop() async
}
