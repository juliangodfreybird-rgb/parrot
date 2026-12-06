import Foundation
import Testing
@testable import ParrotCore

struct MovementTrafficTests {
    @Test(arguments: [0.0, 30.0])
    func drivingRedWaitDistribution(roomBeforeLine: Double) throws {
        let signal = MovementTraffic(control: .init(kind: .trafficSignal), endEdgeIndex: 1,
                                     distance: 100, isMajorRoad: true,
                                     roomBeforeLine: roomBeforeLine, roomPastLine: 10)
        let seeds: Range<UInt64> = 0..<20_000
        let waits = seeds.map { signal.decision(mode: .drive, seed: $0, pass: 0).wait }
            .filter { $0 > 0 }.sorted()

        let redRate = Double(waits.count) / Double(seeds.count)
        try #require((0.60...0.64).contains(redRate))
        let shortRate = Double(waits.filter { $0 < 18 }.count) / Double(waits.count)
        #expect(waits[waits.count / 2] < 18)
        #expect(shortRate >= 0.60)
        #expect(waits.allSatisfy { (4...60).contains($0) })

        let mediumRate = Double(waits.filter { (18..<35).contains($0) }.count) / Double(waits.count)
        let longRate = Double(waits.filter { $0 >= 35 }.count) / Double(waits.count)
        #expect((0.63...0.67).contains(shortRate))
        #expect((0.25...0.29).contains(mediumRate))
        #expect((0.06...0.10).contains(longRate))
    }

    @Test(arguments: [
        (false, nil, [0.30, 0.30, 0.22, 0.18]),
        (true, nil, [0.20, 0.30, 0.22, 0.28]),
        (false, RoadKind.urbanStreet, [0.40, 0.30, 0.22, 0.08]),
    ] as [(Bool, RoadKind?, [Double])])
    func drivingRedQueueDistribution(major: Bool, roadKind: RoadKind?, expected: [Double]) throws {
        let signal = MovementTraffic(control: .init(kind: .trafficSignal), endEdgeIndex: 1,
                                     distance: 100, isMajorRoad: major,
                                     roomBeforeLine: 30, roomPastLine: 10)
        let bands: [ClosedRange<Double>] = [0.5...4, 6...10, 13...17, 19...23, 26...30]
        var counts = [0, 0, 0, 0]
        var validDelays = true
        for seed in 0..<20_000 {
            let decision = signal.decision(mode: .drive, seed: UInt64(seed), pass: 0,
                                           roadKind: roadKind)
            guard decision.wait > 0 else { continue }
            let cars = try #require(bands.firstIndex { $0.contains(-decision.stopOffset) })
            counts[min(3, cars)] += 1
            let carsAhead = Double(cars)
            validDelays = validDelays && (1.5 * carsAhead...2.5 * carsAhead).contains(decision.queueStartDelay)
        }
        let total = Double(counts.reduce(0, +))
        for (count, rate) in zip(counts, expected) {
            #expect(abs(Double(count) / total - rate) < 0.02)
        }
        #expect(validDelays)
    }

    @Test func drivingRedQueuesClampToTheDistanceAvailable() throws {
        let full = MovementTraffic(control: .init(kind: .trafficSignal), endEdgeIndex: 1,
                                   distance: 30, isMajorRoad: false, roomBeforeLine: 30, roomPastLine: 10)
        let seed = try #require((0..<100).map(UInt64.init).first {
            full.decision(mode: .drive, seed: $0, pass: 0).stopOffset <= -26
        })
        for room in [0.0, 2.0, 8.0, 14.0] {
            let short = MovementTraffic(control: full.control, endEdgeIndex: full.endEdgeIndex,
                                        distance: room, isMajorRoad: false, roomBeforeLine: room, roomPastLine: 10)
            let decision = short.decision(mode: .drive, seed: seed, pass: 0)
            #expect(decision.stopOffset == -room)
            let carsAhead = room < 6 ? 0.0 : (room < 13 ? 1.0 : 2.0)
            #expect((1.5 * carsAhead...2.5 * carsAhead).contains(decision.queueStartDelay))
        }
    }
}

struct TrafficSimulatorTests {
    @Test(arguments: [TravelMode.drive, .bike])
    func signalStopsHaveTheRequestedFrequencyAndWaitDistribution(mode: TravelMode) {
        let route = controlledRoute(mode: mode, kind: .trafficSignal, count: 120, spacing: 150)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 99)
        let stops = timedStops(simulator: &simulator, route: route, step: 0.25)
        let rate = Double(stops.count) / Double(route.trafficControls.count)
        #expect((0.54...0.70).contains(rate))
        if mode == .drive {
            #expect(stops.allSatisfy { (3.75...60.25).contains($0) })
        } else {
            #expect(stops.allSatisfy { (14.75...90.25).contains($0) })
            #expect(stops.filter { $0 <= 60 }.count > stops.count * 3 / 4)
            #expect(stops.contains { $0 > 60 })
        }
    }

    @Test func allWayStopSignsHoldBeforeTheLineAndRespectDeceleration() {
        let route = controlledRoute(mode: .drive, kind: .stopSign, count: 6, spacing: 35, allWay: true)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false, speedPercent: 300), seed: 52)
        let stops = timedStops(simulator: &simulator, route: route, step: 0.05)
        #expect(stops.count == 6)
        #expect(stops.allSatisfy { (1.95...4.05).contains($0) })
    }

    @Test func drivingSignalStopsVaryByEncounter() {
        let route = controlledRoute(mode: .drive, kind: .trafficSignal, count: 100, spacing: 100)
        let settings = MovementSettings(signal: .manual(.four))
        var simulator = MovementSimulator(route: route, settings: settings, seed: 99)
        var replay = simulator
        var stops: [Double] = []
        var stopped = false
        for _ in 0..<18_000 {
            let sample = simulator.advance(by: 0.25)
            let repeated = replay.advance(by: 0.25)
            #expect(sample == repeated)
            if sample.finished { break }
            if sample.speedMps == 0 {
                let line = (sample.distanceCoveredMeters / 100).rounded() * 100
                let actual = sample.distanceCoveredMeters - line
                let reported = MovementGeodesy.forwardDistance(
                    from: route.path[Int(line / 100)], to: sample.reported, heading: 90
                )
                #expect(reported <= 1.5)
                if !stopped { stops.append(actual) }
            }
            stopped = sample.speedMps == 0
        }
        #expect(stops.count > 45)
        #expect(stops.allSatisfy { (-30...0).contains($0) })
        for band in [-4.0 ... -0.5, -10 ... -6, -17 ... -13, -30 ... -19] {
            #expect(stops.contains(where: band.contains))
        }
        #expect(Set(stops.map { Int(($0 * 10).rounded()) }).count > 20)
    }

    @Test(arguments: [false, true])
    func shortSignalApproachesClampAtTheRouteStartOrPreviousNode(previousNode: Bool) {
        let meters: [Double] = previousNode ? [0, 40, 50, 100] : [0, 8, 100]
        let path = meters.map {
            MovementGeodesy.destination(from: Coordinate(latitude: 0, longitude: 0), bearing: 90, distance: $0)
        }
        let signalIndex = previousNode ? 2 : 1
        var route = movementTestRoute(mode: .drive, path: path)
        route.trafficControls = [.init(pathIndex: signalIndex, kind: .trafficSignal)]
        route.segments.append(MovementTraffic.marker(at: signalIndex))
        if previousNode {
            route.trafficControls.append(.init(pathIndex: 1, kind: .stopSign))
            route.segments.append(MovementTraffic.marker(at: 1))
        }

        let floor = previousNode ? 40.0 : 0
        let stopLine = meters[signalIndex] - MovementTraffic.stopLineSetback
        var clamped = 0
        for seed in 0..<32 {
            var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: UInt64(seed))
            for _ in 0..<240 {
                let sample = simulator.advance(by: 0.25)
                if sample.finished || sample.distanceCoveredMeters > stopLine + 1e-6 { break }
                guard sample.speedMps == 0,
                      abs(sample.progress * route.distanceMeters - stopLine) < 1e-6 else { continue }
                #expect(sample.distanceCoveredMeters >= floor - 1e-6)
                if abs(sample.distanceCoveredMeters - floor) < 1e-6 { clamped += 1 }
                break
            }
        }
        #expect(clamped > 0)
    }

    @Test func majorRoadQueuesWaitThenCreepBeforeAccelerating() {
        var local = controlledRoute(mode: .drive, kind: .trafficSignal, count: 1, spacing: 100)
        local.segments[0].roadKind = .urbanStreet
        var major = local
        major.segments[0].isMajorRoad = true
        let settings = MovementSettings(gpsWobble: false, signal: .manual(.four))

        func stationarity(on route: PlannedRoute, seed: UInt64)
            -> (position: Double, wait: Double, start: MovementSample, creep: MovementSample, departure: MovementSample)? {
            var simulator = MovementSimulator(route: route, settings: settings, seed: seed)
            var first: MovementSample?
            var last: MovementSample?
            for _ in 0..<2_400 {
                let sample = simulator.advance(by: 0.05)
                if sample.finished { return nil }
                if sample.speedMps == 0 {
                    if first == nil { first = sample }
                    last = sample
                } else if let first, let last {
                    #expect(sample.distanceCoveredMeters >= last.distanceCoveredMeters)
                    #expect(sample.distanceCoveredMeters - last.distanceCoveredMeters < 0.003)
                    #expect((0...0.100_001).contains(sample.speedMps))
                    let creep = simulator.advance(by: 1.5)
                    let departure = simulator.advance(by: 3)
                    return (first.distanceCoveredMeters, sample.elapsed - first.elapsed, sample, creep, departure)
                }
            }
            return nil
        }

        var compared = 0
        for seed in 0..<128 {
            guard let normal = stationarity(on: local, seed: UInt64(seed)),
                  let queued = stationarity(on: major, seed: UInt64(seed)),
                  normal.position >= 96, queued.position <= 94, queued.wait < 59.9 else { continue }
            let extra = queued.wait - normal.wait
            #expect((1.4...2.6).contains(extra))
            #expect(queued.start.distanceCoveredMeters < normal.position)
            #expect(queued.creep.distanceCoveredMeters > queued.start.distanceCoveredMeters)
            #expect((0...1.8).contains(queued.creep.speedMps))
            #expect(queued.departure.speedMps > queued.creep.speedMps)
            compared += 1
        }
        #expect(compared >= 3)
    }

    @Test(arguments: [TrafficControl.Kind.pedestrianCrossing, .trafficSignal])
    func walkingWaitsAtSomeCrossingsAndSignals(kind: TrafficControl.Kind) {
        let route = controlledRoute(mode: .walk, kind: kind, count: 100, spacing: 20)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 34)
        let stops = timedStops(simulator: &simulator, route: route, step: 0.25)
        #expect((30...50).contains(stops.count))
        #expect(stops.allSatisfy { (4.75...40.25).contains($0) })
    }

    @Test func anUncontrolledRouteHasNoInterimStops() {
        let route = controlledRoute(mode: .drive, kind: .trafficSignal, count: 0, spacing: 1_000)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 99)
        #expect(timedStops(simulator: &simulator, route: route, step: 0.25).isEmpty)
    }

    @Test(arguments: [RepeatMode.backAndForth, .loop])
    func stopSignsUseTheApproachSideOnTheReturnPass(repeatMode: RepeatMode) {
        let route = controlledRoute(mode: .drive, kind: .stopSign, count: 2, spacing: 50, allWay: true)
        let outboundLines = route.trafficControls.map { route.path[$0.pathIndex] }
        let intersections = outboundLines.map { MovementGeodesy.destination(from: $0, bearing: 90, distance: 4) }
        var simulator = MovementSimulator(route: route, settings: .init(repeatMode: repeatMode, gpsWobble: false), seed: 52)
        var stoppedWithHeading: [Int: Set<Coordinate>] = [:]
        for _ in 0..<240 {
            let sample = simulator.advance(by: 0.25)
            guard sample.speedMps == 0, intersections.contains(where: {
                MovementGeodesy.distance(from: $0, to: sample.onPath) < 10
            }) else { continue }
            stoppedWithHeading[Int(sample.headingDegrees.rounded()), default: []].insert(sample.onPath)
        }
        let returnLines = intersections.map { MovementGeodesy.destination(from: $0, bearing: 90, distance: 4) }
        for (heading, lines) in [(90, outboundLines), (270, returnLines)] {
            let stopped = stoppedWithHeading[heading] ?? []
            func isApproaching(_ coordinate: Coordinate, line: Coordinate) -> Bool {
                let offset = MovementGeodesy.forwardDistance(from: line, to: coordinate, heading: Double(heading))
                return (-3.000_001...0).contains(offset)
            }
            #expect(lines.allSatisfy { line in stopped.contains { isApproaching($0, line: line) } })
            #expect(stopped.allSatisfy { fix in lines.contains { isApproaching(fix, line: $0) } })
        }
    }

    @Test func redWaitKeepsWobblingAndReplaysAcrossTickSizes() {
        let route = controlledRoute(mode: .drive, kind: .trafficSignal, count: 3, spacing: 120)
        let settings = MovementSettings(signal: .manual(.one))
        // Sample a long red so the weak signal has time to release fresh fixes.
        var coarse = MovementSimulator(route: route, settings: settings, seed: 34)
        var fine = coarse
        var stoppedFixes: Set<Coordinate> = []
        for _ in 0..<240 {
            let sample = coarse.advance(by: 1)
            for _ in 0..<19 { _ = fine.advance(by: 0.05) }
            #expect(sample == fine.advance(by: 0.05))
            if !sample.finished, sample.speedMps == 0, !sample.lagging {
                stoppedFixes.insert(sample.reported)
                #expect(abs(sample.reported.latitude - sample.onPath.latitude) * (.pi / 180)
                        * MovementGeodesy.earthRadius <= 3.000_01)
            }
        }
        #expect(stoppedFixes.count >= 2)
    }

    @Test(arguments: [SignalLevel.one, .four])
    func drivingFixesStayOnTheApproachSideOfARequiredStop(signal: SignalLevel) {
        let route = controlledRoute(mode: .drive, kind: .stopSign, count: 1, spacing: 90, allWay: true)
        let line = route.path[1]
        var freshStoppedFixes = 0
        for seed in 0..<12 {
            var simulator = MovementSimulator(route: route, settings: .init(signal: .manual(signal)), seed: UInt64(seed))
            var sample = simulator.advance(by: 0)
            while !sample.finished && sample.distanceCoveredMeters <= 90.001 {
                let clearance = -MovementGeodesy.forwardDistance(from: line, to: sample.onPath, heading: 90)
                if (0...10).contains(clearance) || sample.onPath == line {
                    let forward = MovementGeodesy.forwardDistance(from: line, to: sample.reported, heading: 90)
                    #expect(forward <= 1e-6)
                    if sample.speedMps == 0 && !sample.lagging {
                        #expect(abs(forward + clearance) <= 1e-6)
                        #expect(MovementGeodesy.distance(from: sample.onPath, to: sample.reported) <= 3.000_01)
                        freshStoppedFixes += 1
                    }
                }
                sample = simulator.advance(by: 0.05)
            }
        }
        #expect(freshStoppedFixes > 0)
    }

    @Test func hudUsesTheCurrentSegmentsSourceAndShowsOnlySignalStops() {
        var route = controlledRoute(mode: .drive, kind: .trafficSignal, count: 3, spacing: 120)
        route.trafficControls[1].kind = .stopSign
        route.segments = [
            RouteSegment(startIndex: 0, endIndex: 2, typicalSpeedMps: 10,
                         speedLimitMps: 10, speedLimitSource: .posted),
            RouteSegment(startIndex: 2, endIndex: 4, typicalSpeedMps: 10,
                         speedLimitMps: 10, speedLimitSource: .roadDefault),
        ]
        let settings = MovementSettings(repeatMode: .backAndForth, gpsWobble: false)
        let context = MovementHUDContext(route: route, repeatMode: settings.repeatMode)
        var simulator = MovementSimulator(route: route, settings: settings, seed: 99)
        let initial = simulator.advance(by: 0)
        #expect(context.speedLimitSource(for: initial) == .posted)
        #expect(!context.isStoppedAtRedLight(initial, on: route, repeatMode: settings.repeatMode))
        var sawReversePosted = false
        var sawForwardDefault = false
        var sawStopSign = false
        var redHeadings: Set<Int> = []
        for _ in 0..<3_200 {
            let sample = simulator.advance(by: 0.25)
            if sample.headingDegrees < 180, sample.progress > 0.51 {
                sawForwardDefault = true
                #expect(context.speedLimitSource(for: sample) == .roadDefault)
            } else if sample.headingDegrees > 180, sample.progress > 0.51 {
                sawReversePosted = true
                #expect(context.speedLimitSource(for: sample) == .posted)
            }
            let isRed = context.isStoppedAtRedLight(sample)
            guard sample.speedMps == 0 else {
                #expect(!isRed)
                continue
            }
            let heading = Int(sample.headingDegrees.rounded())
            let offset = heading == 270 ? 8.0 : 0
            func isNearLine(_ index: Int, within range: ClosedRange<Double>) -> Bool {
                let line = MovementGeodesy.destination(from: route.path[index], bearing: 90, distance: offset)
                let signedDistance = MovementGeodesy.forwardDistance(from: line, to: sample.onPath, heading: Double(heading))
                return range.contains(signedDistance)
            }
            if isNearLine(2, within: -3.000_001...0.000_001) {
                sawStopSign = true
                #expect(context.isStoppedAtStopSign(sample))
                #expect(!isRed)
            } else if isNearLine(1, within: -30...1.5) || isNearLine(3, within: -30...1.5) {
                redHeadings.insert(heading)
                #expect(isRed)
            } else {
                #expect(!isRed)
            }
        }
        #expect(sawReversePosted && sawForwardDefault && sawStopSign)
        #expect(redHeadings == [90, 270])
    }

    @Test(arguments: [false, true])
    func automaticDrivingSpeedUsesTheLimitBeforeApplyingSpeedPercent(major: Bool) {
        var route = movementTestRoute(mode: .drive, meters: 25_000)
        let limit = 20.0
        route.segments[0].typicalSpeedMps = 10
        route.segments[0].speedLimitMps = limit
        route.segments[0].isMajorRoad = major
        for percent in [50, 100, 150] {
            var simulator = MovementSimulator(route: route, settings: .init(speedPercent: percent), seed: 30)
            _ = simulator.advance(by: 30)
            let observed = (0..<150).map { _ in simulator.advance(by: 1).speedMps * 100 / Double(percent) }
            let bounds = major ? limit...(limit + 8 * 0.44704 + 1e-8) : (limit * 0.9 - 1e-8)...limit
            #expect(observed.allSatisfy(bounds.contains))
            #expect((observed.max() ?? 0) - (observed.min() ?? 0) > 0.2)
        }
    }

    private func controlledRoute(mode: TravelMode, kind: TrafficControl.Kind,
                                 count: Int, spacing: Double, allWay: Bool = false) -> PlannedRoute {
        let origin = Coordinate(latitude: 0, longitude: 0)
        let coordinates = (0...(count + 1)).map {
            MovementGeodesy.destination(from: origin, bearing: 90, distance: Double($0) * spacing)
        }
        var route = movementTestRoute(mode: mode, path: coordinates)
        route.trafficControls = (1..<(count + 1)).map { TrafficControl(pathIndex: $0, kind: kind) }
        if allWay {
            route.segments.append(contentsOf: route.trafficControls.map { StopSignRule.allWay.marker(at: $0.pathIndex) })
        }
        return route
    }

    private func timedStops(simulator: inout MovementSimulator, route: PlannedRoute, step: Double) -> [Double] {
        let lines = route.trafficControls.map {
            (distance: MovementGeodesy.distance(from: route.path[0], to: route.path[$0.pathIndex]), kind: $0.kind)
        }
        let deceleration = switch route.mode {
        case .drive: 3.0
        case .bike: 1.0
        case .walk: 0.5
        }
        var previous = simulator.advance(by: 0)
        var waits: [Double] = []
        var held = 0.0
        var respectsBraking = true
        var stopsNearLines = true
        while previous.elapsed < 15_000 {
            let sample = simulator.advance(by: step)
            respectsBraking = respectsBraking && previous.speedMps - sample.speedMps <= deceleration * step + 1e-5
            if sample.finished {
                previous = sample
                break
            }
            if sample.speedMps == 0 {
                stopsNearLines = stopsNearLines && lines.contains { line in
                    let offset = sample.distanceCoveredMeters - line.distance
                    if route.mode != .drive { return abs(offset) < 1e-6 }
                    return line.kind == .stopSign
                        ? (-3.000_001...0.000_001).contains(offset)
                        : (-30.000_001...1.5).contains(offset)
                }
                held += step
            } else if held > 0 {
                waits.append(held)
                held = 0
            }
            previous = sample
        }
        #expect(previous.finished)
        #expect(respectsBraking)
        #expect(stopsNearLines)
        return waits
    }
}
