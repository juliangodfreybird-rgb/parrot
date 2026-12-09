import Foundation

/// An open-ended movement generator that RoutePlayer drives with the same tick,
/// delivery and fence machinery it uses for routes. Owned by the player actor.
protocol AmbientSource: AnyObject {
    /// Advances simulated time and returns the sample for that moment. Never finished.
    func advance(by dt: TimeInterval) -> MovementSample
    func update(settings: MovementSettings)
    var activity: AmbientActivity? { get }
}

enum AmbientFactory {
    static func make(
        plan: AmbientPlan, settings: MovementSettings, seed: UInt64, start: Date,
        signal: SignalLevel? = nil, startingAt entry: Coordinate? = nil
    ) throws(ParrotError) -> any AmbientSource {
        switch plan {
        case let .wander(area):
            try WanderSource(area: area, settings: settings, seed: seed, start: start,
                              signal: signal, startingAt: entry)
        case let .house(area):
            try HouseSource(area: area, settings: settings, seed: seed, start: start, signal: signal, startingAt: entry)
        }
    }
}

/// Plays one stretch at a time through the existing MovementSimulator, so speeds,
/// acceleration, wobble, signal lag and traffic controls all behave as on a route.
/// A stationary or finished simulator is a "hold": the person stays put with wobble.
struct AmbientMotion {
    private var simulator: MovementSimulator
    private let mode: TravelMode
    private var userSettings: MovementSettings
    private var speedFactor = 1.0
    private var distanceBase = 0.0
    private var lastSimDistance = 0.0
    private(set) var position: Coordinate
    private(set) var lastSample: MovementSample?
    /// Signal for stretches that have no estimate of their own (shuffles, holds, straight hops).
    private var baseSignal: SignalLevel?
    private var holding = true
    /// While stationary the reported point is held constant, with a rare small GPS re-fix.
    private var rng: SplitMix64
    private var held: Coordinate?
    private var nextRefix = 0.0
    private var refixOnFirstHold = false
    var refixInterval: ClosedRange<Double> = 60...300
    var refixMeters: ClosedRange<Double> = 1...5
    /// Weak signal makes re-fixes a little bigger and more frequent (off at night).
    var weakSignalSensitive = true

    init(mode: TravelMode, at position: Coordinate, settings: MovementSettings, seed: UInt64,
         signal: SignalLevel? = nil) {
        self.mode = mode
        baseSignal = signal
        rng = SplitMix64(state: seed ^ 0x5245_4649_5800_0001)
        userSettings = settings
        self.position = position
        simulator = AmbientMotion.holdSimulator(
            mode: mode, at: position, settings: settings, factor: 1, seed: seed, signal: signal)
    }

    mutating func useCalmRefixes() {
        refixInterval = 120...300
        refixMeters = 1...4
        weakSignalSensitive = false
    }

    /// Stay where we are (finished simulator: holds with wobble and signal lag).
    mutating func hold(seed: UInt64, refixImmediately: Bool = false) {
        if refixImmediately { held = nil }
        refixOnFirstHold = refixImmediately
        begin(AmbientMotion.holdSimulator(mode: mode, at: position, settings: userSettings, factor: 1, seed: seed, signal: baseSignal),
              factor: 1, holding: true)
    }

    mutating func move(route: PlannedRoute, speedFactor: Double, seed: UInt64, useWalkingSpeedLimits: Bool = false) {
        let settings = AmbientMotion.effective(userSettings, factor: speedFactor)
        var route = route
        if let known = route.segments.last(where: { $0.signalEstimate != nil })?.signalEstimate { baseSignal = known }
        if let baseSignal {
            for index in route.segments.indices where route.segments[index].signalEstimate == nil {
                route.segments[index].signalEstimate = baseSignal
            }
        }
        held = nil
        begin(MovementSimulator(route: route, settings: settings, seed: seed,
                                useWalkingSpeedLimits: useWalkingSpeedLimits), factor: speedFactor, holding: false)
    }

    mutating func update(settings: MovementSettings) {
        userSettings = settings
        simulator.update(settings: holding
            ? AmbientMotion.holdSettings(settings, factor: speedFactor, signal: baseSignal)
            : AmbientMotion.effective(settings, factor: speedFactor))
    }

    /// `clock` is the session's simulated seconds, which replaces the simulator's own.
    mutating func advance(by dt: TimeInterval, clock: TimeInterval) -> MovementSample {
        var sample = simulator.advance(by: dt)
        position = sample.onPath
        lastSimDistance = sample.distanceCoveredMeters
        sample.distanceCoveredMeters += distanceBase
        sample.elapsed = clock
        if sample.finished { rest(&sample, clock: clock) } else { held = nil }
        lastSample = sample
        return sample
    }

    /// Resting: the reported position stays exactly the same, apart from a rare re-fix that
    /// jumps it a few metres (a bit bigger and more often at weak signal).
    private mutating func rest(_ sample: inout MovementSample, clock: Double) {
        let weak = weakSignalSensitive && sample.signalLevel <= .two
        func interval(_ rng: inout SplitMix64, _ range: ClosedRange<Double>) -> Double {
            rng.uniform(in: range) * (weak ? 0.6 : 1)
        }
        if userSettings.gpsWobble, refixOnFirstHold || (held != nil && clock >= nextRefix) {
            let meters = min(refixMeters.upperBound * (weak ? 1.3 : 1), rng.uniform(in: refixMeters) * (weak ? 1.3 : 1))
            held = MovementGeodesy.destination(from: sample.onPath, bearing: rng.uniform(in: 0...360), distance: meters)
            nextRefix = clock + interval(&rng, refixInterval)
        } else if held == nil {
            held = sample.reported
            nextRefix = clock + interval(&rng, refixInterval)
        }
        refixOnFirstHold = false
        if let held { sample.reported = held }
    }

    private mutating func begin(_ next: MovementSimulator, factor: Double, holding: Bool) {
        self.holding = holding
        distanceBase += lastSimDistance
        lastSimDistance = 0
        simulator = next
        speedFactor = factor
    }

    /// A hold has no stretch to estimate from, so automatic signal uses the last known level.
    private static func holdSettings(_ settings: MovementSettings, factor: Double, signal: SignalLevel?) -> MovementSettings {
        var result = effective(settings, factor: factor)
        if case .auto = result.signal, let signal { result.signal = .manual(signal) }
        return result
    }

    private static func effective(_ settings: MovementSettings, factor: Double) -> MovementSettings {
        var result = settings
        result.repeatMode = .once
        let range = MovementSettings.speedPercentRange
        let user = min(range.upperBound, max(range.lowerBound, settings.speedPercent))
        result.speedPercent = min(range.upperBound, max(range.lowerBound, Int((Double(user) * factor).rounded())))
        return result
    }

    private static func holdSimulator(
        mode: TravelMode, at position: Coordinate, settings: MovementSettings, factor: Double, seed: UInt64,
        signal: SignalLevel?
    ) -> MovementSimulator {
        let route = PlannedRoute(
            mode: mode, waypoints: [position, position], path: [position, position],
            segments: [RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: nil, roadKind: .footpath,
                                    signalEstimate: signal)],
            distanceMeters: 0, expectedDuration: 0, source: .straightLine
        )
        return MovementSimulator(route: route, settings: holdSettings(settings, factor: factor, signal: signal), seed: seed)
    }
}

extension SplitMix64 {
    mutating func uniform(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + uniform() * (range.upperBound - range.lowerBound)
    }

    mutating func nextSeed() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        return state ^ (state >> 29)
    }
}

enum AmbientRoutes {
    /// A two-point straight route (House shuffles and stationary signal sampling).
    static func straight(mode: TravelMode, from a: Coordinate, to b: Coordinate) -> PlannedRoute {
        straight(mode: mode, points: [a, b])
    }

    static func straight(mode: TravelMode, points: [Coordinate]) -> PlannedRoute {
        let distance = zip(points, points.dropFirst()).reduce(0.0) {
            $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
        }
        let kind: RoadKind = mode == .walk ? .footpath : .urbanStreet
        return PlannedRoute(
            mode: mode, waypoints: [points[0], points[points.count - 1]], path: points,
            segments: [RouteSegment(startIndex: 0, endIndex: points.count - 1, typicalSpeedMps: nil, roadKind: kind)],
            distanceMeters: distance, expectedDuration: distance / mode.defaultSpeedMps, source: .straightLine
        )
    }

}
