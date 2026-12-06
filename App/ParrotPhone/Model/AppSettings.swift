import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class AppSettings {
    private let defaults: UserDefaults
    /// Shared with ParrotCore's planner: the only gate for sending route points to OpenStreetMap.
    let consent = RoutePlanningConsent()
    var advancedControls: Bool { didSet { defaults.set(advancedControls, forKey: "advanced") } }
    var unit: SpeedUnit { didSet { defaults.set(unit.rawValue, forKey: "unit") } }
    var followRealRoads: Bool {
        didSet { defaults.set(followRealRoads, forKey: "followRealRoads"); consent.setAllowed(followRealRoads) }
    }
    /// 0 = Auto, 1...4 = fixed bars (only honoured while Advanced is on).
    var manualBars: Int { didSet { defaults.set(manualBars, forKey: "manualBars") } }

    var signalSetting: SignalSetting {
        guard advancedControls, let level = SignalLevel(rawValue: manualBars) else { return .auto }
        return .manual(level)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        advancedControls = defaults.bool(forKey: "advanced")
        unit = SpeedUnit(rawValue: defaults.string(forKey: "unit") ?? "") ?? .mph
        let roads = defaults.object(forKey: "followRealRoads") as? Bool ?? true
        followRealRoads = roads
        manualBars = defaults.integer(forKey: "manualBars")
        consent.setAllowed(roads)
    }
}
