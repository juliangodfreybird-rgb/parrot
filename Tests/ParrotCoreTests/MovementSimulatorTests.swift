import Foundation
import Testing
@testable import ParrotCore

struct MovementSimulatorTests {
    @Test func sameSeedProducesIdenticalSamples() {
        let route = movementTestRoute(mode: .bike, meters: 1_000)
        let settings = MovementSettings(repeatMode: .backAndForth)
        var first = MovementSimulator(route: route, settings: settings, seed: 42)
        var second = MovementSimulator(route: route, settings: settings, seed: 42)
        var other = MovementSimulator(route: route, settings: settings, seed: 43)
        var diverged = false

        for step in 1...200 {
            let duration = step.isMultiple(of: 2) ? 0.03 : 0.57
            let sample = first.advance(by: duration)
            #expect(sample == second.advance(by: duration))
            if sample != other.advance(by: duration) { diverged = true }
        }
        #expect(diverged)
    }

    @Test func averageWalkingSpeedIsRealistic() {
        let route = movementTestRoute(mode: .walk, meters: 6_000)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 7)
        let sample = simulator.advance(by: 600)
        #expect((4...6).contains(sample.distanceCoveredMeters / sample.elapsed * 3.6))
        #expect(sample.onPath == sample.reported)
        #expect(abs(sample.headingDegrees - 90) < 0.001)
    }

    @Test func decodesSettingsAndRouteSegmentsCreatedBeforeSpeedAndSignal() throws {
        let decoder = JSONDecoder()
        let settings = try decoder.decode(MovementSettings.self, from: Data(#"{"repeatMode":"loop","gpsWobble":false}"#.utf8))
        #expect(settings == MovementSettings(repeatMode: .loop, gpsWobble: false))
        let segment = try decoder.decode(RouteSegment.self, from: Data(#"{"startIndex":0,"endIndex":8,"typicalSpeedMps":11}"#.utf8))
        #expect(segment == RouteSegment(startIndex: 0, endIndex: 8, typicalSpeedMps: 11))
        let updated = MovementSettings(speedPercent: 225, signal: .manual(.two))
        #expect(try decoder.decode(MovementSettings.self, from: JSONEncoder().encode(updated)) == updated)
    }

    @Test func liveSpeedChangesAreEasedAndClampedWithoutMovingTheTraveller() {
        let route = movementTestRoute(mode: .drive, meters: 5_000)
        var simulator = MovementSimulator(route: route, settings: .init(), seed: 21)
        let before = simulator.advance(by: 30.023)
        simulator.update(settings: .init(speedPercent: 900))
        #expect(simulator.advance(by: 0) == before)
        let accelerating = simulator.advance(by: 0.2)
        #expect(accelerating.speedMps > before.speedMps)
        #expect(accelerating.speedMps - before.speedMps <= 0.400_001)
        let fast = simulator.advance(by: 30)
        #expect((2.7...3.001).contains(fast.speedMps / TravelMode.drive.defaultSpeedMps))

        simulator.update(settings: .init(repeatMode: .loop, speedPercent: -20))
        let braking = simulator.advance(by: 0.2)
        #expect(braking.speedMps < fast.speedMps)
        #expect(fast.speedMps - braking.speedMps <= 0.600_001)
        let slow = simulator.advance(by: 30)
        #expect((0.09...0.101).contains(slow.speedMps / TravelMode.drive.defaultSpeedMps))
        #expect(simulator.advance(by: 5_000).finished)
    }

    @Test func boostedDrivingStillBrakesForTurnsAndReportsSegmentLimits() throws {
        let start = Coordinate(latitude: 0, longitude: 0)
        let corner = MovementGeodesy.offset(from: start, east: 400, north: 0)
        let end = MovementGeodesy.offset(from: corner, east: 0, north: 400)
        let route = movementTestRoute(mode: .drive, path: [start, corner, end], segments: [
            RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: 15, speedLimitMps: 17.2),
            RouteSegment(startIndex: 1, endIndex: 2, typicalSpeedMps: 10, speedLimitMps: 12.7)
        ])
        var simulator = MovementSimulator(route: route, settings: .init(), seed: 9)
        #expect(simulator.advance(by: 0).speedLimitMps == 17.2)
        simulator.update(settings: .init(speedPercent: 300))
        let samples = (0..<1_600).map { _ in simulator.advance(by: 0.05) }
        let turning = try #require(samples.last { $0.distanceCoveredMeters < 400 })
        #expect(turning.speedMps < 4.4)
        #expect(turning.speedLimitMps == 17.2)
        #expect(samples.contains { $0.distanceCoveredMeters > 410 && $0.speedLimitMps == 12.7 })
        #expect(samples.last?.speedLimitMps == 12.7)
    }

    @Test func drivingBrakesBeforeSlowerSegmentsAndSharpTurns() throws {
        let start = Coordinate(latitude: 0, longitude: 0)
        let turn = MovementGeodesy.offset(from: start, east: 200, north: 0)
        let end = MovementGeodesy.offset(from: turn, east: 0, north: 200)
        let route = movementTestRoute(mode: .drive, path: [start, turn, end], segments: [
            RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: 14),
            RouteSegment(startIndex: 1, endIndex: 2, typicalSpeedMps: 6)
        ])
        var simulator = MovementSimulator(route: route, settings: .init(), seed: 8)
        let samples = (0..<1_600).map { _ in simulator.advance(by: 0.05) }
        let fast = samples.filter { (80...140).contains($0.distanceCoveredMeters) }
        let slowing = samples.filter { (195...200).contains($0.distanceCoveredMeters) }
        let slow = samples.filter { (225...300).contains($0.distanceCoveredMeters) }

        try #require(!fast.isEmpty && !slowing.isEmpty && !slow.isEmpty)
        #expect(fast.allSatisfy { (12.5...14.000_001).contains($0.speedMps) })
        #expect(try #require(slowing.last).speedMps < 4.3)
        #expect(slow.allSatisfy { (5.4...6.000_001).contains($0.speedMps) })
        #expect(samples.allSatisfy { (0..<360).contains($0.headingDegrees) })
    }

    @Test(arguments: [TravelMode.walk, .bike, .drive])
    func accelerationAndDecelerationStayWithinModeLimits(_ mode: TravelMode) {
        var simulator = MovementSimulator(
            route: movementTestRoute(mode: mode, meters: 90), settings: .init(), seed: 17
        )
        let (acceleration, deceleration): (Double, Double)
        switch mode {
        case .walk: (acceleration, deceleration) = (0.5, 0.5)
        case .bike: (acceleration, deceleration) = (1, 1)
        case .drive: (acceleration, deceleration) = (2, 3)
        }

        var previous = simulator.advance(by: 0)
        var greatestAcceleration = 0.0
        var greatestDeceleration = 0.0
        for _ in 0..<2_000 {
            let sample = simulator.advance(by: 0.036)
            let change = (sample.speedMps - previous.speedMps) / 0.036
            greatestAcceleration = max(greatestAcceleration, change)
            greatestDeceleration = max(greatestDeceleration, -change)
            previous = sample
            if sample.finished { break }
        }
        #expect(previous.finished)
        #expect(greatestAcceleration <= acceleration + 0.0001)
        #expect(greatestDeceleration <= deceleration + 0.0001)
    }

    @Test func onceStopsExactlyAndStillWobblesAtTheEnd() {
        let route = movementTestRoute(mode: .drive, meters: 2)
        var simulator = MovementSimulator(route: route, settings: .init(), seed: 29)
        let stopped = simulator.advance(by: 5)
        #expect(stopped.finished)
        #expect(stopped.onPath == route.path.last)
        #expect(stopped.speedMps == 0)
        #expect(stopped.progress == 1)
        #expect(abs(stopped.distanceCoveredMeters - route.distanceMeters) < 0.000_001)

        let held = (0..<500).map { _ in simulator.advance(by: 0.5) }
        #expect(held.allSatisfy {
            $0.finished && $0.onPath == stopped.onPath && $0.speedMps == 0
                && $0.distanceCoveredMeters == stopped.distanceCoveredMeters
        })
        let radii = held.map { MovementGeodesy.distance(from: $0.onPath, to: $0.reported) }
        #expect(radii.max() ?? .infinity <= 15.000_001)
        #expect((3...6).contains(radii.reduce(0, +) / Double(radii.count)))
        #expect(Set(held.map(\.reported)).count > 100)
    }

    @Test(arguments: [RepeatMode.backAndForth, .loop])
    func openRoutesRetraceTheirPath(_ repeatMode: RepeatMode) {
        let route = movementTestRoute(mode: .bike, meters: 45)
        var simulator = MovementSimulator(
            route: route, settings: .init(repeatMode: repeatMode, gpsWobble: false), seed: 11
        )
        let samples = (0..<400).map { _ in simulator.advance(by: 0.1) }
        #expect(samples.allSatisfy { !$0.finished })
        #expect(samples.contains { $0.distanceCoveredMeters < 45 && abs($0.headingDegrees - 90) < 0.01 })
        #expect(samples.contains {
            $0.distanceCoveredMeters > 46 && $0.distanceCoveredMeters < 89 && abs($0.headingDegrees - 270) < 0.01
        })
        #expect(samples.contains { $0.distanceCoveredMeters > 91 && abs($0.headingDegrees - 90) < 0.01 })
        #expect(zip(samples, samples.dropFirst()).allSatisfy {
            MovementGeodesy.distance(from: $0.onPath, to: $1.onPath) <= 0.55
        })
    }

    @Test func nearbyLoopEndpointsConnectWithoutAJump() {
        let a = Coordinate(latitude: 0, longitude: 0)
        let b = MovementGeodesy.offset(from: a, east: 60, north: 0)
        let c = MovementGeodesy.offset(from: a, east: 0, north: 20)
        let route = movementTestRoute(mode: .bike, path: [a, b, c])
        var simulator = MovementSimulator(
            route: route, settings: .init(repeatMode: .loop, gpsWobble: false), seed: 12
        )
        let samples = (0..<650).map { _ in simulator.advance(by: 0.1) }
        #expect(samples.contains {
            $0.distanceCoveredMeters > route.distanceMeters + 5 && $0.progress == 1
                && abs($0.headingDegrees - 180) < 0.01
        })
        #expect(samples.contains {
            $0.distanceCoveredMeters > route.distanceMeters + 22 && $0.progress < 0.5
        })
        #expect(zip(samples, samples.dropFirst()).allSatisfy {
            MovementGeodesy.distance(from: $0.onPath, to: $1.onPath) <= 0.55
        })
    }

    @Test func weakSignalHoldsFixesWithoutChangingMotion() {
        let route = movementTestRoute(mode: .walk, meters: 5_000)
        var weak = MovementSimulator(route: route, settings: .init(gpsWobble: false, signal: .manual(.one)), seed: 5)
        var replay = weak
        var strong = MovementSimulator(route: route, settings: .init(gpsWobble: false, signal: .manual(.four)), seed: 5)
        var weakFix = weak.advance(by: 0).reported
        var lastWeakFix = 0
        var longestGap = 0
        var strongReports = 0
        for tick in 1...250 {
            let sample = weak.advance(by: 1)
            let strongSample = strong.advance(by: 1)
            #expect(sample == replay.advance(by: 1))
            #expect(sample.onPath == strongSample.onPath)
            #expect(sample.speedMps == strongSample.speedMps)
            #expect(sample.signalLevel == .one)
            if sample.lagging {
                #expect(sample.reported == weakFix)
            } else {
                #expect(sample.reported == sample.onPath)
                if lastWeakFix > 0 {
                    #expect((5...30).contains(tick - lastWeakFix))
                    longestGap = max(longestGap, tick - lastWeakFix)
                }
                weakFix = sample.reported
                lastWeakFix = tick
            }
            if !strongSample.lagging { strongReports += 1 }
        }
        #expect(longestGap >= 10)
        #expect(strongReports >= 230)
    }

    @Test func autoSignalKeepsItsLevelDuringHoldsAndChangesByOneBar() {
        let start = Coordinate(latitude: 0, longitude: 0)
        let boundary = MovementGeodesy.offset(from: start, east: 10, north: 0)
        let end = MovementGeodesy.offset(from: start, east: 5_000, north: 0)
        let route = movementTestRoute(mode: .drive, path: [start, boundary, end], segments: [
            RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: 10, signalEstimate: .one),
            RouteSegment(startIndex: 1, endIndex: 2, typicalSpeedMps: 10, signalEstimate: .four)
        ])
        var simulator = MovementSimulator(route: route, settings: .init(), seed: 5)
        var previous = simulator.advance(by: 0)
        #expect(previous.signalLevel == .one)
        var heldPastBoundary = false
        for _ in 1...60 {
            let current = simulator.advance(by: 1)
            if current.lagging {
                #expect(current.signalLevel == previous.signalLevel)
                if current.distanceCoveredMeters > 10 && current.signalLevel == .one { heldPastBoundary = true }
            }
            #expect(abs(current.signalLevel.rawValue - previous.signalLevel.rawValue) <= 1)
            previous = current
        }
        #expect(heldPastBoundary)
        #expect(previous.signalLevel == .four)
    }

    @Test func weakSignalKeepsReleasingFixesAtTheEndWithinTheWobbleBounds() {
        let route = movementTestRoute(mode: .drive, meters: 2)
        var simulator = MovementSimulator(route: route, settings: .init(signal: .manual(.one)), seed: 12)
        let samples = (0..<100).map { _ in simulator.advance(by: 1) }.dropFirst(5)
        #expect(samples.allSatisfy { $0.finished && $0.onPath == route.path.last })
        #expect(samples.contains { $0.lagging })
        let reports = samples.filter { !$0.lagging }
        #expect(reports.count > 3)
        #expect(reports.allSatisfy { MovementGeodesy.distance(from: $0.onPath, to: $0.reported) <= 30.000_001 })
    }

    @Test(arguments: [SignalLevel.one, .four])
    func drivingWobbleStaysWithinLaneAndAllowsLongitudinalDrift(signal: SignalLevel) {
        let start = Coordinate(latitude: 37, longitude: -122)
        let end = MovementGeodesy.destination(from: start, bearing: 37, distance: 20_000)
        let route = movementTestRoute(mode: .drive, path: [start, end])
        var simulator = MovementSimulator(route: route, settings: .init(signal: .manual(signal)), seed: 12)
        var maxAlong = 0.0
        var freshFixes = 0
        for _ in 0..<400 {
            let sample = simulator.advance(by: 1)
            guard !sample.lagging else { continue }
            let offset = MovementGeodesy.distance(from: sample.onPath, to: sample.reported)
            guard offset > 0 else { continue }
            let bearing = MovementGeodesy.bearing(from: sample.onPath, to: sample.reported)
            let angle = (bearing - sample.headingDegrees) * .pi / 180
            #expect(abs(offset * sin(angle)) <= 3.000_01)
            #expect(abs(offset * cos(angle)) <= 8.000_01)
            maxAlong = max(maxAlong, abs(offset * cos(angle)))
            freshFixes += 1
        }
        #expect(freshFixes > 20)
        #expect(maxAlong > 4)
    }

    @Test func drivingWobbleBlendsAcrossARightAngleCorner() {
        let start = Coordinate(latitude: 0, longitude: 0)
        let corner = MovementGeodesy.offset(from: start, east: 160, north: 0)
        let end = MovementGeodesy.offset(from: corner, east: 0, north: 160)
        let route = movementTestRoute(mode: .drive, path: [start, corner, end])
        var largestJump = 0.0
        var freshCornerCrossings = 0
        for seed in 0..<16 {
            var simulator = MovementSimulator(route: route, settings: .init(signal: .manual(.four)), seed: UInt64(seed))
            var previous = simulator.advance(by: 0)
            while previous.distanceCoveredMeters < 173 {
                let sample = simulator.advance(by: 0.05)
                if sample.distanceCoveredMeters > 147, !previous.lagging, !sample.lagging {
                    largestJump = max(largestJump, MovementGeodesy.distance(from: previous.reported, to: sample.reported))
                    let crossTrack = MovementGeodesy.forwardDistance(from: sample.onPath, to: sample.reported,
                                                                     heading: sample.headingDegrees + 90)
                    #expect(abs(crossTrack) <= 3.000_01)
                    if previous.headingDegrees > 45 && sample.headingDegrees < 45 { freshCornerCrossings += 1 }
                }
                previous = sample
            }
        }
        #expect(freshCornerCrossings >= 12)
        #expect(largestJump < 2)
    }

    @Test func aHeldDrivingFixStaysWithinTheLaneThroughARightAngleTurn() {
        let start = Coordinate(latitude: 0, longitude: 0)
        let corner = MovementGeodesy.offset(from: start, east: 160, north: 0)
        let end = MovementGeodesy.offset(from: corner, east: 0, north: 160)
        let route = movementTestRoute(mode: .drive, path: [start, corner, end])
        let settings = MovementSettings(gpsWobble: false, signal: .manual(.one))
        var heldAcrossTurn = false
        for seed in 0..<8 {
            var simulator = MovementSimulator(route: route, settings: settings, seed: UInt64(seed))
            var captured = simulator.advance(by: 0)
            var delivery = RoutePlayer.Delivery.idle
            while true {
                let sample = simulator.advance(by: 0.25)
                if sample.finished { break }
                if !sample.lagging {
                    captured = sample
                    continue
                }
                let crossTrack = MovementGeodesy.forwardDistance(from: sample.onPath, to: sample.reported,
                                                                 heading: sample.headingDegrees + 90)
                #expect(abs(crossTrack) <= 3.000_01)
                if captured.distanceCoveredMeters < 155 && sample.distanceCoveredMeters > 161 {
                    heldAcrossTurn = true
                    #expect(sample.reported != captured.reported)
                    #expect(delivery.offer(sample.reported, lagging: sample.lagging, shouldReport: true) == nil)
                }
            }
        }
        #expect(heldAcrossTurn)
    }

    @Test func tickSizeDoesNotChangeTheSimulation() {
        let route = movementTestRoute(mode: .drive, meters: 260)
        let settings = MovementSettings(repeatMode: .backAndForth)
        var fine = MovementSimulator(route: route, settings: settings, seed: 53)
        var coarse = MovementSimulator(route: route, settings: settings, seed: 53)
        var staggered = MovementSimulator(route: route, settings: settings, seed: 53)
        for _ in 0..<65 {
            let sample = coarse.advance(by: 1)
            for _ in 0..<19 { _ = fine.advance(by: 0.05) }
            let fineSample = fine.advance(by: 0.05)
            _ = staggered.advance(by: 0.033)
            let staggeredSample = staggered.advance(by: 0.967)
            #expect(fineSample == sample)
            #expect(abs(staggeredSample.distanceCoveredMeters - sample.distanceCoveredMeters) < 0.000_001)
            #expect(staggeredSample.reported == sample.reported)
        }
    }
}

func movementTestRoute(mode: TravelMode, meters: Double) -> PlannedRoute {
    let start = Coordinate(latitude: 0, longitude: 0)
    let end = MovementGeodesy.offset(from: start, east: meters, north: 0)
    return movementTestRoute(mode: mode, path: [start, end])
}

func movementTestRoute(mode: TravelMode, path: [Coordinate], segments: [RouteSegment]? = nil) -> PlannedRoute {
    let distance = zip(path, path.dropFirst()).reduce(0.0) {
        $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
    }
    return PlannedRoute(
        mode: mode, waypoints: path, path: path,
        segments: segments ?? [RouteSegment(startIndex: 0, endIndex: path.count - 1, typicalSpeedMps: nil)],
        distanceMeters: distance, expectedDuration: distance / mode.defaultSpeedMps, source: .straightLine
    )
}
