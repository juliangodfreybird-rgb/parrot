import Foundation
import Testing
@testable import ParrotCore

private let houseOrigin = Coordinate(latitude: 37.0, longitude: -122.4)
private let noon = Date(timeIntervalSince1970: 1_700_000_000)

private func houseCorner(_ east: Double, _ north: Double) -> Coordinate {
    MovementGeodesy.offset(from: houseOrigin, east: east, north: north)
}

/// An L shape, 12 m x 12 m with a 6 m x 6 m notch cut out of the north-east.
private let lOutline = [houseCorner(0, 0), houseCorner(12, 0), houseCorner(12, 6), houseCorner(6, 6),
                        houseCorner(6, 12), houseCorner(0, 12)]
private let rectOutline = [houseCorner(0, 0), houseCorner(10, 0), houseCorner(10, 8), houseCorner(0, 8)]

private func plane(for outline: [Coordinate]) -> (AmbientPlane, AmbientPolygon) {
    let origin = Coordinate(latitude: outline.map(\.latitude).reduce(0, +) / Double(outline.count),
                            longitude: outline.map(\.longitude).reduce(0, +) / Double(outline.count))
    let plane = AmbientPlane(origin: origin)
    return (plane, AmbientPolygon(outline.map(plane.local)))
}

/// A UTC instant whose local solar time at the test house (UTC-8) is `hour:minute`.
private func houseTime(hour: Int, minute: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let utc = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: hour, minute: minute))!
    return utc.addingTimeInterval(8 * 3_600)
}

struct AmbientHouseTests {
    private func run(_ source: HouseSource, seconds: Double, dt: Double = 1) -> [MovementSample] {
        var samples: [MovementSample] = []
        var elapsed = 0.0
        while elapsed < seconds {
            elapsed += dt
            samples.append(source.advance(by: dt))
        }
        return samples
    }

    @Test(arguments: [0, 1])
    func positionsStayInsideConvexAndConcaveOutlines(shape: Int) throws {
        let outline = shape == 0 ? rectOutline : lOutline
        let (plane, polygon) = plane(for: outline)
        let source = try HouseSource(area: HouseArea(outline: outline), settings: .init(), seed: 5, start: houseTime(hour: 12))
        let samples = run(source, seconds: 12 * 3_600, dt: 4)
        var moved = false
        for sample in samples {
            let onPath = plane.local(sample.onPath)
            #expect(polygon.outsideDistance(onPath) < 0.2)
            let reported = plane.local(sample.reported)
            #expect(polygon.outsideDistance(reported) <= 2)
            #expect(AmbientPolygon.length(reported - onPath) <= 4.001)
            #expect(sample.speedMps < 1.6)
            if sample.speedMps > 0.2 { moved = true }
        }
        #expect(moved)
    }

    @Test func movesAroundTheNotchOfAnLShapedHouse() throws {
        let (plane, polygon) = plane(for: lOutline)
        let source = try HouseSource(area: HouseArea(outline: lOutline), settings: .init(gpsWobble: false), seed: 1, start: houseTime(hour: 12))
        // Far end of each arm: a straight line between them crosses the notch.
        let a = plane.local(houseCorner(11, 1)), b = plane.local(houseCorner(2, 11))
        #expect(!polygon.segmentIsInside(a, b))
        let path = try #require(source.route(from: a, to: b))
        #expect(path.count > 2)
        for (p, q) in zip(path, path.dropFirst()) { #expect(polygon.segmentIsInside(p, q)) }
    }

    @Test func movesSlowlyInShortHopsAndLingers() throws {
        let source = try HouseSource(area: HouseArea(outline: rectOutline), settings: .init(gpsWobble: false), seed: 8, start: houseTime(hour: 12))
        let samples = run(source, seconds: 6 * 3_600, dt: 2)
        #expect(samples.map(\.speedMps).max()! < 1.3)
        let stationary = samples.filter { $0.speedMps < 0.05 }.count
        #expect(Double(stationary) / Double(samples.count) > 0.6)
        // Whole-run travel stays small: hops of a few metres with long sits.
        #expect(samples.last!.distanceCoveredMeters < 6 * 3_600 * 0.1)
        #expect(samples.last!.distanceCoveredMeters > 20)
    }

    @Test func activityDescriptions() throws {
        let source = try HouseSource(area: HouseArea(outline: rectOutline), settings: .init(), seed: 8, start: houseTime(hour: 12))
        var seen = Set<String>()
        var elapsed = 0.0
        while elapsed < 4 * 3_600 {
            elapsed += 2
            _ = source.advance(by: 2)
            seen.insert(source.activity?.description ?? "")
        }
        #expect(seen == ["Hanging out", "Moving around the house"])
    }

    @Test func bedroomAtNightStaysPut() throws {
        let bedroom = houseCorner(2, 2)
        let (plane, _) = plane(for: lOutline)
        let bed = plane.local(bedroom)
        let source = try HouseSource(area: HouseArea(outline: lOutline, bedroom: bedroom), settings: .init(), seed: 3,
                                     start: houseTime(hour: 23, minute: 30))
        let samples = run(source, seconds: 5 * 3_600, dt: 5)
        for sample in samples {
            #expect(AmbientPolygon.length(plane.local(sample.onPath) - bed) <= 1.6)
        }
        #expect(source.activity?.description == "Asleep in the bedroom")
        #expect(source.activity?.kind == .sleeping)
        let wake = try #require(source.activity?.until)
        #expect(HouseSource.localSecondsOfDay(wake, longitude: houseOrigin.longitude) == 7 * 3_600)
    }

    @Test func goesToBedWhenNightFallsAndWakesInTheMorning() throws {
        let bedroom = houseCorner(2, 2)
        let (plane, _) = plane(for: lOutline)
        let bed = plane.local(bedroom)
        let source = try HouseSource(area: HouseArea(outline: lOutline, bedroom: bedroom), settings: .init(gpsWobble: false), seed: 12,
                                     start: houseTime(hour: 22, minute: 30))
        var elapsed = 0.0
        var fellAsleepAt: Double?
        var wokeAt: Double?
        while elapsed < 10 * 3_600 {
            elapsed += 5
            let sample = source.advance(by: 5)
            let asleep = source.activity?.kind == .sleeping
            if asleep, fellAsleepAt == nil { fellAsleepAt = elapsed }
            if fellAsleepAt != nil, !asleep, wokeAt == nil { wokeAt = elapsed }
            if asleep { #expect(AmbientPolygon.length(plane.local(sample.onPath) - bed) <= 1.6) }
        }
        let slept = try #require(fellAsleepAt)
        let woke = try #require(wokeAt)
        #expect(slept > 3_600 * 0.5 && slept < 3_600 * 1.5)   // 23:00 after a walk to the bedroom
        #expect(woke > 8.4 * 3_600 && woke < 8.6 * 3_600)   // 07:00
    }

    @Test func daytimeNeverSleepsAndNoBedroomNeverSleeps() throws {
        for (bedroom, hour) in [(houseCorner(2, 2) as Coordinate?, 12), (nil, 2)] {
            let source = try HouseSource(area: HouseArea(outline: lOutline, bedroom: bedroom), settings: .init(), seed: 4,
                                         start: houseTime(hour: hour))
            var elapsed = 0.0
            while elapsed < 3 * 3_600 {
                elapsed += 5
                _ = source.advance(by: 5)
                #expect(source.activity?.kind != .sleeping)
            }
        }
    }

    @Test func solarOffsetFromLongitude() {
        // 12:00 UTC at longitude 0 is local noon; at -122.4 (UTC-8) it is 04:00.
        let utcNoon = Date(timeIntervalSince1970: 1_700_000_000 - 1_700_000_000.truncatingRemainder(dividingBy: 86_400) + 43_200)
        #expect(HouseSource.localSecondsOfDay(utcNoon, longitude: 0) == 43_200)
        #expect(HouseSource.localSecondsOfDay(utcNoon, longitude: -122.4) == 4 * 3_600)
        #expect(HouseSource.isNight(at: utcNoon, longitude: -122.4))
        #expect(!HouseSource.isNight(at: utcNoon, longitude: 0))
    }

    @Test func invalidOutlinesAreRejectedWithPlainEnglish() {
        #expect(throws: ParrotError.self) {
            _ = try HouseSource(area: HouseArea(outline: [houseOrigin, houseCorner(5, 0)]), settings: .init(), seed: 1, start: noon)
        }
    }

    @Test func houseIsDeterministic() throws {
        let a = try HouseSource(area: HouseArea(outline: lOutline), settings: .init(), seed: 99, start: noon)
        let b = try HouseSource(area: HouseArea(outline: lOutline), settings: .init(), seed: 99, start: noon)
        #expect(run(a, seconds: 3_600) == run(b, seconds: 3_600))
    }

    @Test func oversizedOrOverComplicatedOutlinesAreRefused() throws {
        func refused(_ outline: [Coordinate]) {
            do {
                _ = try HouseSource(area: HouseArea(outline: outline), settings: .init(), seed: 1, start: houseTime(hour: 12))
                Issue.record("The outline should be refused.")
            } catch {
                let failure = error as? ParrotError
                #expect(failure?.code == "house_bad_outline")
                #expect(failure?.message.contains("too big") == true)
            }
        }
        refused([houseOrigin, houseCorner(300, 0), houseCorner(300, 20), houseCorner(0, 20)])
        let many = (0..<80).map { i -> Coordinate in
            let angle = Double(i) / 80 * 2 * .pi
            return houseCorner(10 * cos(angle), 10 * sin(angle))
        }
        refused(many)
        // A big-but-allowed house still builds and searches quickly.
        let source = try HouseSource(area: HouseArea(outline: [houseOrigin, houseCorner(180, 0), houseCorner(180, 150), houseCorner(0, 150)]),
                                     settings: .init(gpsWobble: false), seed: 1, start: houseTime(hour: 12))
        _ = run(source, seconds: 600)
    }

    private func distinctReports(_ samples: [MovementSample]) -> Int {
        zip(samples, samples.dropFirst()).filter { $0.0.reported != $0.1.reported }.count
    }

    @Test(arguments: [1, 5])
    func firstDaytimeRestUsesTheActivityLevel(level: Int) throws {
        let day = HouseSource.dayBehaviour(level: level)
        let source = try HouseSource(area: HouseArea(outline: rectOutline, activityLevel: level),
                                     settings: .init(gpsWobble: true, signal: .manual(.four)), seed: 8,
                                     start: houseTime(hour: 12))
        let initial = source.advance(by: 0)
        let samples = run(source, seconds: day.refix.upperBound)
        let firstRefix = try #require(samples.first { $0.reported != initial.reported })
        #expect(day.refix.contains(firstRefix.elapsed))
        #expect(firstRefix.onPath == initial.onPath)
        #expect(MovementGeodesy.distance(from: firstRefix.onPath, to: firstRefix.reported) <= day.refixMeters.upperBound + 0.001)
    }

    @Test func firstNighttimeRestUsesTheNightIntervalEvenWithWeakSignal() throws {
        let area = HouseArea(outline: rectOutline, bedroom: houseCorner(5, 4), activityLevel: 5)
        let source = try HouseSource(area: area, settings: .init(gpsWobble: true, signal: .manual(.one)),
                                     seed: 8, start: houseTime(hour: 23))
        let initial = source.advance(by: 0)
        let samples = run(source, seconds: 3_600)
        let firstRefix = try #require(samples.first { $0.reported != initial.reported })
        #expect((1_200...3_600).contains(firstRefix.elapsed))
        #expect(firstRefix.onPath == initial.onPath)
        #expect(MovementGeodesy.distance(from: firstRefix.onPath, to: firstRefix.reported) <= 2.001)
    }

    @Test func daytimeActivityRisesWithTheLevel() throws {
        var averages: [Double] = []
        for level in 1...5 {
            var total = 0
            for seed in [1, 2, 3, 4] as [UInt64] {
                let source = try HouseSource(area: HouseArea(outline: lOutline, activityLevel: level),
                                             settings: .init(gpsWobble: true), seed: seed, start: houseTime(hour: 12))
                total += distinctReports(run(source, seconds: 3_600))
            }
            averages.append(Double(total) / 4)
        }
        print("House day position changes per hour by level:", averages)
        for (a, b) in zip(averages, averages.dropFirst()) { #expect(a < b, "\(averages)") }
        #expect(averages[0] < 40)
    }

    @Test func aHouseAtNightBarelyMoves() throws {
        let bedroom = houseCorner(2, 2)
        for seed in [1, 2] as [UInt64] {
            let source = try HouseSource(area: HouseArea(outline: lOutline, bedroom: bedroom), settings: .init(gpsWobble: true),
                                         seed: seed, start: houseTime(hour: 23))
            let samples = run(source, seconds: 8 * 3_600, dt: 5)
            let anchor = samples[0].onPath
            #expect(distinctReports(samples) <= 20)
            for sample in samples {
                #expect(MovementGeodesy.distance(from: anchor, to: sample.reported) <= 2.5)
                #expect(MovementGeodesy.distance(from: anchor, to: sample.onPath) <= 0.5)
            }
        }
    }
}
