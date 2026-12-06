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
        consent.setAllowed(realRoadsChoice == true)
    }
}
