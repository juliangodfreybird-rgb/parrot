import Foundation
import Testing
@testable import ParrotCore

struct StopSignSimulatorTests {
    @Test(arguments: [TravelMode.drive, .bike])
    func fullStopsAndRollingSpeedsAcrossSeeds(mode: TravelMode) {
        let route = singleStop(mode: mode)
        var stopped = 0
        var rolling = 0
        let step = 0.05
        let line = route.distanceMeters / 2
        for seed in 0..<200 {
            var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: UInt64(seed))
            var held = 0.0
            var speedNearLine = Double.infinity
            for _ in 0..<1_000 {
                let sample = simulator.advance(by: step)
                if sample.distanceCoveredMeters > line + 0.5 { break }
                if abs(sample.distanceCoveredMeters - line) <= 0.5 {
                    speedNearLine = min(speedNearLine, sample.speedMps)
                }
                if sample.speedMps == 0 {
                    let offset = line - sample.distanceCoveredMeters
                    #expect((-1e-6...(mode == .drive ? 3.000_001 : 1e-6)).contains(offset))
                    held += step
                }
            }
            if held > 0 {
                stopped += 1
                #expect((1.95...4.05).contains(held))
            } else {
                rolling += 1
                let speeds = mode == .drive ? 1.99...4.16 : 0.99...2.06
                #expect(speeds.contains(speedNearLine))
            }
        }
        #expect(stopped + rolling == 200)
        #expect((mode == .drive ? 155...185 : 32...68).contains(stopped))
    }

    @Test func aDriverCreepsUpFromTheStopBeforeAcceleratingThroughTheLine() throws {
        var route = singleStop(mode: .drive)
        route.segments.append(StopSignRule.allWay.marker(at: 1))
        var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: false), seed: 52)
        let samples = (0..<600).map { _ in simulator.advance(by: 0.05) }
        let stop = try #require(samples.first { $0.speedMps == 0 && !$0.finished })
        let line = route.distanceMeters / 2
        #expect((0...3.000_001).contains(line - stop.distanceCoveredMeters))
        let creep = samples.filter {
            $0.distanceCoveredMeters > stop.distanceCoveredMeters && $0.distanceCoveredMeters < line - 1e-6
        }
        #expect(creep.count > 5)
        #expect(creep.allSatisfy { (0...1.300_001).contains($0.speedMps) })
        #expect(samples.contains { $0.distanceCoveredMeters > line && $0.speedMps > 2 })
    }

    @Test func walkingIgnoresStopSigns() {
        var route = singleStop(mode: .walk)
        let settings = MovementSettings()
        var withSign = MovementSimulator(route: route, settings: settings, seed: 47)
        route.trafficControls.removeAll()
        var withoutSign = MovementSimulator(route: route, settings: settings, seed: 47)
        for _ in 0..<150 {
            #expect(withSign.advance(by: 1) == withoutSign.advance(by: 1))
        }
    }

    @Test func directionControlsWhichPassStopsAndShowsTheHUDLabel() {
        for rule in [StopSignRule.allWayOutbound, .allWayReturnOnly, .allWay] {
            var route = singleStop(mode: .drive)
            route.segments.append(rule.marker(at: 1))
            let settings = MovementSettings(repeatMode: .backAndForth, gpsWobble: false)
            let hud = MovementHUDContext(route: route, repeatMode: settings.repeatMode)
            var simulator = MovementSimulator(route: route, settings: settings, seed: 18)
            var stoppedHeadings: Set<Int> = []
            for _ in 0..<360 {
                let sample = simulator.advance(by: 0.25)
                let didStop = sample.speedMps == 0 && (0.3...0.7).contains(sample.progress)
                #expect(hud.isStoppedAtStopSign(sample) == didStop)
                if didStop { stoppedHeadings.insert(Int(sample.headingDegrees.rounded())) }
            }
            let expected: Set<Int> = switch rule {
            case .allWayOutbound: [90]
            case .allWayReturnOnly: [270]
            default: [90, 270]
            }
            #expect(stoppedHeadings == expected)
        }
    }

    private func singleStop(mode: TravelMode) -> PlannedRoute {
        let start = Coordinate(latitude: 0, longitude: 0)
        let path = [0.0, 65.0, 130.0].map { MovementGeodesy.destination(from: start, bearing: 90, distance: $0) }
        var route = movementTestRoute(mode: mode, path: path)
        route.trafficControls = [TrafficControl(pathIndex: 1, kind: .stopSign)]
        return route
    }
}
