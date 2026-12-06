import Foundation

enum StopSignRule: Double {
    case outbound = -1
    case returnOnly = -2
    case allWay = -3
    case allWayOutbound = -4
    case allWayReturnOnly = -5
    case both = -6

    init(outbound: Bool, returning: Bool, allWay: Bool) {
        switch (outbound, returning, allWay) {
        case (true, true, false): self = .both
        case (true, true, true): self = .allWay
        case (true, false, false): self = .outbound
        case (true, false, true): self = .allWayOutbound
        case (_, _, false): self = .returnOnly
        case (_, _, true): self = .allWayReturnOnly
        }
    }

    var appliesOutbound: Bool { self != .returnOnly && self != .allWayReturnOnly }
    var appliesOnReturn: Bool { self != .outbound && self != .allWayOutbound }
    var isAllWay: Bool { self == .allWay || self == .allWayOutbound || self == .allWayReturnOnly }

    func returnLine(storedLine: Double, pathLength: Double) -> Double? {
        guard appliesOnReturn else { return nil }
        return appliesOutbound
            ? MovementTraffic.returnLine(forwardLine: storedLine, pathLength: pathLength)
            : storedLine
    }

    // The route contract has no stop-sign attributes. A zero-length segment at
    // a stop line carries the rule through route copies and Codable. Negative
    // typical speeds are reserved here and never describe a travelled stretch.
    func marker(at index: Int) -> RouteSegment {
        RouteSegment(startIndex: index, endIndex: index, typicalSpeedMps: rawValue)
    }

    static func rules(in route: PlannedRoute) -> [Int: StopSignRule] {
        var rules: [Int: StopSignRule] = [:]
        for segment in route.segments where segment.startIndex == segment.endIndex {
            if let value = segment.typicalSpeedMps, let rule = StopSignRule(rawValue: value) {
                rules[segment.startIndex] = rule
            }
        }
        return rules
    }
}
