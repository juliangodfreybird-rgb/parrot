import Foundation
import Testing
@testable import ParrotCore

struct MovementSimulatorLagTests {
    @Test func spikeCountSpacingAndPassSeedFollowTheRouteDuration() {
        for (duration, count) in [(599.9, 0), (600, 1), (1_199, 1), (1_200, 2), (1_800, 3), (3_600, 6)] {
            let spikes = MovementSimulatorLag.schedule(
                expectedDuration: duration, earliestArrival: duration, seed: 15, pass: 0
            )
            #expect(spikes.count == count)
            #expect(spikes.allSatisfy {
                $0.start >= 60 && Double($0.end) <= duration - 60 && (11...16).contains($0.end - $0.start)
            })
            #expect(zip(spikes, spikes.dropFirst()).allSatisfy { $1.start - $0.start >= 180 })
        }

        func starts(seed: UInt64, pass: UInt64) -> [Int] {
            MovementSimulatorLag.schedule(expectedDuration: 1_800, earliestArrival: 1_800, seed: seed, pass: pass)
                .map(\.start)
        }
        #expect(starts(seed: 15, pass: 0) == starts(seed: 15, pass: 0))
        #expect(starts(seed: 15, pass: 0) != starts(seed: 42, pass: 0))
        #expect(starts(seed: 15, pass: 0) != starts(seed: 15, pass: 1))
    }

    @Test func weakSignalReceivesAboutFourTimesAsManySpikesOnEqualLengthHalves() {
        var weak = 0
        var uniform = 0
        for seed in UInt64(0)..<2_000 {
            let weighted = MovementSimulatorLag.schedule(
                expectedDuration: 610, earliestArrival: 610, seed: seed, pass: 0
            ) { $0 < 305 ? .one : .four }
            let manual = MovementSimulatorLag.schedule(
                expectedDuration: 610, earliestArrival: 610, seed: seed, pass: 0
            )
            weak += weighted.filter { $0.start < 305 }.count
            uniform += manual.filter { $0.start < 305 }.count
        }
        // The final margin includes the 16-second hold, leaving a few more starts in the first half.
        #expect((1_540...1_700).contains(weak))
        #expect((970...1_100).contains(uniform))
    }

    @Test func theSimulatorUsesSegmentSignalInAutoAndUniformPlacementInManual() throws {
        let duration = 610.5
        let origin = Coordinate(latitude: 0, longitude: 0)
        let middle = MovementGeodesy.destination(from: origin, bearing: 90, distance: duration * 5)
        let end = MovementGeodesy.destination(from: origin, bearing: 90, distance: duration * 10)
        let segments = [
            RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: 10, signalEstimate: .one),
            RouteSegment(startIndex: 1, endIndex: 2, typicalSpeedMps: 10, signalEstimate: .four),
        ]
        var route = movementTestRoute(mode: .drive, path: [origin, middle, end], segments: segments)
        route.expectedDuration = duration
        for seed in UInt64(0)..<12 {
            for setting in [SignalSetting.auto, .manual(.one), .manual(.four)] {
                let signalAt: ((Int) -> SignalLevel)? = switch setting {
                case .auto: { Double($0) < duration / 2 ? .one : .four }
                case .manual: nil
                }
                let spikes = MovementSimulatorLag.schedule(expectedDuration: duration, earliestArrival: duration,
                                                           seed: seed, pass: 0, signalAt: signalAt)
                let spike = try #require(spikes.first)
                var simulator = MovementSimulator(route: route, settings: .init(gpsWobble: true, signal: setting),
                                                  seed: seed)
                #expect(simulator.advance(by: Double(spike.end) - 0.25).lagging)
                let recovery = simulator.advance(by: 0.25)
                #expect(!recovery.lagging)
                #expect(recovery.reported == recovery.onPath)
            }
        }
    }

    @Test func weightingKeepsMultipleSpikesSpacedAndWithinMargins() {
        for seed in UInt64(0)..<150 {
            let spikes = MovementSimulatorLag.schedule(
                expectedDuration: 3_600, earliestArrival: 1_050, seed: seed, pass: 1,
                startTick: 1_000, previousStart: 900
            ) { $0 < 525 ? .one : .four }
            #expect(spikes.count == 5)
            #expect(spikes.allSatisfy {
                $0.start >= 1_080 && $0.end <= 1_990 && (11...16).contains($0.end - $0.start)
            })
            #expect(zip(spikes, spikes.dropFirst()).allSatisfy { $1.start - $0.start >= 180 })
        }
    }

    @Test(arguments: SignalLevel.allCases)
    func majorSpikesFreezeThroughTurnsAndReleaseToTheTruePosition(level: SignalLevel) throws {
        let seed: UInt64 = 15
        let duration = 1_801.5
        let spikes = MovementSimulatorLag.schedule(
            expectedDuration: 1_800, earliestArrival: duration, seed: seed, pass: 0
        )
        let first = try #require(spikes.first)
        let origin = Coordinate(latitude: 0, longitude: 0)
        let straight = MovementGeodesy.destination(from: origin, bearing: 90, distance: duration * 10)
        let settings = MovementSettings(gpsWobble: true, signal: .manual(level))
        let segments = [RouteSegment(startIndex: 0, endIndex: 2, typicalSpeedMps: 10)]
        let probeRoute = movementTestRoute(mode: .drive, path: [origin, straight], segments: [
            RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: 10)
        ])
        var probe = MovementSimulator(route: probeRoute, settings: settings, seed: seed)
        let cornerDistance = probe.advance(by: Double(first.start + 4)).distanceCoveredMeters
        let corner = MovementGeodesy.destination(from: origin, bearing: 90, distance: cornerDistance)
        let end = MovementGeodesy.destination(from: corner, bearing: 0, distance: duration * 10 - cornerDistance)
        var route = movementTestRoute(mode: .drive, path: [origin, corner, end], segments: segments)
        route.expectedDuration = 1_800

        var simulator = MovementSimulator(route: route, settings: settings, seed: seed)
        var replay = simulator
        var sample = simulator.advance(by: 0)
        var turnedDuringHold = false
        for spike in spikes {
            let advance = Double(spike.start) - sample.elapsed
            sample = simulator.advance(by: advance)
            _ = replay.advance(by: advance - 0.25)
            #expect(sample == replay.advance(by: 0.25))

            let anchor = sample
            var delivery = RoutePlayer.Delivery.idle
            let offered = delivery.offer(anchor.reported, lagging: false, shouldReport: true)
            let queued = try #require(offered)
            let claimed = delivery.claim(queued)
            let token = try #require(claimed)
            for _ in 0..<(4 * (spike.end - spike.start) - 1) {
                sample = simulator.advance(by: 0.25)
                #expect(sample == replay.advance(by: 0.25))
                #expect(sample.reported == anchor.reported)
                #expect(sample.lagging)
                #expect(sample.signalLevel == level)
                #expect(sample.distanceCoveredMeters > anchor.distanceCoveredMeters)
                #expect(delivery.offer(sample.reported, lagging: sample.lagging, shouldReport: true) == nil)
                if sample.headingDegrees < 10, anchor.headingDegrees > 80 { turnedDuringHold = true }
            }
            #expect(token.isRevoked)
            sample = simulator.advance(by: 0.25)
            #expect(sample == replay.advance(by: 0.25))
            #expect(!sample.lagging)
            #expect(sample.reported == sample.onPath)
            #expect(MovementGeodesy.distance(from: anchor.reported, to: sample.reported) > 50)
            delivery = .idle
            #expect(delivery.offer(sample.reported, lagging: sample.lagging, shouldReport: true)?.coordinate
                    == sample.onPath)
        }
        #expect(turnedDuringHold)
        #expect(!sample.finished)
    }

    @Test(arguments: [RepeatMode.loop, .backAndForth])
    func aRepeatingRouteGetsOneNewSpikeEveryPass(repeatMode: RepeatMode) {
        let origin = Coordinate(latitude: 0, longitude: 0)
        let middle = MovementGeodesy.destination(from: origin, bearing: 90, distance: 3_050)
        let path = repeatMode == .loop ? [origin, middle, origin] : [
            origin, MovementGeodesy.destination(from: origin, bearing: 90, distance: 6_100)
        ]
        let segments = [RouteSegment(startIndex: 0, endIndex: path.count - 1, typicalSpeedMps: 10)]
        var route = movementTestRoute(mode: .drive, path: path, segments: segments)
        route.expectedDuration = 610
        let settings = MovementSettings(repeatMode: repeatMode, gpsWobble: false, signal: .manual(.four))
        var simulator = MovementSimulator(route: route, settings: settings, seed: 15)
        var previous = simulator.advance(by: 0)
        var passStart = 0
        var holdStart: Int?
        var starts: [[Int]] = [[]]
        var previousStart: Int?
        for tick in 1...2_500 {
            let sample = simulator.advance(by: 1)
            if previous.progress > sample.progress {
                if starts.count == 3 { break }
                starts.append([])
                passStart = tick
            }
            if sample.lagging {
                if holdStart == nil { holdStart = tick }
            } else if let start = holdStart {
                if tick - start >= 10 {
                    starts[starts.count - 1].append(start - passStart)
                    if let previousStart { #expect(start - previousStart >= 179) }
                    previousStart = start
                    #expect(sample.reported == sample.onPath)
                }
                holdStart = nil
            }
            previous = sample
        }
        #expect(starts.map(\.count) == [1, 1, 1])
        #expect(Set(starts.compactMap(\.first)).count > 1)
    }
}
