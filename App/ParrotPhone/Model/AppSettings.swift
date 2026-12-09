import CoreLocation
import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class AppSettings {
    private let defaults: UserDefaults
    /// Shared with ParrotCore's planner: the only gate for sending route points to OpenStreetMap.
    let consent = RoutePlanningConsent()
    @ObservationIgnored var onMovementPreferencesChanged: ((SignalSetting?) -> Void)?
    var activityLog: Bool {
        didSet {
            ParrotLog.isFileLoggingEnabled = activityLog
            defaults.set(activityLog, forKey: "activityLog")
        }
    }
    var advancedControls: Bool {
        didSet {
            defaults.set(advancedControls, forKey: "advanced")
            if oldValue != advancedControls {
                ParrotLog.write(.settings, "advancedControls=\(advancedControls)")
                onMovementPreferencesChanged?(nil)
            }
        }
    }
    @ObservationIgnored private var homeAddressLookup: Task<Void, Never>?

    /// The saved Home, if the user set one.
    var home: SavedHome? {
        didSet {
            ParrotLog.write(.settings, "Saved Home present=\(home != nil)")
            homeAddressLookup?.cancel()
            homeAddressLookup = nil
            if let home {
                defaults.set(home.coordinate.latitude, forKey: "homeLatitude")
                defaults.set(home.coordinate.longitude, forKey: "homeLongitude")
                defaults.set(home.name, forKey: "homeName")
            } else {
                for key in ["homeLatitude", "homeLongitude", "homeName"] { defaults.removeObject(forKey: key) }
            }
        }
    }
    func saveHomeAtCurrentLocation(
        _ coordinate: Coordinate,
        lookup: @escaping @MainActor (Coordinate) async -> String? = AppSettings.reverseGeocodeHome
    ) {
        home = .coordinateFallback(coordinate)
        homeAddressLookup = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let address = await lookup(coordinate)
            guard !Task.isCancelled, let self else { return }
            self.homeAddressLookup = nil
            if let address { self.home = SavedHome(coordinate: coordinate, name: address) }
        }
    }

    func migrateHomeAddressIfNeeded(
        lookup: @escaping @MainActor (Coordinate) async -> String? = AppSettings.reverseGeocodeHome
    ) {
        guard let home, home.needsAddressMigration else { return }
        saveHomeAtCurrentLocation(home.coordinate, lookup: lookup)
    }

    // CLGeocoder is available on the app's iOS 17.4 deployment target.
    static func reverseGeocodeHome(_ coordinate: Coordinate) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let geocoder = CLGeocoder()
        let started = ContinuousClock.now
        ParrotLog.write(.network, "Apple reverse geocoding started")
        let placemark = await ParrotLog.optionalAsync(.network, "Apple reverse geocoding") {
            try await geocoder.reverseGeocodeLocation(location).first
        }
        ParrotLog.write(.network, "Apple reverse geocoding result=\(placemark != nil) duration=\(started.duration(to: .now))")
        guard let placemark else { return nil }
        return SavedHome.streetAddress(number: placemark.subThoroughfare, street: placemark.thoroughfare,
                                       town: placemark.locality)
    }

    var unit: SpeedUnit {
        didSet {
            defaults.set(unit.rawValue, forKey: "unit")
            if unit != oldValue { ParrotLog.write(.settings, "unit=\(unit.rawValue)") }
        }
    }
    private(set) var realRoadsChoice: Bool? {
        didSet {
            defaults.set(realRoadsChoice, forKey: "followRealRoads")
            consent.setAllowed(realRoadsChoice == true)
        }
    }
    var followRealRoads: Bool {
        get { realRoadsChoice == true }
        set { realRoadsChoice = newValue }
    }
    /// 0 = Auto, 1...4 = fixed bars (only honoured while Advanced is on).
    var manualBars: Int {
        didSet {
            defaults.set(manualBars, forKey: "manualBars")
            if manualBars != oldValue { ParrotLog.write(.settings, "manualBars=\(manualBars)") }
            onMovementPreferencesChanged?(preferredSignal)
        }
    }

    var signalSetting: SignalSetting {
        advancedControls ? preferredSignal : .auto
    }

    var preferredSignal: SignalSetting {
        guard let level = SignalLevel(rawValue: manualBars) else { return .auto }
        return .manual(level)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        activityLog = defaults.object(forKey: "activityLog") as? Bool ?? true
        advancedControls = defaults.bool(forKey: "advanced")
        unit = SpeedUnit(rawValue: defaults.string(forKey: "unit") ?? "") ?? .mph
        realRoadsChoice = defaults.object(forKey: "followRealRoads") as? Bool
        manualBars = defaults.integer(forKey: "manualBars")
        if let latitude = defaults.object(forKey: "homeLatitude") as? Double,
           let longitude = defaults.object(forKey: "homeLongitude") as? Double,
           case let coordinate = Coordinate(latitude: latitude, longitude: longitude), coordinate.isValid {
            home = SavedHome(coordinate: coordinate, name: defaults.string(forKey: "homeName") ?? "Home")
        }
        consent.setAllowed(realRoadsChoice == true)
    }
}
