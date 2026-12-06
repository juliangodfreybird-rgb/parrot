import Foundation
import Observation

@Observable @MainActor
final class AppSettings {
    private let defaults: UserDefaults
    var advancedControls: Bool { didSet { defaults.set(advancedControls, forKey: "advanced") } }
    var unit: SpeedUnit { didSet { defaults.set(unit.rawValue, forKey: "unit") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        advancedControls = defaults.bool(forKey: "advanced")
        unit = SpeedUnit(rawValue: defaults.string(forKey: "unit") ?? "") ?? .mph
    }
}
