import Foundation

struct MovementTraffic: Sendable {
    struct Decision {
        var wait = 0.0
        var speedFraction: Double?
        var speedMps: Double?
        var stopOffset = 0.0
        var creepSpeed: Double?
    }

    static let stopLineSetback = 4.0

    // A zero-length segment records that a control indexes its node. Routes
    // saved before this marker continue to index their original stop lines.
    private static let nodeMarker = -7.0

    static func marker(at index: Int) -> RouteSegment {
        RouteSegment(startIndex: index, endIndex: index, typicalSpeedMps: nodeMarker)
    }

    static func nodeIndices(in route: PlannedRoute) -> Set<Int> {
        Set(route.segments.lazy.filter {
            $0.startIndex == $0.endIndex && $0.typicalSpeedMps == nodeMarker
        }.map(\.startIndex))
    }

    static func approachLines(at position: Double, isNode: Bool, rule: StopSignRule, pathLength: Double)
        -> (outbound: Double?, returning: Double?) {
        if isNode {
            let outbound = position - stopLineSetback
            return (rule.appliesOutbound && outbound > 0 ? outbound : nil,
                    rule.appliesOnReturn ? returnLine(beforeNode: position, pathLength: pathLength) : nil)
        }
        return (rule.appliesOutbound ? position : nil, rule.returnLine(storedLine: position, pathLength: pathLength))
    }

    static func returnLine(forwardLine: Double, pathLength: Double) -> Double? {
        returnLine(beforeNode: forwardLine + stopLineSetback, pathLength: pathLength)
    }

    private static func returnLine(beforeNode node: Double, pathLength: Double) -> Double? {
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
    let isMajorRoad: Bool
    let roomBeforeLine: Double
    let roomPastLine: Double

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
                let band = random.uniform()
                let progress = random.uniform()
                guard mode == .drive else {
                    return Decision(wait: band < 0.12 ? 60 + 30 * progress : 15 + 45 * pow(progress, 1.5))
                }
                let wait = switch band {
                case ..<0.65: 4 + 14 * progress * progress
                case ..<0.92: 18 + 17 * progress
                default: 35 + 25 * progress
                }

                let chance = random.uniform()
                let queueChance = (isMajorRoad ? 0.38 : 0.17) + (wait > 40 ? 0.12 : 0)
                if chance < queueChance {
                    let cars = random.interval(1...3)
                    let setback = Double(cars) * (5.5 + 0.6 * random.uniform()) + 0.5 + 1.2 * random.uniform()
                    if setback <= roomBeforeLine {
                        let startDelay = (0..<cars).reduce(0.0) { delay, _ in delay + 1.5 + random.uniform() }
                        // Leave room for the full queue start delay within the one-minute stop.
                        return Decision(wait: min(wait, 60 - startDelay) + startDelay, stopOffset: -setback)
                    }
                } else if chance > 0.95, roomPastLine >= 0.5 {
                    return Decision(wait: wait, stopOffset: 0.5 + (min(1, roomPastLine) - 0.5) * random.uniform())
                }
                return Decision(wait: wait, stopOffset: -min(roomBeforeLine, 0.5 + 3.5 * random.uniform()))
            }
            return random.uniform() < 0.35 ? Decision(speedFraction: 0.8 + 0.1 * random.uniform()) : Decision()
        case (.drive, .stopSign):
            if control.isAllWay || random.uniform() < 0.85 {
                let wait = 2 + 2 * random.uniform()
                let setback = min(roomBeforeLine, 0.5 + 2.5 * random.uniform())
                return Decision(wait: wait, stopOffset: -setback, creepSpeed: 0.8 + 0.5 * random.uniform())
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
