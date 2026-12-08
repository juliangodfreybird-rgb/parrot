import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class AppSettings {
    private let defaults: UserDefaults
    /// Shared with ParrotCore's planner: the only gate for sending route points to OpenStreetMap.
    let consent = RoutePlanningConsent()
    @ObservationIgnored var onMovementPreferencesChanged: ((SignalSetting?) -> Void)?
    var advancedControls: Bool {
        didSet {
            defaults.set(advancedControls, forKey: "advanced")
            if oldValue != advancedControls { onMovementPreferencesChanged?(nil) }
        }
    }
    /// The saved Home, if the user set one.
    var home: SavedHome? {
        didSet {
            if let home {
                defaults.set(home.coordinate.latitude, forKey: "homeLatitude")
                defaults.set(home.coordinate.longitude, forKey: "homeLongitude")
                defaults.set(home.name, forKey: "homeName")
            } else {
                for key in ["homeLatitude", "homeLongitude", "homeName"] { defaults.removeObject(forKey: key) }
            }
        }
    }
    var unit: SpeedUnit { didSet { defaults.set(unit.rawValue, forKey: "unit") } }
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
