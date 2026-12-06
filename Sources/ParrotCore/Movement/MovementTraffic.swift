import Foundation

struct MovementTraffic: Sendable {
    struct Decision {
        var wait = 0.0
        var speedFraction: Double?
        var speedMps: Double?
    }

    static let stopLineSetback = 4.0

    // PlannedRoute stores the outbound stop line. Recover the node's distance
    // along that path, then place the return line on the other approach.
    static func returnLine(forwardLine: Double, pathLength: Double) -> Double? {
        return returnLine(beforeNode: forwardLine + stopLineSetback, pathLength: pathLength)
    }

    static func returnLine(beforeNode node: Double, pathLength: Double) -> Double? {
        let approachLength = pathLength - node
        guard approachLength > 1e-6 else { return nil }
        return node + min(stopLineSetback, approachLength * 0.75)
    }

    struct Control: Sendable {
        let kind: TrafficControl.Kind
        var isAllWay = false
    }

    let control: Control
    let endEdgeIndex: Int
    let distance: Double

    func decision(mode: TravelMode, seed: UInt64, pass: UInt64) -> Decision {
        // Evaluate a control consistently as it comes into braking range, independently
        // of GPS noise, tick size, playback speed and other controls' outcomes.
        var random = SplitMix64(state: seed ^ (pass &* 0xD1B54A32D192ED03)
                               ^ (UInt64(endEdgeIndex) &* 0x94D049BB133111EB))
        switch (mode, control.kind) {
        case (.walk, .trafficSignal), (.walk, .pedestrianCrossing):
            return random.uniform() < 0.4 ? Decision(wait: 5 + 35 * random.uniform()) : Decision()
        case (.bike, .trafficSignal), (.drive, .trafficSignal):
            if random.uniform() < 0.62 {
                let wait = random.uniform() < 0.12
                    ? 60 + 30 * random.uniform()
                    : 15 + 45 * pow(random.uniform(), 1.5)
                return Decision(wait: wait)
            }
            return random.uniform() < 0.35 ? Decision(speedFraction: 0.8 + 0.1 * random.uniform()) : Decision()
        case (.drive, .stopSign):
            if control.isAllWay || random.uniform() < 0.85 {
                return Decision(wait: 2 + 2 * random.uniform())
            }
            return Decision(speedMps: 2 + 2 * random.uniform())
        case (.bike, .stopSign):
            if random.uniform() < 0.25 {
                return Decision(wait: 2 + 2 * random.uniform())
            }
            return Decision(speedMps: 1 + random.uniform())
        default:
            return Decision()
        }
    }
}
