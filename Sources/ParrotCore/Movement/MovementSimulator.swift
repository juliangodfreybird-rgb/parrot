import Foundation

public struct MovementSimulator: Sendable {
    private static let stepsPerSecond = 20
    private static let step = 1.0 / Double(stepsPerSecond)

    private struct Motion {
        var position = 0.0
        var speed = 0.0
        var distance = 0.0
        var reversed = false
        var finished = false
        var pass: UInt64 = 0
        var nextControl = 0
        var waitRemaining = 0.0
    }

    private var settings: MovementSettings
    private var speedMultiplier: Double
    private let mode: TravelMode
    private let start: Coordinate
    private let end: Coordinate
    private var forward: MovementTrack
    private var reverse: MovementTrack?
    private let acceleration: Double
    private let deceleration: Double
    private let driftDeviation: Double
    private let driverStyle: Double
    private let trafficSeed: UInt64
    private var motion = Motion()
    private var noise = Noise()
    private var random: SplitMix64
    private var signal: MovementSignal
    private var elapsed = 0.0
    private var elapsedRoundingError = 0.0
    private var completedSteps = 0

    public init(route: PlannedRoute, settings: MovementSettings, seed: UInt64) {
        self.settings = settings
        speedMultiplier = Self.multiplier(for: settings.speedPercent)
        mode = route.mode
        random = SplitMix64(state: seed)
        trafficSeed = seed ^ 0xBF58476D1CE4E5B9
        var driverRandom = SplitMix64(state: seed ^ 0x9E3779B97F4A7C15)
        driverStyle = driverRandom.uniform()
        switch route.mode {
        case .walk: (acceleration, deceleration, driftDeviation) = (0.5, 0.5, 2.5)
        case .bike: (acceleration, deceleration, driftDeviation) = (1.0, 1.0, 2.5)
        case .drive: (acceleration, deceleration, driftDeviation) = (2.0, 3.0, 3.5)
        }

        let path = route.path.contains(where: \.isValid) ? route.path : route.waypoints
        start = path.first(where: \.isValid) ?? Coordinate(latitude: 0, longitude: 0)
        end = path.last(where: \.isValid) ?? start
        let cruiseLimit = route.mode.defaultSpeedMps * 1.09
        var legs: [MovementTrack.Leg] = []
        var boundaries = [0]
        let segments = route.segments.sorted { $0.startIndex < $1.startIndex }
        var segmentIndex = 0
        var passLength = 0.0
        for index in path.indices.dropLast() {
            defer { boundaries.append(legs.count) }
            let a = path[index]
            let b = path[index + 1]
            guard a.isValid, b.isValid else { continue }
            let length = MovementGeodesy.distance(from: a, to: b)
            guard length > 0 else { continue }
            while segmentIndex < segments.count && index >= segments[segmentIndex].endIndex {
                segmentIndex += 1
            }
            let segment = segmentIndex < segments.count && segments[segmentIndex].startIndex <= index
                ? segments[segmentIndex] : nil
            var speed = cruiseLimit
            if route.mode == .drive {
                if let limit = segment?.speedLimitMps, limit.isFinite, limit > 0 {
                    speed = limit + (segment?.isMajorRoad == true ? MovementTrack.maximumDrivingOverage : 0)
                } else if let typical = segment?.typicalSpeedMps, typical.isFinite, typical > 0 {
                    speed = typical
                } else {
                    speed = route.mode.defaultSpeedMps
                }
            }
            legs.append(MovementTrack.Leg(start: a, end: b, length: length, cruiseSpeed: speed, segment: segment))
            passLength += length
        }

        var controlsAtBoundary: [Int: TrafficControl.Kind] = [:]
        for control in route.trafficControls {
            guard boundaries.indices.contains(control.pathIndex) else { continue }
            switch (mode, control.kind) {
            case (.walk, .stopSign), (.bike, .pedestrianCrossing), (.drive, .pedestrianCrossing):
                continue
            default: break
            }
            let boundary = boundaries[control.pathIndex]
            if controlsAtBoundary[boundary] == nil || control.kind == .trafficSignal {
                controlsAtBoundary[boundary] = control.kind
            }
        }
        let seamLength = MovementGeodesy.distance(from: end, to: start)
        let closed = settings.repeatMode == .loop && !legs.isEmpty && seamLength <= 30
        // Close nearby endpoints with a short connector so repeating never teleports.
        // Open loops retrace their path before starting another forward pass.
        if closed && seamLength > 0 {
            legs.append(MovementTrack.Leg(start: end, end: start, length: seamLength, cruiseSpeed: cruiseLimit))
        }
        forward = MovementTrack(
            legs: legs, mode: route.mode, deceleration: deceleration, closed: closed, passLength: passLength,
            speedMultiplier: speedMultiplier, controlsAtBoundary: controlsAtBoundary
        )
        if settings.repeatMode != .once && !closed && !legs.isEmpty {
            reverse = MovementTrack(
                legs: legs.reversed().map(\.reversed), mode: route.mode, deceleration: deceleration,
                closed: false, passLength: passLength, speedMultiplier: speedMultiplier,
                controlsAtBoundary: Dictionary(uniqueKeysWithValues: controlsAtBoundary.map { (legs.count - $0.key, $0.value) })
            )
        } else {
            reverse = nil
        }
        signal = MovementSignal(setting: settings.signal, estimate: legs.first?.segment?.signalEstimate, seed: seed)
        motion.finished = legs.isEmpty && settings.repeatMode == .once
    }

    public mutating func update(settings: MovementSettings) {
        self.settings.speedPercent = settings.speedPercent
        self.settings.gpsWobble = settings.gpsWobble
        self.settings.signal = settings.signal
        // Finish any partial physics step with the settings that started it.
        if elapsed - Double(completedSteps) * Self.step <= 1e-10 {
            applySpeedChange()
        }
    }

    private static func multiplier(for percent: Int) -> Double {
        let range = MovementSettings.speedPercentRange
        return Double(min(range.upperBound, max(range.lowerBound, percent))) / 100
    }

    private mutating func applySpeedChange() {
        let multiplier = Self.multiplier(for: settings.speedPercent)
        guard multiplier != speedMultiplier else { return }
        speedMultiplier = multiplier
        forward.updateBrakingSpeeds(multiplier: multiplier, deceleration: deceleration)
        reverse?.updateBrakingSpeeds(multiplier: multiplier, deceleration: deceleration)
    }

    public mutating func advance(by dt: TimeInterval) -> MovementSample {
        if dt.isFinite && dt > 0 {
            // Keep the integration grid fixed even when callers use different tick sizes.
            let increment = dt - elapsedRoundingError
            let updatedElapsed = elapsed + increment
            elapsedRoundingError = (updatedElapsed - elapsed) - increment
            elapsed = updatedElapsed
        }

        var remainder = elapsed - Double(completedSteps) * Self.step
        while remainder + 1e-10 >= Self.step {
            let next = nextNoise(using: &random)
            motion = advanceMotion(motion, by: Self.step, variation: next.speed)
            noise = next
            completedSteps += 1
            if completedSteps.isMultiple(of: Self.stepsPerSecond) {
                updateSignal(at: completedSteps / Self.stepsPerSecond)
            }
            applySpeedChange()
            remainder = elapsed - Double(completedSteps) * Self.step
        }

        guard remainder > 1e-10 else { return sample(motion: motion, noise: noise) }
        // Sample a partial step without committing it or consuming its random draws.
        var nextRandom = random
        let next = nextNoise(using: &nextRandom)
        let partial = advanceMotion(motion, by: remainder, variation: next.speed)
        let drift = noise.interpolated(to: next, fraction: remainder / Self.step)
        return sample(motion: partial, noise: drift)
    }

    private func advanceMotion(_ current: Motion, by duration: Double, variation: Double) -> Motion {
        guard !current.finished, forward.length > 0 else { return current }
        var motion = current
        var time = duration
        while time > 1e-12 {
            let track = motion.reversed ? (reverse ?? forward) : forward
            if motion.waitRemaining > 0 {
                let waiting = min(time, motion.waitRemaining)
                motion.waitRemaining -= waiting
                time -= waiting
                if motion.waitRemaining > 0 { break }
            }
            if motion.position == track.length {
                if finishPass(&motion) { break }
                continue
            }
            if time <= 1e-12 { break }

            let edge = track.edge(at: motion.position)
            let remaining = edge.endDistance - motion.position
            let preferred = preferredSpeed(on: edge.leg, variation: variation)
            let endSpeed = brakingSpeed(on: track, at: edge, motion: motion, variation: variation)
            let speed = motion.speed
            var rate = min(acceleration, max(-deceleration, (preferred - speed) / 0.75))
            var eventDistance = remaining
            let brakingMargin = remaining - (speed * speed - endSpeed * endSpeed) / (2 * deceleration)
            let tolerance = min(1e-8, remaining * 1e-7)

            // During a constant acceleration phase, v² changes linearly with distance.
            // Find the exact point where the planned acceleration meets the braking curve.
            if brakingMargin <= tolerance && speed > 0 {
                rate = -deceleration
            } else if rate > -deceleration {
                eventDistance = min(remaining, brakingMargin / (1 + rate / deceleration))
            }

            let available = rate < 0 ? min(time, speed / -rate) : time
            let travel = (speed + rate * available / 2) * available
            if travel + tolerance < eventDistance {
                motion.position += travel
                motion.distance += travel
                motion.speed = max(0, speed + rate * available)
                break
            }

            let eventSpeed = sqrt(max(0, speed * speed + 2 * rate * eventDistance))
            let averageSpeed = (speed + eventSpeed) / 2
            time -= averageSpeed > 0 ? eventDistance / averageSpeed : available
            motion.distance += eventDistance
            motion.speed = eventSpeed
            if eventDistance < remaining {
                motion.position += eventDistance
                continue
            }

            motion.position = edge.endDistance
            if motion.nextControl < track.controls.count {
                let control = track.controls[motion.nextControl]
                if control.distance == motion.position {
                    motion.nextControl += 1
                    let decision = control.decision(mode: mode, seed: trafficSeed, pass: motion.pass)
                    if decision.wait > 0 {
                        motion.speed = 0
                        motion.waitRemaining = decision.wait
                    }
                }
            }
            if motion.position == track.length && motion.waitRemaining == 0 && finishPass(&motion) { break }
        }
        return motion
    }

    private func finishPass(_ motion: inout Motion) -> Bool {
        if settings.repeatMode == .once {
            motion.speed = 0
            motion.finished = true
            return true
        }
        if reverse != nil {
            motion.speed = 0
            motion.reversed.toggle()
        }
        motion.position = 0
        motion.nextControl = 0
        motion.pass &+= 1
        return false
    }

    private func preferredSpeed(on leg: MovementTrack.Leg, variation: Double) -> Double {
        if mode == .drive, let limit = leg.drivingLimit {
            let style = min(1, max(0, driverStyle + 3 * variation))
            let speed = leg.segment?.isMajorRoad == true
                ? limit + MovementTrack.maximumDrivingOverage * style
                : limit * (0.9 + 0.1 * style)
            return speed * speedMultiplier
        }
        let nominalSpeed = mode == .drive ? leg.cruiseSpeed : mode.defaultSpeedMps
        return min(leg.cruiseSpeed, nominalSpeed * (1 + variation)) * speedMultiplier
    }

    private func brakingSpeed(on track: MovementTrack, at edge: MovementTrack.Edge,
                              motion: Motion, variation: Double) -> Double {
        let stoppingDistance = motion.speed * motion.speed / (2 * deceleration)
        // Include nearby downstream controls even if the first light is green. Keep
        // enough distance in reserve for acceleration before the next physics step.
        let lookAhead = motion.position + max(25, stoppingDistance + 2 * motion.speed + 5)
        var limit = edge.endSpeed

        func considerControls(from index: Int, offset: Double, pass: UInt64) {
            for control in track.controls[index...] {
                let distance = control.distance + offset
                if distance > lookAhead { break }
                let decision = control.decision(mode: mode, seed: trafficSeed, pass: pass)
                let speed: Double
                if decision.wait > 0 {
                    speed = 0
                } else if let fraction = decision.speedFraction {
                    speed = preferredSpeed(on: track.edges[control.endEdgeIndex].leg, variation: variation) * fraction
                } else {
                    continue
                }
                limit = min(limit, sqrt(speed * speed + 2 * deceleration * max(0, distance - edge.endDistance)))
            }
        }

        considerControls(from: motion.nextControl, offset: 0, pass: motion.pass)
        if track.closed, lookAhead > track.length {
            considerControls(from: 0, offset: track.length, pass: motion.pass &+ 1)
        }
        return limit
    }

    private func edge(for motion: Motion) -> MovementTrack.Edge? {
        let track = motion.reversed ? (reverse ?? forward) : forward
        return track.edges.isEmpty ? nil : track.edge(at: motion.position)
    }

    private func coordinate(for motion: Motion, edge: MovementTrack.Edge?) -> Coordinate {
        if motion.finished { return end }
        guard let edge else { return start }
        if motion.position == edge.endDistance { return edge.leg.end }
        return MovementGeodesy.destination(
            from: edge.leg.start, bearing: edge.leg.departureHeading, distance: motion.position - edge.startDistance
        )
    }

    private func heading(for motion: Motion, at onPath: Coordinate, edge: MovementTrack.Edge?) -> Double {
        guard let edge else { return 0 }
        return motion.finished || onPath == edge.leg.end
            ? edge.leg.arrivalHeading : MovementGeodesy.bearing(from: onPath, to: edge.leg.end)
    }

    private func reportedCoordinate(at onPath: Coordinate, heading: Double, noise: Noise) -> Coordinate {
        guard settings.gpsWobble else { return onPath }
        let multiplier = signal.wobbleMultiplier
        let east = noise.east * multiplier
        let north = noise.north * multiplier
        guard mode == .drive else { return MovementGeodesy.offset(from: onPath, east: east, north: north) }

        let radians = heading * .pi / 180
        let headingEast = sin(radians)
        let headingNorth = cos(radians)
        let along = min(8, max(-8, east * headingEast + north * headingNorth))
        let across = min(3, max(-3, east * headingNorth - north * headingEast))
        return MovementGeodesy.offset(from: onPath, east: along * headingEast + across * headingNorth,
                                     north: along * headingNorth - across * headingEast)
    }

    private mutating func updateSignal(at tick: Int) {
        let edge = edge(for: motion)
        signal.advance(to: tick, setting: settings.signal, estimate: edge?.leg.segment?.signalEstimate)
        let onPath = coordinate(for: motion, edge: edge)
        let fix = reportedCoordinate(at: onPath, heading: heading(for: motion, at: onPath, edge: edge), noise: noise)
        signal.captureFix(at: tick, coordinate: fix)
    }

    private func sample(motion: Motion, noise: Noise) -> MovementSample {
        let edge = edge(for: motion)
        let onPath = coordinate(for: motion, edge: edge)
        let heading = heading(for: motion, at: onPath, edge: edge)
        let progress = motion.finished ? 1 : edge.map { _ in min(1, motion.position / forward.passLength) } ?? 0

        let held = signal.heldFix(at: elapsed)
        return MovementSample(
            onPath: onPath, reported: held ?? reportedCoordinate(at: onPath, heading: heading, noise: noise),
            speedMps: motion.speed, headingDegrees: heading, progress: progress,
            distanceCoveredMeters: motion.distance, elapsed: elapsed, finished: motion.finished,
            speedLimitMps: edge?.leg.segment?.speedLimitMps, signalLevel: signal.level, lagging: held != nil
        )
    }

    private func nextNoise(using random: inout SplitMix64) -> Noise {
        let usesLimit = mode == .drive && edge(for: motion)?.leg.drivingLimit != nil
        let speed = Noise.step(noise.speed, deviation: 0.045, correlationTime: usesLimit ? 35 : 8, using: &random)

        let east = Noise.step(noise.east, deviation: driftDeviation, correlationTime: 12, using: &random)
        let north = Noise.step(noise.north, deviation: driftDeviation, correlationTime: 12, using: &random)
        let radius = hypot(east, north)
        let scale = radius > 15 ? 15 / radius : 1
        return Noise(speed: min(0.09, max(-0.09, speed)), east: east * scale, north: north * scale)
    }

    private struct Noise {
        var speed = 0.0
        var east = 0.0
        var north = 0.0

        static func step(
            _ value: Double, deviation: Double, correlationTime: Double, using random: inout SplitMix64
        ) -> Double {
            let decay = exp(-MovementSimulator.step / correlationTime)
            return decay * value + deviation * sqrt(1 - decay * decay) * random.normal()
        }

        func interpolated(to next: Noise, fraction: Double) -> Noise {
            Noise(
                speed: speed + (next.speed - speed) * fraction,
                east: east + (next.east - east) * fraction,
                north: north + (next.north - north) * fraction
            )
        }
    }
}

struct SplitMix64 {
    var state: UInt64

    mutating func uniform() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return (Double(value >> 11) + 0.5) * 0x1p-53
    }

    mutating func interval(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(uniform() * Double(range.count))
    }

    mutating func normal() -> Double {
        sqrt(-2 * log(uniform())) * cos(2 * .pi * uniform())
    }
}
