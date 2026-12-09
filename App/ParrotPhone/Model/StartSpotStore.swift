import CoreLocation
import Foundation
import Observation
import ParrotCore

/// Takes exactly one location reading on request.
@MainActor
protocol OneShotLocator: AnyObject {
    func currentLocation() async -> Coordinate?
}

/// Remembers where the user was right before the first fake began.
/// One reading per real -> fake transition; never continuous; kept until Restore.
@MainActor
final class StartSpotStore {
    private let locator: OneShotLocator
    private let defaults: UserDefaults
    private var isReading = false
    private var waiters: [UUID: CheckedContinuation<Coordinate?, Never>] = [:]
    private static let key = "parrot.startSpot"
    private(set) var startSpot: Coordinate?

    init(locator: OneShotLocator, defaults: UserDefaults = .standard) {
        self.locator = locator
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key) {
            startSpot = ParrotLog.optional(.settings, "StartSpotStore.init", operation: { try JSONDecoder().decode(Coordinate.self, from: data) })
        }
    }

    var coreLocation: CoreLocationOneShot? { locator as? CoreLocationOneShot }

    /// Read before the first fake write. A previously saved spot survives relaunch.
    func readForFake() async -> Coordinate? {
        if let startSpot { return startSpot }
        return await freshLocation()
    }

    /// A fresh one-shot reading of where the phone really is, ignoring any saved start spot.
    func freshLocation() async -> Coordinate? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                waiters[id] = continuation
                guard !isReading else { return }
                isReading = true
                Task { @MainActor in
                    let fix = await locator.currentLocation()
                    let pending = waiters
                    waiters.removeAll()
                    isReading = false
                    for waiter in pending.values { waiter.resume(returning: fix) }
                }
            }
        } onCancel: {
            // Cancel this caller's wait without interrupting the shared Core Location request.
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(returning: nil) }
        }
    }

    /// Keep the reading once the first fake write succeeds.
    func remember(_ coordinate: Coordinate?) {
        guard startSpot == nil, let coordinate else { return }
        startSpot = coordinate
        defaults.set(ParrotLog.optional(.settings, "StartSpotStore.remember", operation: { try JSONEncoder().encode(coordinate) }), forKey: Self.key)
    }

    func clear() {
        startSpot = nil
        defaults.removeObject(forKey: Self.key)
    }
}

/// Real CoreLocation one-shot (requestLocation once, then nothing).
@MainActor
@Observable
final class CoreLocationOneShot: NSObject, OneShotLocator, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<Coordinate?, Never>?
    private var requestedLocation = false

    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    var isAuthorized: Bool {
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
    }

    override init() {
        super.init()
        authorization = manager.authorizationStatus
        manager.delegate = self
    }

    func cachedRealLocation() -> Coordinate? {
        cachedRealFix(restoredAt: nil)?.coordinate
    }

    func cachedRealFix(restoredAt: Date?) -> RestoreMapCenter.Fix? {
        guard isAuthorized, let fix = manager.location, fix.sourceInformation?.isSimulatedBySoftware == false,
              let coordinate = Self.recentCoordinate(of: fix) else { return nil }
        return .init(coordinate: coordinate, timestamp: fix.timestamp, restoredAt: restoredAt)
    }

    static func recentCoordinate(of fix: CLLocation) -> Coordinate? {
        guard fix.horizontalAccuracy >= 0, abs(fix.timestamp.timeIntervalSinceNow) <= 5 else { return nil }
        let coordinate = Coordinate(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
        return coordinate.isValid ? coordinate : nil
    }

    func currentLocation() async -> Coordinate? {
        guard continuation == nil else { return nil }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            } else {
                handleAuthorization()
            }
        }
    }

    private func handleAuthorization() {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            guard !requestedLocation else { return }
            requestedLocation = true
            manager.requestLocation()
        case .notDetermined:
            break
        default:
            finish(nil)
        }
    }

    private func finish(_ coordinate: Coordinate?) {
        let pending = continuation
        continuation = nil
        requestedLocation = false
        pending?.resume(returning: coordinate)
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        let c = locs.last.map { Coordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        Task { @MainActor in self.finish(c) }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Task { @MainActor in
            self.authorization = self.manager.authorizationStatus
            self.handleAuthorization()
        }
    }
}
