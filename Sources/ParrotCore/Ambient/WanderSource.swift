import Foundation

/// Wander: a person walking or biking around a circular area, going between
/// favourite spots (and random points), lingering at each. Deterministic for a seed.
final class WanderSource: AmbientSource {
    static let favoriteChance = 0.6
    static let minimumHop = 30.0
    static let maxAttempts = 3
    static let minimumRequestGap = 20.0
    static let strayAllowance = 0.05

    struct Destination {
        var coordinate: Coordinate
        var favorite: FavoriteSpot?
    }

    private enum Phase {
        case waiting
        case moving(Destination)
        case lingering(Destination, until: Double, nextShuffle: Double)
    }

    private struct Pending {
        var destination: Destination
        var attempts = 0
        var route: PlannedRoute?
        var inFlight: Int?
    }

    private let area: WanderArea
    private let start: Date
    private let hasPlanner: Bool
    private let legLimit: Double
    private var random: SplitMix64
    private var motion: AmbientMotion
    private var phase = Phase.waiting
    private var pending: Pending?
    private var clock = 0.0
    private var waitingShuffle = 150.0
    private var anchor: Coordinate
    private var lastRequestClock: Double?
    private var nextRequestID = 1
    private var outbox: AmbientPlanRequest?

    init(area: WanderArea, settings: MovementSettings, seed: UInt64, start: Date, hasPlanner: Bool,
         signal: SignalLevel? = nil) throws(ParrotError) {
        guard area.mode != .drive else {
            throw ParrotError(code: "wander_no_driving", message:
                "Wander is for walking or biking. Choose Walk or Bike to wander around an area.")
        }
        guard area.center.isValid else {
            throw ParrotError(code: "wander_bad_area", message: "Pick a valid spot on the map to wander around.")
        }
        var area = area
        let range = WanderArea.radiusRange
        area.radiusMeters = area.radiusMeters.isFinite
            ? min(range.upperBound, max(range.lowerBound, area.radiusMeters)) : range.lowerBound
        // Favourites outside the circle are ignored so the person never leaves the area.
        let center = area.center, radius = area.radiusMeters
        area.favorites = area.favorites.filter {
            $0.coordinate.isValid && MovementGeodesy.distance(from: center, to: $0.coordinate) <= radius
        }
        self.area = area
        self.start = start
        self.hasPlanner = hasPlanner
        legLimit = area.mode == .walk ? 1_500 : 4_000
        random = SplitMix64(state: seed ^ 0x57414E4445520001)
        anchor = area.center
        motion = AmbientMotion(mode: area.mode, at: area.center, settings: settings, seed: seed ^ 0x1234_5678, signal: signal)
    }

    // MARK: AmbientSource

    func update(settings: MovementSettings) { motion.update(settings: settings) }

    var activity: AmbientActivity? {
        let verb = area.mode == .bike ? "Biking" : "Walking"
        switch phase {
        case .waiting:
            return AmbientActivity(kind: .planning, description: "Deciding where to go next")
        case let .moving(destination):
            guard let favorite = destination.favorite else {
                return AmbientActivity(kind: .moving, description: "\(verb) around")
            }
            return AmbientActivity(kind: .moving, description: "\(verb) to \(favorite.name ?? "a favourite spot")")
        case let .lingering(destination, until, _):
            let place = destination.favorite.map { " at \($0.name ?? "a favourite spot")" } ?? ""
            return AmbientActivity(kind: .lingering, description: "Hanging out\(place)",
                                   until: start.addingTimeInterval(until))
        }
    }

    func takeRequest() -> AmbientPlanRequest? {
        defer { outbox = nil }
        return outbox
    }

    func advance(by dt: TimeInterval) -> MovementSample {
        if dt.isFinite && dt > 0 { clock += dt }
        var sample = motion.advance(by: dt, clock: clock)
        switch phase {
        case .waiting:
            if pending?.route != nil {
                startMoving()
            } else if clock >= waitingShuffle {
                // Waiting on a route (or the rate limit): keep fidgeting rather than freezing.
                shuffle()
                waitingShuffle = clock + random.uniform(in: 150...450)
            }
        case let .moving(destination):
            if sample.finished { arrive(at: destination) }
        case let .lingering(_, until, nextShuffle):
            if clock >= until {
                if pending?.route != nil {
                    startMoving()
                } else {
                    phase = .waiting
                    waitingShuffle = clock + random.uniform(in: 150...450)
                }
            } else if clock >= nextShuffle {
                shuffle()
            }
        }
        ensurePlanning()
        let limit = reportLimit
        if MovementGeodesy.distance(from: area.center, to: sample.reported) > limit {
            let bearing = MovementGeodesy.bearing(from: area.center, to: sample.reported)
            // Allow for roundoff when measuring the projected point again.
            sample.reported = MovementGeodesy.destination(from: area.center, bearing: bearing, distance: limit - 0.000_001)
        }
        sample.finished = false
        sample.progress = 0
        return sample
    }

    func deliver(_ result: Result<PlannedRoute, ParrotError>, request: Int) {
        guard var current = pending, current.inFlight == request else { return }
        current.inFlight = nil
        switch result {
        case let .success(route):
            if accepts(route) {
                var route = route
                route.mode = area.mode
                current.route = route
            } else {
                current.destination = chooseDestination(from: motion.position)
            }
        case .failure:
            current.destination = chooseDestination(from: motion.position)
        }
        pending = current
    }

    // MARK: Behaviour

    private func startMoving() {
        guard var current = pending, let route = current.route else { return }
        let connected = AmbientRoutes.prepending(motion.position, to: route)
        // The person may have shuffled while waiting for the route or the end of a linger.
        guard accepts(connected) else {
            current.route = nil
            current.destination = chooseDestination(from: motion.position)
            pending = current
            return
        }
        pending = nil
        motion.move(route: connected, speedFactor: 1, seed: random.nextSeed())
        phase = .moving(current.destination)
    }

    private func arrive(at destination: Destination) {
        let duration: Double
        if let favorite = destination.favorite {
            let weight = Double(min(5, max(1, favorite.weight)) - 1)
            let lower = 300 + weight * 150
            let upper = 900 + weight * 375
            duration = random.uniform(in: lower...upper)
        } else {
            duration = random.uniform(in: 20...240)
        }
        anchor = motion.position
        phase = .lingering(destination, until: clock + duration, nextShuffle: clock + random.uniform(in: 120...400))
        pending = nil
    }

    private func shuffle() {
        let position = motion.position
        for _ in 0..<6 {
            // Stay within a few metres of where the person settled.
            let target = MovementGeodesy.destination(
                from: anchor, bearing: random.uniform(in: 0...360), distance: random.uniform(in: 0.5...4))
            guard isInsideArea(target) else { continue }
            motion.move(route: AmbientRoutes.straight(mode: area.mode, from: position, to: target),
                        speedFactor: 0.5, seed: random.nextSeed())
            break
        }
        if case let .lingering(destination, until, _) = phase {
            phase = .lingering(destination, until: until, nextShuffle: clock + random.uniform(in: 150...450))
        }
    }

    private func ensurePlanning() {
        if case .moving = phase { return }
        let position = motion.position
        if pending == nil { pending = Pending(destination: chooseDestination(from: position)) }
        guard var current = pending, current.route == nil, current.inFlight == nil else { return }
        defer { pending = current }
        if current.attempts >= Self.maxAttempts {
            let fallback = fallbackDestination(from: position)
            current.destination = fallback
            current.route = AmbientRoutes.straight(mode: area.mode, from: position, to: fallback.coordinate)
            return
        }
        if !hasPlanner {
            current.route = AmbientRoutes.straight(mode: area.mode, from: position, to: current.destination.coordinate)
            return
        }
        if let last = lastRequestClock, clock - last < Self.minimumRequestGap { return }
        let id = nextRequestID
        nextRequestID += 1
        lastRequestClock = clock
        current.attempts += 1
        current.inFlight = id
        outbox = AmbientPlanRequest(id: id, mode: area.mode, waypoints: [position, current.destination.coordinate])
    }

    // MARK: Destinations

    func chooseDestination(from position: Coordinate) -> Destination {
        if !area.favorites.isEmpty, random.uniform() < Self.favoriteChance {
            let eligible = area.favorites.filter {
                let distance = MovementGeodesy.distance(from: position, to: $0.coordinate)
                return distance >= Self.minimumHop && distance <= legLimit
            }
            if !eligible.isEmpty {
                let total = eligible.reduce(0.0) { $0 + Double(min(5, max(1, $1.weight))) }
                var pick = random.uniform() * total
                for favorite in eligible {
                    pick -= Double(min(5, max(1, favorite.weight)))
                    if pick <= 0 { return Destination(coordinate: favorite.coordinate, favorite: favorite) }
                }
                if let last = eligible.last { return Destination(coordinate: last.coordinate, favorite: last) }
            }
        }
        for _ in 0..<40 {
            // Uniform over the ring around the person, kept only when inside the circle.
            let distance = (random.uniform() * (legLimit * legLimit - Self.minimumHop * Self.minimumHop)
                + Self.minimumHop * Self.minimumHop).squareRoot()
            let point = MovementGeodesy.destination(
                from: position, bearing: random.uniform(in: 0...360), distance: distance)
            if isInsideArea(point) { return Destination(coordinate: point, favorite: nil) }
        }
        return shortHop(from: position)
    }

    private func fallbackDestination(from position: Coordinate) -> Destination {
        let near = area.favorites
            .map { ($0, MovementGeodesy.distance(from: position, to: $0.coordinate)) }
            .filter { $0.1 >= Self.minimumHop && $0.1 <= legLimit }
            .min { $0.1 < $1.1 }
        if let near { return Destination(coordinate: near.0.coordinate, favorite: near.0) }
        return shortHop(from: position)
    }

    private func shortHop(from position: Coordinate) -> Destination {
        let longest = min(legLimit, max(Self.minimumHop, area.radiusMeters))
        for _ in 0..<24 {
            let point = MovementGeodesy.destination(
                from: position, bearing: random.uniform(in: 0...360),
                distance: random.uniform(in: Self.minimumHop...longest))
            if isInsideArea(point) { return Destination(coordinate: point, favorite: nil) }
        }
        // Step toward the middle of the circle.
        let toCenter = MovementGeodesy.bearing(from: position, to: area.center)
        let distance = MovementGeodesy.distance(from: position, to: area.center)
        let point = distance >= 5 ? area.center
            : MovementGeodesy.destination(from: position, bearing: toCenter + 180, distance: 10)
        return Destination(coordinate: point, favorite: nil)
    }

    private func isInsideArea(_ point: Coordinate) -> Bool {
        MovementGeodesy.distance(from: area.center, to: point) <= area.radiusMeters
    }

    private var reportLimit: Double { area.radiusMeters * (1 + Self.strayAllowance) }

    private func accepts(_ route: PlannedRoute) -> Bool {
        guard route.path.count >= 2, let end = route.path.last, end.isValid, isInsideArea(end),
              route.distanceMeters <= legLimit * 3 else { return false }
        // The circle is geodesically convex, so the path and its connector stay
        // within the limit whenever both endpoints of every edge do.
        let limit = reportLimit
        return route.path.allSatisfy {
            $0.isValid && MovementGeodesy.distance(from: area.center, to: $0) <= limit
        }
    }
}
