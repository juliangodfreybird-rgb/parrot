import Foundation

struct MovementTrack: Sendable {
    struct Leg: Sendable {
        let start: Coordinate
        let end: Coordinate
        let length: Double
        let cruiseSpeed: Double
        let departureHeading: Double
        let arrivalHeading: Double

        init(start: Coordinate, end: Coordinate, length: Double, cruiseSpeed: Double) {
            self.start = start
            self.end = end
            self.length = length
            self.cruiseSpeed = cruiseSpeed
            departureHeading = MovementGeodesy.bearing(from: start, to: end)
            arrivalHeading = (MovementGeodesy.bearing(from: end, to: start) + 180)
                .truncatingRemainder(dividingBy: 360)
        }

        var reversed: Leg {
            Leg(start: end, end: start, length: length, cruiseSpeed: cruiseSpeed)
        }
    }

    struct Edge: Sendable {
        let leg: Leg
        let startDistance: Double
        let endDistance: Double
        let endSpeed: Double
    }

    let edges: [Edge]
    let length: Double
    let passLength: Double

    init(legs: [Leg], mode: TravelMode, deceleration: Double, closed: Bool, passLength: Double) {
        self.passLength = passLength
        guard let first = legs.first, let last = legs.last else {
            edges = []
            length = 0
            return
        }

        var endSpeeds = zip(legs, legs.dropFirst()).map { Self.turnSpeed(from: $0, to: $1, mode: mode) }
        endSpeeds.append(closed ? Self.turnSpeed(from: last, to: first, mode: mode) : 0)

        // Work backward from each turn, slower stretch and stop to find where braking must start.
        // A second pass on a closed track accounts for constraints just after the seam.
        for _ in 0..<(closed ? 2 : 1) {
            for index in legs.indices.reversed() {
                let next = index + 1
                if next == legs.count && !closed { continue }
                let successor = next % legs.count
                let brakingSpeed = sqrt(pow(endSpeeds[successor], 2) + 2 * deceleration * legs[successor].length)
                endSpeeds[index] = min(endSpeeds[index], brakingSpeed)
            }
        }

        var distance = 0.0
        edges = zip(legs, endSpeeds).map { leg, endSpeed in
            let startDistance = distance
            distance += leg.length
            return Edge(leg: leg, startDistance: startDistance, endDistance: distance, endSpeed: endSpeed)
        }
        length = distance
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

    private static func turnSpeed(from incoming: Leg, to outgoing: Leg, mode: TravelMode) -> Double {
        let cruiseLimit = min(incoming.cruiseSpeed, outgoing.cruiseSpeed)
        let turn = abs(incoming.arrivalHeading - outgoing.departureHeading)
        let angle = min(turn, 360 - turn)
        guard mode != .walk, angle > 12 else { return cruiseLimit }

        let lateralAcceleration = mode == .bike ? 1.5 : 2.2
        let turnLength = min(incoming.length, outgoing.length, mode == .bike ? 5 : 12)
        let radius = turnLength / (angle * .pi / 180)
        return min(cruiseLimit, sqrt(lateralAcceleration * radius))
    }
}
