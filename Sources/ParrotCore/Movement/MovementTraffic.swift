import Foundation

struct MovementTraffic: Sendable {
    struct Decision {
        var wait = 0.0
        var queueStartDelay = 0.0
        var speedFraction: Double?
        var speedMps: Double?
        var stopOffset = 0.0
        var creepSpeed: Double?
        var creepDistance: Double?

        var stationaryTime: Double {
            // Reserve the full queue delay within the one-minute driving stop.
            guard queueStartDelay > 0 else { return wait }
            return min(wait, 60 - queueStartDelay) + queueStartDelay
        }
    }

    static let stopLineSetback = 4.0
    private static let queueSetbacks: [ClosedRange<Double>] = [0.5...4, 6...10, 13...17, 19...23, 26...30]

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
        var queueBoundary: Double?
    }

    let control: Control
    let endEdgeIndex: Int
    let distance: Double
    let isMajorRoad: Bool
    let roomBeforeLine: Double
    let roomPastLine: Double

    static func withQueueRoom(_ lines: [Double: Control], intersections: [Double]) -> [Double: Control] {
        guard !lines.isEmpty else { return lines }
        var result = lines
        let intersections = intersections.sorted()
        var nextIntersection = 0
        var previousBoundary = 0.0
        for line in lines.keys.sorted() {
            while nextIntersection < intersections.count && intersections[nextIntersection] <= line {
                previousBoundary = max(previousBoundary, intersections[nextIntersection])
                nextIntersection += 1
            }
            if result[line]?.kind == .trafficSignal {
                result[line]?.queueBoundary = previousBoundary
            }
            previousBoundary = line
        }
        return result
    }

    func decision(mode: TravelMode, seed: UInt64, pass: UInt64, roadKind: RoadKind? = nil) -> Decision {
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

                let bias = isMajorRoad ? -0.10 : (roadKind == .urbanStreet ? 0.10 : 0)
                let chance = random.uniform()
                let carsAhead = switch chance {
                case ..<(0.30 + bias): 0
                case ..<(0.60 + bias): 1
                case ..<(0.82 + bias): 2
                case ..<(0.91 + bias / 2): 3
                default: 4
                }
                let range = Self.queueSetbacks[carsAhead]
                let available = control.queueBoundary.map { max(0, distance - $0) } ?? roomBeforeLine
                let setback = min(available, range.lowerBound + (range.upperBound - range.lowerBound) * random.uniform())
                let fittingCars = Self.queueSetbacks.dropFirst().prefix { $0.lowerBound <= setback }.count
                let startDelay = (0..<fittingCars).reduce(0.0) { delay, _ in delay + 1.5 + random.uniform() }
                return Decision(wait: wait, queueStartDelay: startDelay, stopOffset: -setback,
                                creepSpeed: fittingCars > 0 ? 1.8 : nil,
                                creepDistance: fittingCars > 0 ? 3 : nil)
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
