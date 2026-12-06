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
