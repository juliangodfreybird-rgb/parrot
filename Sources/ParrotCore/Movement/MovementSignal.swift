import Foundation

/// Signal changes the reporting schedule independently of motion and GPS drift.
struct MovementSignal: Sendable {
    private(set) var level: SignalLevel
    private var random: SplitMix64
    private var lastFixTick = 0
    private var nextFixTick = 1
    private var candidate: SignalLevel?
    private var candidateSince = 0
    private var pendingFix: Coordinate?

    init(setting: SignalSetting, estimate: SignalLevel?, seed: UInt64) {
        level = Self.desiredLevel(setting, estimate: estimate)
        random = SplitMix64(state: seed ^ 0xD1B54A32D192ED03)
    }

    mutating func advance(to tick: Int, setting: SignalSetting, estimate: SignalLevel?) {
        let desired = Self.desiredLevel(setting, estimate: estimate)
        switch setting {
        case .manual:
            candidate = nil
            if level != desired {
                level = desired
                nextFixTick = tick
            }
        case .auto:
            if desired != candidate {
                candidate = desired
                candidateSince = tick
            }
            // Finish the hold with its original level. A persistent change then
            // takes effect one bar at a time, at actual reporting opportunities.
            if tick >= nextFixTick, desired != level, tick - candidateSince >= 2 {
                level = SignalLevel(rawValue: level.rawValue + (desired > level ? 1 : -1)) ?? desired
                candidateSince = tick
            }
        }
        guard tick >= nextFixTick else { return }
        lastFixTick = tick
        nextFixTick = tick + nextInterval()
        pendingFix = nil
    }

    mutating func captureFix(at tick: Int, coordinate: Coordinate) {
        if lastFixTick == tick && nextFixTick > tick + 1 {
            pendingFix = coordinate
        }
    }

    func heldFix(at elapsed: TimeInterval) -> Coordinate? {
        elapsed > Double(lastFixTick) + 1e-10 ? pendingFix : nil
    }

    var wobbleMultiplier: Double {
        switch level {
        case .one: 2
        case .two: 1.5
        case .three, .four: 1
        }
    }

    private static func desiredLevel(_ setting: SignalSetting, estimate: SignalLevel?) -> SignalLevel {
        switch setting {
        case .auto: estimate ?? .three
        case let .manual(level): level
        }
    }

    private mutating func nextInterval() -> Int {
        let chance = random.uniform()
        switch level {
        case .four: return chance < 0.025 ? 2 : 1
        case .three: return chance < 0.12 ? random.interval(2...4) : 1
        case .two: return chance < 0.65 ? random.interval(3...8) : 1
        case .one: return chance < 0.15 ? random.interval(10...30) : random.interval(5...10)
        }
    }
}
