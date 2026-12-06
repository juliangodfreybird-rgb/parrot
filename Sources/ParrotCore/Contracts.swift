// Contracts.swift: the shared interfaces between Parrot's three layers.
//
//   App (SwiftUI)  ──uses──▶  LocationService  (implemented by the engine layer)
//                  ──uses──▶  TunnelProvider   (implemented by the tunnel layer)
//
// The UI depends ONLY on these protocols and value types. Never import engine or
// tunnel internals from UI code. Changing anything in this file is an
// architecture decision: coordinate it, don't edit it unilaterally.

import Foundation

// MARK: - Value types

/// A point on Earth. Latitude -90...90, longitude -180...180.
public struct Coordinate: Codable, Sendable, Hashable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public var isValid: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
            && latitude.isFinite && longitude.isFinite
    }
}

/// A user-facing failure. `message` is plain English, safe to show directly.
public struct ParrotError: Error, LocalizedError, Sendable, Equatable {
    /// Stable machine-readable slug, e.g. "no_device", "not_trusted",
    /// "developer_mode_off", "device_locked", "tunnel_not_running",
    /// "ddi_mount_failed", "device_disconnected", "timed_out", "engine_crashed".
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// A USB-connected iPhone.
public struct PhoneSummary: Sendable, Hashable, Identifiable {
    public var udid: String
    public var name: String
    public var iosVersion: String
    public var id: String { udid }

    public init(udid: String, name: String, iosVersion: String) {
        self.udid = udid
        self.name = name
        self.iosVersion = iosVersion
    }
}

/// Everything the setup wizard needs to know about one phone.
/// `nil` means "could not determine"; the UI must treat it as unknown, not false.
public struct DeviceReadiness: Sendable, Equatable {
    public var phone: PhoneSummary
    public var paired: Bool
    public var developerModeEnabled: Bool?
    public var developerToolsMounted: Bool?
    public var tunnelAvailable: Bool

    public init(phone: PhoneSummary, paired: Bool, developerModeEnabled: Bool?,
                developerToolsMounted: Bool?, tunnelAvailable: Bool) {
        self.phone = phone
        self.paired = paired
        self.developerModeEnabled = developerModeEnabled
        self.developerToolsMounted = developerToolsMounted
        self.tunnelAvailable = tunnelAvailable
    }

    /// True when a location can be set right now.
    public var isReady: Bool {
        paired && developerModeEnabled != false && developerToolsMounted == true && tunnelAvailable
    }
}

/// Identifies the set that established a location on one helper process.
public struct LocationSessionID: Sendable, Hashable {
    public let generation: UUID
    public let requestID: Int

    public init(generation: UUID, requestID: Int) {
        self.generation = generation
        self.requestID = requestID
    }
}

/// Identifies the helper and USB attachment captured when a phone route starts.
public struct RouteLocationBinding: Sendable, Equatable {
    public let session: LocationSessionID
    public let usbDeviceID: Int

    public init(session: LocationSessionID, usbDeviceID: Int) {
        self.session = session
        self.usbDeviceID = usbDeviceID
    }
}

/// Asynchronous things the engine reports without being asked.
public enum EngineEvent: Sendable, Equatable {
    /// A route's bound USB attachment or a location channel disconnected.
    /// The app can no longer confirm the simulated location.
    case sessionLost(udid: String, session: LocationSessionID, reason: String)
    /// A helper connection was retired. A later generation may already be active.
    case engineStopped(generation: UUID)
    /// A diagnostic line for the log viewer (never shown as an alert).
    case log(String)
}

public enum LocationWriteFence: Sendable, Equatable {
    case settled
    case locationUncertain
}

// MARK: - LocationService (implemented by the engine layer)

/// Talks to iPhones. Every method is safe to call from any task.
/// Every method that targets a phone takes an explicit `udid`; implementations must
/// never act on a different phone than the one requested.
public protocol LocationService: AnyObject, Sendable {
    /// USB-connected iPhones. An empty array is normal, not an error.
    func devices() async throws(ParrotError) -> [PhoneSummary]

    /// Current readiness of one phone.
    func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness

    /// Loads Apple's developer tools onto the phone if they aren't loaded yet.
    /// May download files the first time (can take minutes); reports 0...1 progress when known.
    func prepareDeveloperTools(udid: String,
                               progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError)

    /// Makes the "Developer Mode" switch appear in the phone's Settings
    /// (Settings > Privacy & Security). Does not turn it on.
    func revealDeveloperModeOption(udid: String) async throws(ParrotError)

    /// Sets the simulated location and keeps holding it until cleared.
    /// Calling again moves the held location without a gap.
    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID

    /// Captures the current USB attachment and helper without opening a location channel.
    func bindRouteLocation(udid: String) async throws(ParrotError) -> RouteLocationBinding

    /// Sends a route fix on the bound attachment without retrying a lost channel.
    /// A continuation also requires the prior location session.
    /// Reports the submitted request identity so a loss can be matched before the reply arrives.
    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID

    /// Quiesces the bound writer, either by acknowledgment or by reaping its helper.
    /// The result describes whether a previously submitted write may have gone unacknowledged.
    func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence

    /// Sends the one-way command to restore the phone’s real location.
    func clearLocation(udid: String) async throws(ParrotError)

    /// Unsolicited events. Single consumer (the app model).
    var events: AsyncStream<EngineEvent> { get }

    /// Restore the specified phone if needed and stop the helper within the quit deadline.
    /// Returns whether the helper completed cleanup and sent any requested restore.
    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) async -> Bool

    /// Release the current engine before its installed Python files change.
    func resetForConnectionServiceChange() async
}

public extension LocationService {
    func resetForConnectionServiceChange() async {}
}

// MARK: - TunnelProvider (implemented by the tunnel layer)

/// iOS 17+ needs a root-privileged network tunnel to reach developer services.
public enum TunnelStatus: Sendable, Equatable {
    /// Never set up on this Mac.
    case notInstalled
    /// Installing, repairing or uninstalling.
    case starting
    /// The installed daemon is responding to the current user.
    case running
    case installedNotResponding
    /// A manually launched stock daemon is responding on 127.0.0.1:49151.
    case development

    public var isReady: Bool { self == .running || self == .development }
}

public protocol TunnelProvider: AnyObject, Sendable {
    var status: TunnelStatus { get async }
    var updateAvailable: Bool { get async }
    /// Emits every status change. Single consumer (the app model).
    var statusUpdates: AsyncStream<TunnelStatus> { get }
    /// Installs or repairs the service with one administrator prompt.
    func start() async throws(ParrotError)
    /// Detect the installed service and the development daemon.
    func recheckHealth() async
    /// Removes the installed service with one administrator prompt.
    func uninstall() async throws(ParrotError)
}

public extension TunnelProvider {
    var updateAvailable: Bool { get async { false } }
}
