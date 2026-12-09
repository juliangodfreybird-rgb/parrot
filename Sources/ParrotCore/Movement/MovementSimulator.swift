import Foundation

public struct MovementSimulator: Sendable {
    private static let stepsPerSecond = 20
    private static let step = 1.0 / Double(stepsPerSecond)
    private static let stopWobbleTaper = 16.0
    private static let bendWobbleBlend = 12.0
    /// Maximum radial drift in metres for a fresh walking or biking fix, including signal amplification.
    private static let walkingWobbleLimit = 8.5

    private struct Creep {
        let endDistance: Double
        let speed: Double
    }

    private struct Motion {
        var position = 0.0
        var speed = 0.0
        var distance = 0.0
        var reversed = false
        var finished = false
        var pass: UInt64 = 0
        var nextControl = 0
        var waitRemaining = 0.0
        var lastStopDistance: Double?
        var creep: Creep?
    }

    private struct DrivingStop {
        let line: Coordinate
        let heading: Double
        let remaining: Double

        func forwardDistance(to coordinate: Coordinate) -> Double {
            MovementGeodesy.forwardDistance(from: line, to: coordinate, heading: heading)
        }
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
    private let expectedDuration: TimeInterval
    private var motion = Motion()
    private var noise = Noise()
    private var random: SplitMix64
    private var signal: MovementSignal
    private var majorLag: MovementSimulatorLag
    private var elapsed = 0.0
    private var elapsedRoundingError = 0.0
    private var completedSteps = 0

    public init(route: PlannedRoute, settings: MovementSettings, seed: UInt64) {
        self.init(route: route, settings: settings, seed: seed, useWalkingSpeedLimits: false)
    }

    init(route: PlannedRoute, settings: MovementSettings, seed: UInt64, useWalkingSpeedLimits: Bool) {
        self.settings = settings
        speedMultiplier = Self.multiplier(for: settings.speedPercent)
        mode = route.mode
        random = SplitMix64(state: seed)
        trafficSeed = seed ^ 0xBF58476D1CE4E5B9
        expectedDuration = route.expectedDuration
        majorLag = MovementSimulatorLag(expectedDuration: route.expectedDuration, seed: seed)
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
        var pathDistances = [0.0]
        let segments = route.segments.sorted { $0.startIndex < $1.startIndex }
        var segmentIndex = 0
        var passLength = 0.0
        for index in path.indices.dropLast() {
            defer { pathDistances.append(passLength) }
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
            } else if useWalkingSpeedLimits, let typical = segment?.typicalSpeedMps {
                speed = min(cruiseLimit, typical)
            }
            legs.append(MovementTrack.Leg(start: a, end: b, length: length, cruiseSpeed: speed, segment: segment))
            passLength += length
        }

        let seamLength = MovementGeodesy.distance(from: end, to: start)
        let closed = settings.repeatMode == .loop && !legs.isEmpty && seamLength <= 30
        let retraces = settings.repeatMode != .once && !closed && !legs.isEmpty
        let stopRules = StopSignRule.rules(in: route)
        let nodeIndices = MovementTraffic.nodeIndices(in: route)
        var outboundLines: [Double: MovementTraffic.Control] = [:]
        var returnLines: [Double: MovementTraffic.Control] = [:]
        var intersections: [Double] = []
        for control in route.trafficControls {
            guard pathDistances.indices.contains(control.pathIndex) else { continue }
            switch (mode, control.kind) {
            case (.walk, .stopSign), (.bike, .pedestrianCrossing), (.drive, .pedestrianCrossing):
                continue
            default: break
            }
            let rule = control.kind == .stopSign ? stopRules[control.pathIndex] ?? .both : .both
            let behavior = MovementTraffic.Control(kind: control.kind, isAllWay: rule.isAllWay)
            let position = pathDistances[control.pathIndex]
            let isNode = nodeIndices.contains(control.pathIndex)
            // Older routes store the outbound line instead of the intersection node.
            intersections.append(isNode ? position : min(passLength, position + MovementTraffic.stopLineSetback))
            let lines = MovementTraffic.approachLines(at: position,
                isNode: isNode, rule: rule, pathLength: passLength)
            if let line = lines.outbound, outboundLines[line] == nil || control.kind == .trafficSignal {
                outboundLines[line] = behavior
            }
            if retraces, let line = lines.returning {
                let distance = passLength - line
                if returnLines[distance] == nil || control.kind == .trafficSignal {
                    returnLines[distance] = behavior
                }
            }
        }
        if mode == .drive {
            outboundLines = MovementTraffic.withQueueRoom(outboundLines, intersections: intersections)
            returnLines = MovementTraffic.withQueueRoom(returnLines, intersections: intersections.map { passLength - $0 })
        }
        // Close nearby endpoints with a short connector so repeating never teleports.
        // Open loops retrace their path before starting another forward pass.
        if closed && seamLength > 0 {
            legs.append(MovementTrack.Leg(start: end, end: start, length: seamLength, cruiseSpeed: cruiseLimit))
        }
        let approach = MovementTrack.approach(legs: legs, lines: outboundLines)
        forward = MovementTrack(
            legs: approach.legs, mode: route.mode, deceleration: deceleration, closed: closed, passLength: passLength,
            speedMultiplier: speedMultiplier, controlsAtBoundary: approach.controlsAtBoundary
        )
        if retraces {
            let approach = MovementTrack.approach(legs: legs.reversed().map(\.reversed), lines: returnLines)
            reverse = MovementTrack(
                legs: approach.legs, mode: route.mode, deceleration: deceleration, closed: false,
                passLength: passLength, speedMultiplier: speedMultiplier, controlsAtBoundary: approach.controlsAtBoundary
            )
        } else {
            reverse = nil
        }
        signal = MovementSignal(setting: settings.signal, estimate: legs.first?.segment?.signalEstimate, seed: seed)
        motion.finished = legs.isEmpty && settings.repeatMode == .once
        scheduleMajorLag(at: 0)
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
        advance(by: dt, writeInFlight: false, phoneTick: false, lastFix: nil)
    }

    mutating func advancePhoneTick(writeInFlight: Bool, lastFix: Coordinate?) -> MovementSample {
        advance(by: 1, writeInFlight: writeInFlight, phoneTick: true, lastFix: lastFix)
    }

    private mutating func advance(by dt: TimeInterval, writeInFlight: Bool,
                                  phoneTick: Bool, lastFix: Coordinate?) -> MovementSample {
        if dt.isFinite && dt > 0 {
            // Keep the integration grid fixed even when callers use different tick sizes.
            let increment = dt - elapsedRoundingError
            let updatedElapsed = elapsed + increment
            elapsedRoundingError = (updatedElapsed - elapsed) - increment
            elapsed = updatedElapsed
        }

        let previousPass = motion.pass
        let wasFinished = motion.finished
        var remainder = elapsed - Double(completedSteps) * Self.step
        while remainder + 1e-10 >= Self.step {
            let next = nextNoise(using: &random)
            motion = advanceMotion(motion, by: Self.step, variation: next.speed)
            noise = next
            completedSteps += 1
            if completedSteps.isMultiple(of: Self.stepsPerSecond) {
                updateSignal(at: completedSteps / Self.stepsPerSecond, canStartSpike: !writeInFlight,
                             lastWrittenFix: lastFix)
            }
            applySpeedChange()
            remainder = elapsed - Double(completedSteps) * Self.step
        }

        if motion.pass != previousPass {
            ParrotLog.write(.route, "Simulator completed route pass=\(motion.pass) repeat=\(settings.repeatMode)", level: .debug)
        }
        if motion.finished && !wasFinished {
            ParrotLog.write(.route, "Simulator reached route end", level: .debug)
        }
        guard remainder > 1e-10 else { return sample(motion: motion, noise: noise, phoneTick: phoneTick) }
        // Sample a partial step without committing it or consuming its random draws.
        var nextRandom = random
        let next = nextNoise(using: &nextRandom)
        let partial = advanceMotion(motion, by: remainder, variation: next.speed)
        let drift = noise.interpolated(to: next, fraction: remainder / Self.step)
        return sample(motion: partial, noise: drift, phoneTick: phoneTick)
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
            let control = track.controls.indices.contains(motion.nextControl) ? track.controls[motion.nextControl] : nil
            let decision = control.map { trafficDecision(for: $0, on: track, pass: motion.pass) }
            let controlDistance = control.map { $0.distance + (decision?.stopOffset ?? 0) } ?? .infinity
            let eventPosition = min(edge.endDistance, controlDistance, motion.creep?.endDistance ?? .infinity)
            let remaining = eventPosition - motion.position
            let preferred = min(preferredSpeed(on: edge.leg, variation: variation), motion.creep?.speed ?? .infinity)
            let endSpeed = brakingSpeed(on: track, at: edge, to: eventPosition, motion: motion, variation: variation)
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

            motion.position = eventPosition
            if motion.creep?.endDistance == eventPosition { motion.creep = nil }
            if eventPosition == controlDistance, let control, let decision {
                motion.nextControl += 1
                if decision.wait > 0 {
                    motion.speed = 0
                    motion.waitRemaining = decision.stationaryTime
                    motion.lastStopDistance = motion.distance
                    if let speed = decision.creepSpeed {
                        let end = decision.creepDistance.map { min(control.distance, eventPosition + $0) }
                            ?? control.distance
                        motion.creep = Creep(endDistance: end, speed: speed)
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

    private func trafficDecision(for control: MovementTraffic, on track: MovementTrack, pass: UInt64)
        -> MovementTraffic.Decision {
        control.decision(mode: mode, seed: trafficSeed, pass: pass,
                         roadKind: track.edges[control.endEdgeIndex].leg.segment?.roadKind)
    }

    private func brakingSpeed(on track: MovementTrack, at edge: MovementTrack.Edge, to endDistance: Double,
                              motion: Motion, variation: Double) -> Double {
        let stoppingDistance = motion.speed * motion.speed / (2 * deceleration)
        // Include nearby downstream controls even if the first light is green. Keep
        // enough distance in reserve for acceleration before the next physics step.
        let lookAhead = motion.position + max(25, stoppingDistance + 2 * motion.speed + 5)
        var limit = sqrt(edge.endSpeed * edge.endSpeed + 2 * deceleration * (edge.endDistance - endDistance))

        func considerControls(from index: Int, offset: Double, pass: UInt64) {
            for control in track.controls[index...] {
                let decision = trafficDecision(for: control, on: track, pass: pass)
                let distance = control.distance + offset + decision.stopOffset
                if distance > lookAhead { break }
                let speed: Double
                if decision.wait > 0 {
                    speed = 0
                } else if let target = decision.speedMps {
                    speed = target
                } else if let fraction = decision.speedFraction {
                    speed = preferredSpeed(on: track.edges[control.endEdgeIndex].leg, variation: variation) * fraction
                } else {
                    continue
                }
                limit = min(limit, sqrt(speed * speed + 2 * deceleration * max(0, distance - endDistance)))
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

    private func drivingStop(for motion: Motion) -> DrivingStop? {
        guard mode == .drive, !motion.finished else { return nil }
        let track = motion.reversed ? (reverse ?? forward) : forward

        func stop(at control: MovementTraffic, remaining: Double) -> DrivingStop {
            let leg = track.edges[control.endEdgeIndex].leg
            return DrivingStop(line: leg.end, heading: leg.arrivalHeading, remaining: remaining)
        }

        if motion.waitRemaining > 0 {
            return stop(at: track.controls[motion.nextControl - 1], remaining: 0)
        }
        if motion.creep != nil {
            return stop(at: track.controls[motion.nextControl - 1], remaining: .infinity)
        }
        func upcoming(from index: Int, offset: Double, pass: UInt64) -> DrivingStop? {
            for control in track.controls[index...] {
                let decision = trafficDecision(for: control, on: track, pass: pass)
                let remaining = control.distance + offset + decision.stopOffset - motion.position
                if remaining >= Self.stopWobbleTaper { break }
                if decision.wait > 0 {
                    return stop(at: control, remaining: remaining)
                }
            }
            return nil
        }
        if let next = upcoming(from: motion.nextControl, offset: 0, pass: motion.pass) { return next }
        if track.closed, track.length - motion.position < Self.stopWobbleTaper {
            return upcoming(from: 0, offset: track.length, pass: motion.pass &+ 1)
        }
        return nil
    }

    private static func smoothstep(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    private func reportedCoordinate(at onPath: Coordinate, heading: Double, noise: Noise,
                                    motion: Motion, edge: MovementTrack.Edge?, stop: DrivingStop?) -> Coordinate {
        guard settings.gpsWobble else { return onPath }
        let multiplier = signal.wobbleMultiplier
        let east = noise.east * multiplier
        let north = noise.north * multiplier
        if mode == .walk || mode == .bike {
            let scale = min(1, Self.walkingWobbleLimit / hypot(east, north))
            return MovementGeodesy.offset(from: onPath, east: east * scale, north: north * scale)
        }
        guard mode == .drive else { return MovementGeodesy.offset(from: onPath, east: east, north: north) }
        guard let edge else {
            let scale = min(1, 3 / hypot(east, north))
            return MovementGeodesy.offset(from: onPath, east: east * scale, north: north * scale)
        }

        let radians = heading * .pi / 180
        let headingEast = sin(radians)
        let headingNorth = cos(radians)
        let distanceSinceStop = motion.lastStopDistance.map { motion.distance - $0 } ?? .infinity
        let distanceToStop = stop?.remaining ?? .infinity
        let taper = Self.smoothstep(min(distanceSinceStop, distanceToStop) / Self.stopWobbleTaper)
        let along = min(8, max(-8, east * headingEast + north * headingNorth)) * taper
        let across = min(3, max(-3, east * headingNorth - north * headingEast))

        // Blend towards the same three-metre offset at either side of a bend.
        // Both offsets satisfy the lane cap in the current heading.
        let entryDistance = edge.bendsAtStart ? motion.position - edge.startDistance : .infinity
        let exitDistance = edge.bendsAtEnd ? edge.endDistance - motion.position : .infinity
        let roadWeight = Self.smoothstep(min(entryDistance, exitDistance) / Self.bendWobbleBlend)
        let bendWeight = (1 - roadWeight) * min(1, 3 / hypot(east, north)) * taper
        var offsetEast = roadWeight * (along * headingEast + across * headingNorth) + bendWeight * east
        var offsetNorth = roadWeight * (along * headingNorth - across * headingEast) + bendWeight * north

        if let stop {
            let approach = stop.heading * .pi / 180
            let forwardOffset = offsetEast * sin(approach) + offsetNorth * cos(approach)
            let clearance = max(0, -stop.forwardDistance(to: onPath))
            if forwardOffset > clearance {
                let scale = clearance / forwardOffset
                offsetEast *= scale
                offsetNorth *= scale
            }
        }
        return MovementGeodesy.offset(from: onPath, east: offsetEast, north: offsetNorth)
    }

    private mutating func scheduleMajorLag(at tick: Int) {
        guard expectedDuration >= 600, expectedDuration.isFinite else { return }
        let track = motion.reversed ? (reverse ?? forward) : forward
        // Reserve the final minute even on a pass where the driver stays at
        // their fastest cruise speed. Turns, acceleration and stops add time.
        var earliestArrival = 0.0
        var projectedTime = 0.0
        var signalSpans: [(end: TimeInterval, level: SignalLevel)] = []
        for edge in track.edges {
            let leg = edge.leg
            earliestArrival += leg.length / preferredSpeed(on: leg, variation: 0.09)
            if case .auto = settings.signal {
                projectedTime += leg.length / preferredSpeed(on: leg, variation: 0)
                let level = leg.segment?.signalEstimate ?? .three
                if signalSpans.last?.level == level {
                    signalSpans[signalSpans.count - 1].end = projectedTime
                } else {
                    signalSpans.append((projectedTime, level))
                }
            }
        }

        let signalAt: ((Int) -> SignalLevel)? = signalSpans.count > 1 ? { second in
            var lower = 0
            var upper = signalSpans.count - 1
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if Double(second) < signalSpans[middle].end {
                    upper = middle
                } else {
                    lower = middle + 1
                }
            }
            return signalSpans[lower].level
        } : nil
        // A repeating pass can begin between the one-second signal ticks.
        majorLag.startPass(motion.pass, at: tick, earliestArrival: earliestArrival - (tick == 0 ? 0 : 1),
                           signalAt: signalAt)
    }

    private mutating func updateSignal(at tick: Int, canStartSpike: Bool, lastWrittenFix: Coordinate?) {
        let edge = edge(for: motion)
        signal.advance(to: tick, setting: settings.signal, estimate: edge?.leg.segment?.signalEstimate)
        let onPath = coordinate(for: motion, edge: edge)
        let heading = heading(for: motion, at: onPath, edge: edge)
        let stop = drivingStop(for: motion)
        let fix = reportedCoordinate(at: onPath, heading: heading, noise: noise,
                                     motion: motion, edge: edge, stop: stop)
        let normalHold = signal.heldFix(at: Double(tick))
        let newPass = majorLag.pass.map { $0 != motion.pass } ?? false
        majorLag.recoverIfNeeded(at: tick, onPath: onPath, signalHolding: normalHold != nil,
                                 passEnded: newPass || motion.finished)
        let recovery = majorLag.recoveredFix(at: Double(tick))
        signal.captureFix(at: tick, coordinate: recovery ?? fix)
        if newPass { scheduleMajorLag(at: tick) }

        if !motion.finished && canStartSpike {
            let lastReport = lastWrittenFix ?? normalHold.map {
                displayedHeldFix(majorLag.signalFix($0), onPath: onPath, heading: heading, edge: edge, stop: stop)
            } ?? fix
            majorLag.freezeIfNeeded(at: tick, coordinate: lastReport)
        }
    }

    private func sample(motion: Motion, noise: Noise, phoneTick: Bool) -> MovementSample {
        let edge = edge(for: motion)
        let onPath = coordinate(for: motion, edge: edge)
        let heading = heading(for: motion, at: onPath, edge: edge)
        // The HUD identifies a traffic stop by its nominal route position.
        // Keep the fix and distance at the actual stopping point.
        let track = motion.reversed ? (reverse ?? forward) : forward
        let progressPosition = motion.waitRemaining > 0 ? track.controls[motion.nextControl - 1].distance : motion.position
        let progress = motion.finished ? 1 : edge.map { _ in min(1, progressPosition / forward.passLength) } ?? 0

        let stop = drivingStop(for: motion)
        let recovery = majorLag.recoveredFix(at: elapsed)
        let spikeHold = majorLag.heldFix(at: elapsed, includingStart: phoneTick)
        let signalHold = signal.heldFix(at: elapsed)
        let displayed = recovery ?? spikeHold ?? signalHold.map {
            displayedHeldFix(majorLag.signalFix($0), onPath: onPath, heading: heading, edge: edge, stop: stop)
        } ?? reportedCoordinate(at: onPath, heading: heading, noise: noise, motion: motion, edge: edge, stop: stop)
        return MovementSample(
            onPath: onPath, reported: displayed,
            speedMps: motion.speed, headingDegrees: heading, progress: progress,
            distanceCoveredMeters: motion.distance, elapsed: elapsed, finished: motion.finished,
            speedLimitMps: edge?.leg.segment?.speedLimitMps, signalLevel: signal.level,
            lagging: recovery == nil && (spikeHold != nil || signalHold != nil)
        )
    }

    private func displayedHeldFix(_ fix: Coordinate, onPath: Coordinate, heading: Double,
                                  edge: MovementTrack.Edge?, stop: DrivingStop?) -> Coordinate {
        guard mode == .drive else { return fix }
        guard let edge else {
            return MovementGeodesy.distance(from: onPath, to: fix) <= 3 ? fix : onPath
        }
        let crossTrack = MovementGeodesy.forwardDistance(from: onPath, to: fix, heading: heading + 90)
        let displayed: Coordinate
        if abs(crossTrack) <= 3 {
            displayed = fix
        } else {
            let along = MovementGeodesy.forwardDistance(from: edge.leg.start, to: fix,
                                                        heading: edge.leg.departureHeading)
            displayed = MovementGeodesy.destination(from: edge.leg.start, bearing: edge.leg.departureHeading,
                                                    distance: min(edge.leg.length, max(0, along)))
        }
        if let stop, stop.forwardDistance(to: displayed) > max(0, stop.forwardDistance(to: onPath)) + 1e-6 {
            return onPath
        }
        return displayed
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
