import Foundation

struct MovementTrack: Sendable {
    struct Leg: Sendable {
        let start: Coordinate
        let end: Coordinate
        let length: Double
        let cruiseSpeed: Double
        let segment: RouteSegment?
        let departureHeading: Double
        let arrivalHeading: Double

        init(start: Coordinate, end: Coordinate, length: Double, cruiseSpeed: Double,
             segment: RouteSegment? = nil) {
            self.start = start
            self.end = end
            self.length = length
            self.cruiseSpeed = cruiseSpeed
            self.segment = segment
            departureHeading = MovementGeodesy.bearing(from: start, to: end)
            arrivalHeading = (MovementGeodesy.bearing(from: end, to: start) + 180)
                .truncatingRemainder(dividingBy: 360)
        }

        var drivingLimit: Double? {
            guard let limit = segment?.speedLimitMps, limit.isFinite, limit > 0 else { return nil }
            return limit
        }

        func slice(from start: Coordinate, to end: Coordinate, length: Double) -> Leg {
            Leg(start: start, end: end, length: length, cruiseSpeed: cruiseSpeed, segment: segment)
        }

        var reversed: Leg {
            Leg(start: end, end: start, length: length, cruiseSpeed: cruiseSpeed, segment: segment)
        }
    }

    struct Edge: Sendable {
        let leg: Leg
        let startDistance: Double
        let endDistance: Double
        let turnLimit: Double
        let bendsAtStart: Bool
        let bendsAtEnd: Bool
        var endSpeed: Double
    }

    private(set) var edges: [Edge]
    let controls: [MovementTraffic]
    static let maximumDrivingOverage = 8 * 0.44704
    let length: Double
    let passLength: Double
    let closed: Bool

    init(legs: [Leg], mode: TravelMode, deceleration: Double, closed: Bool,
         passLength: Double, speedMultiplier: Double, controlsAtBoundary: [Int: MovementTraffic.Control]) {
        self.passLength = passLength
        self.closed = closed
        var distance = 0.0
        let builtEdges: [Edge] = legs.indices.map { index in
            let leg = legs[index]
            let previous = index > 0 ? legs[index - 1] : (closed ? legs.last : nil)
            let next = index + 1 < legs.count ? legs[index + 1] : (closed ? legs.first : nil)
            let turnAngle = next.map { Self.turnAngle(from: leg, to: $0) } ?? 0
            let turnLimit = next.map { Self.turnLimit(from: leg, to: $0, angle: turnAngle, mode: mode) } ?? 0
            let entryAngle = previous.map { Self.turnAngle(from: $0, to: leg) } ?? 0
            let startDistance = distance
            distance += leg.length
            return Edge(leg: leg, startDistance: startDistance, endDistance: distance,
                        turnLimit: turnLimit, bendsAtStart: entryAngle > 0.01,
                        bendsAtEnd: turnAngle > 0.01, endSpeed: 0)
        }
        edges = builtEdges
        length = distance
        controls = controlsAtBoundary.keys.sorted().compactMap { boundary in
            guard builtEdges.indices.contains(boundary - 1), let control = controlsAtBoundary[boundary] else { return nil }
            return MovementTraffic(control: control, endEdgeIndex: boundary - 1, distance: builtEdges[boundary - 1].endDistance)
        }
        updateBrakingSpeeds(multiplier: speedMultiplier, deceleration: deceleration)
    }

    func returnApproach(lines: [Double: MovementTraffic.Control])
        -> (legs: [Leg], controlsAtBoundary: [Int: MovementTraffic.Control]) {
        let lines = lines.sorted { $0.key > $1.key }.map { (distance: length - $0.key, control: $0.value) }
        var legs: [Leg] = []
        var controlsAtBoundary: [Int: MovementTraffic.Control] = [:]
        var nextLine = 0
        for edge in edges.reversed() {
            let leg = edge.leg.reversed
            let start = length - edge.endDistance
            let end = length - edge.startDistance
            var previous = start
            var coordinate = leg.start
            while nextLine < lines.count && lines[nextLine].distance <= end + 1e-6 {
                let line = lines[nextLine]
                if line.distance > previous + 1e-6 && line.distance < end - 1e-6 {
                    let cut = MovementGeodesy.destination(from: leg.start, bearing: leg.departureHeading,
                                                          distance: line.distance - start)
                    legs.append(leg.slice(from: coordinate, to: cut, length: line.distance - previous))
                    coordinate = cut
                    previous = line.distance
                }
                let boundary = legs.count + (line.distance >= end - 1e-6 ? 1 : 0)
                if controlsAtBoundary[boundary] == nil || line.control.kind == .trafficSignal {
                    controlsAtBoundary[boundary] = line.control
                }
                nextLine += 1
            }
            legs.append(previous == start ? leg : leg.slice(from: coordinate, to: leg.end, length: end - previous))
        }
        return (legs, controlsAtBoundary)
    }

    mutating func updateBrakingSpeeds(multiplier: Double, deceleration: Double) {
        for index in edges.indices {
            let successor = (index + 1) % edges.count
            let cruiseLimit = min(edges[index].leg.cruiseSpeed, edges[successor].leg.cruiseSpeed) * multiplier
            edges[index].endSpeed = min(edges[index].turnLimit, cruiseLimit)
        }

        // Work backward from each turn, slower stretch and stop to find where braking must start.
        // A second pass on a closed track accounts for constraints just after the seam.
        for _ in 0..<(closed ? 2 : 1) {
            for index in edges.indices.reversed() {
                let next = index + 1
                if next == edges.count && !closed { continue }
                let successor = next % edges.count
                let edge = edges[successor]
                let brakingSpeed = sqrt(edge.endSpeed * edge.endSpeed + 2 * deceleration * edge.leg.length)
                edges[index].endSpeed = min(edges[index].endSpeed, brakingSpeed)
            }
        }
    }

    func edge(at position: Double) -> Edge {
        var lower = 0
        var upper = edges.count - 1
        while lower < upper {
            let middle = (lower + upper) / 2
            if position < edges[middle].endDistance {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return edges[lower]
    }

    private static func turnAngle(from incoming: Leg, to outgoing: Leg) -> Double {
        let turn = abs(incoming.arrivalHeading - outgoing.departureHeading)
        return min(turn, 360 - turn)
    }

    private static func turnLimit(from incoming: Leg, to outgoing: Leg, angle: Double, mode: TravelMode) -> Double {
        guard mode != .walk, angle > 12 else { return .infinity }

        let lateralAcceleration = mode == .bike ? 1.5 : 2.2
        let turnLength = min(incoming.length, outgoing.length, mode == .bike ? 5 : 12)
        let radius = turnLength / (angle * .pi / 180)
        return sqrt(lateralAcceleration * radius)
    }
}
