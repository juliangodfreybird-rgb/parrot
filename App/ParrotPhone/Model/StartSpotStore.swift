import CoreLocation
import Foundation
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
    private static let key = "parrot.startSpot"
    private(set) var startSpot: Coordinate?

    init(locator: OneShotLocator, defaults: UserDefaults = .standard) {
        self.locator = locator
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key) {
            startSpot = try? JSONDecoder().decode(Coordinate.self, from: data)
        }
    }

    /// Call right before a fake begins. Reads only if currently in the real state.
    func beginFake() async {
        guard startSpot == nil else { return }
        guard let c = await locator.currentLocation() else { return }
        startSpot = c
        defaults.set(try? JSONEncoder().encode(c), forKey: Self.key)
    }

    func clear() {
        startSpot = nil
        defaults.removeObject(forKey: Self.key)
    }
}

/// Real CoreLocation one-shot (requestLocation once, then nothing).
@MainActor
final class CoreLocationOneShot: NSObject, OneShotLocator, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<Coordinate?, Never>?

    override init() { super.init(); manager.delegate = self }

    func currentLocation() async -> Coordinate? {
        guard continuation == nil else { return nil }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        return await withCheckedContinuation { cont in
            continuation = cont
            manager.requestLocation()
        }
    }

    private func finish(_ c: Coordinate?) { continuation?.resume(returning: c); continuation = nil }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        let c = locs.last.map { Coordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        Task { @MainActor in self.finish(c) }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let st = m.authorizationStatus
        Task { @MainActor in
            if st == .authorizedWhenInUse || st == .authorizedAlways {
                if self.continuation != nil { self.manager.requestLocation() }
            } else if st == .denied || st == .restricted { self.finish(nil) }
        }
    }
}
