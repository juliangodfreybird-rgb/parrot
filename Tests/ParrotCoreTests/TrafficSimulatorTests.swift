import Foundation
import Testing
@testable import ParrotCore

struct TrafficSimulatorTests {
    @Test(arguments: [TravelMode.drive, .bike])
    func signalStopsHaveTheRequestedFrequencyAndWaitDistribution(mode: TravelMode) {
        let route = controlledRoute(mode: mode, kind: .trafficSignal, count: 120, spacing: 150)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 99)
        let stops = timedStops(simulator: &simulator, route: route, step: 0.25)
        let rate = Double(stops.count) / Double(route.trafficControls.count)
        #expect((0.54...0.70).contains(rate))
        #expect(stops.allSatisfy { (14.75...90.25).contains($0) })
        #expect(stops.filter { $0 <= 60 }.count > stops.count * 3 / 4)
        #expect(stops.contains { $0 > 60 })
    }

    @Test(arguments: [TravelMode.drive, .bike])
    func stopSignsHoldAtTheLineAndRespectDeceleration(mode: TravelMode) {
        let route = controlledRoute(mode: mode, kind: .stopSign, count: 6, spacing: 35)
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false, speedPercent: 300), seed: 52)
        let stops = timedStops(simulator: &simulator, route: route, step: 0.05)
        #expect(stops.count == 6)
        #expect(stops.allSatisfy { (1.95...4.05).contains($0) })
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

    @Test func stopSignsAlsoApplyOnTheReturnPass() {
        let route = controlledRoute(mode: .drive, kind: .stopSign, count: 2, spacing: 50)
        var simulator = MovementSimulator(route: route, settings: .init(repeatMode: .backAndForth), seed: 52)
        var stoppedWithHeading: [Int: Set<Coordinate>] = [:]
        for _ in 0..<240 {
            let sample = simulator.advance(by: 0.25)
            if sample.speedMps == 0 && route.trafficControls.contains(where: { route.path[$0.pathIndex] == sample.onPath }) {
                stoppedWithHeading[Int(sample.headingDegrees.rounded()), default: []].insert(sample.onPath)
            }
        }
        #expect(stoppedWithHeading[90]?.count == 2)
        #expect(stoppedWithHeading[270]?.count == 2)
    }

    @Test func redWaitKeepsWobblingAndReplaysAcrossTickSizes() {
        let route = controlledRoute(mode: .drive, kind: .trafficSignal, count: 3, spacing: 120)
        let settings = MovementSettings(signal: .manual(.one))
        var coarse = MovementSimulator(route: route, settings: settings, seed: 99)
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
        #expect(!context.isStoppedAtRedLight(initial))
        var sawReversePosted = false
        var sawForwardDefault = false
        var sawStopSign = false
        var sawRed = false
        for _ in 0..<1_200 {
            let sample = simulator.advance(by: 0.25)
            if sample.headingDegrees < 180, sample.progress > 0.51 {
                sawForwardDefault = true
                #expect(context.speedLimitSource(for: sample) == .roadDefault)
            } else if sample.headingDegrees > 180, sample.progress > 0.51 {
                sawReversePosted = true
                #expect(context.speedLimitSource(for: sample) == .posted)
            }
            if sample.onPath == route.path[2], sample.speedMps == 0 {
                sawStopSign = true
                #expect(!context.isStoppedAtRedLight(sample))
            } else if (sample.onPath == route.path[1] || sample.onPath == route.path[3]), sample.speedMps == 0 {
                sawRed = true
                #expect(context.isStoppedAtRedLight(sample))
            } else {
                #expect(!context.isStoppedAtRedLight(sample))
            }
        }
        #expect(sawReversePosted && sawForwardDefault && sawStopSign && sawRed)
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
                                 count: Int, spacing: Double) -> PlannedRoute {
        let origin = Coordinate(latitude: 0, longitude: 0)
        let coordinates = (0...(count + 1)).map {
            MovementGeodesy.destination(from: origin, bearing: 90, distance: Double($0) * spacing)
        }
        var route = movementTestRoute(mode: mode, path: coordinates)
        route.trafficControls = (1..<(count + 1)).map { TrafficControl(pathIndex: $0, kind: kind) }
        return route
    }

    private func timedStops(simulator: inout MovementSimulator, route: PlannedRoute, step: Double) -> [Double] {
        let lines = Set(route.trafficControls.map { route.path[$0.pathIndex] })
        let deceleration = switch route.mode {
        case .drive: 3.0
        case .bike: 1.0
        case .walk: 0.5
        }
        var previous = simulator.advance(by: 0)
        var waits: [Double] = []
        var held = 0.0
        var respectsBraking = true
        var stopsAtLines = true
        while previous.elapsed < 15_000 {
            let sample = simulator.advance(by: step)
            respectsBraking = respectsBraking && previous.speedMps - sample.speedMps <= deceleration * step + 1e-5
            if sample.finished {
                previous = sample
                break
            }
            if sample.speedMps == 0 {
                stopsAtLines = stopsAtLines && lines.contains(sample.onPath)
                held += step
            } else if held > 0 {
                waits.append(held)
                held = 0
            }
            previous = sample
        }
        #expect(previous.finished)
        #expect(respectsBraking)
        #expect(stopsAtLines)
        return waits
    }
}
