import Foundation
import Testing
@testable import ParrotCore

struct TownReviewTests {
    @Test func explicitStartSkipsANearerDisconnectedStreetOutsideTheCircle() throws {
        let start = wanderPoint(200, 0)
        var builder = StreetGraph.Builder()
        let disconnectedA = builder.node(wanderPoint(190, 0))
        let disconnectedB = builder.node(wanderPoint(210, 0))
        builder.connect(disconnectedA, disconnectedB)
        let connectedA = builder.node(wanderPoint(50, 30))
        let connectedB = builder.node(wanderPoint(220, 30))
        builder.connect(connectedA, connectedB)
        let source = try town(start: start)
        #expect(source.useStreets(builder.build()))
        let snapped = source.advance(by: 0).onPath
        #expect(MovementGeodesy.distance(from: snapped, to: wanderPoint(200, 30)) < 0.05)
        #expect((0..<220).map { _ in source.advance(by: 1).onPath }.contains {
            MovementGeodesy.distance(from: wanderCenter, to: $0) < 150
        })
    }

    @Test func defaultStartPrefersTheNearestConnectedStreetInTheBand() throws {
        var builder = StreetGraph.Builder()
        let farA = builder.node(wanderPoint(-110, 0)), farB = builder.node(wanderPoint(-120, 0))
        let nearA = builder.node(wanderPoint(45, 0)), nearB = builder.node(wanderPoint(55, 0))
        builder.connect(farA, farB)
        builder.connect(nearA, nearB)
        let source = try town()
        #expect(source.useStreets(builder.build()))
        let start = source.advance(by: 0).onPath
        #expect([builder.nodes[nearA], builder.nodes[nearB]].contains(start))
    }

    @Test(arguments: [0.4, 250])
    func defaultStartPacesOnTinyOrCrossingOnlyStreet(length: Double) throws {
        var builder = StreetGraph.Builder()
        let a = builder.node(length < 1 ? wanderCenter : wanderPoint(-length, 0))
        let b = builder.node(wanderPoint(length, 0))
        builder.connect(a, b)
        let source = try town()
        #expect(source.useStreets(builder.build()))
        let first = source.advance(by: 0)
        #expect(MovementGeodesy.distance(from: wanderCenter, to: first.onPath) < 0.05)
        let samples = (0..<400).map { _ in source.advance(by: 0.2) }
        #expect((samples.last?.distanceCoveredMeters ?? 0) > 2)
        #expect(samples.allSatisfy { source.request.contains($0.onPath) })
        #expect(Set(samples.map(\.onPath)).count > 2)
    }

    @Test func buildingEntranceUsesTheStreetNodeNearestTheDoor() throws {
        let door = wanderPoint(50, 5)
        let place = TownPlace(coordinate: wanderPoint(0, 18), kind: .cafe, openingHours: "24/7", entrance: door)
        let samples = try visit(place, buildings: [])
        #expect(samples.last == door)
        #expect(samples.dropLast().filter { $0.latitude > wanderPoint(0, 1).latitude }.allSatisfy {
            abs($0.longitude - door.longitude) < 0.000001
        })
    }

    @Test func obstructedEntryUsesTheSidewalkAndDistantPlaceDwellsOutside() throws {
        let blocker = TownBuilding(id: 1, outline: [
            wanderPoint(-8, 4), wanderPoint(8, 4), wanderPoint(8, 10), wanderPoint(-8, 10),
        ])
        let blocked = TownPlace(coordinate: wanderPoint(0, 18), kind: .cafe, openingHours: "24/7")
        let distant = TownPlace(coordinate: wanderPoint(0, 26), kind: .cafe, openingHours: "24/7")
        for (place, buildings) in [(blocked, [blocker]), (distant, [])] {
            let samples = try visit(place, buildings: buildings)
            #expect(samples.last == wanderCenter)
            #expect(samples.allSatisfy { $0.latitude < wanderPoint(0, 1).latitude })
        }
    }

    @Test func obstructedEntryUsesAnotherNearbyStreetNodeWhenClear() throws {
        let blocker = TownBuilding(id: 1, outline: [
            wanderPoint(-2, 4), wanderPoint(2, 4), wanderPoint(2, 8), wanderPoint(-2, 8),
        ])
        let door = wanderPoint(0, 12)
        let place = TownPlace(coordinate: door, kind: .cafe, openingHours: "24/7")
        let samples = try visit(place, buildings: [blocker], eastNode: 14)
        #expect(samples.last == door)
        #expect(samples.filter {
            $0.latitude > wanderPoint(0, 4.1).latitude && $0.latitude < wanderPoint(0, 7.9).latitude
        }.allSatisfy { $0.longitude > wanderPoint(2, 0).longitude })
    }

    @Test func localTimeControlsTownOpeningHours() throws {
        let cafe = TownPlace(coordinate: wanderCenter, kind: .cafe, openingHours: "We 08:00-09:00")
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderCenter), b = builder.node(wanderPoint(50, 0))
        builder.connect(a, b)
        let graph = builder.build(places: [cafe])
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-09T13:15:00Z"))
        let source = try town(start: wanderCenter, date: date)
        #expect(source.useStreets(graph))
        _ = source.advance(by: 0)
        _ = source.advance(by: 2)
        #expect(source.activity?.kind == .lingering)
    }

    @Test(arguments: [
        (40.7, -74.0, "America/New_York"), (41.9, -87.6, "America/Chicago"),
        (39.7, -105.0, "America/Denver"), (37.8, -122.4, "America/Los_Angeles"),
        (61.2, -149.9, "America/Anchorage"), (21.3, -157.8, "Pacific/Honolulu"),
        (51.5, -0.1, "Europe/London"), (48.9, 2.3, "Europe/Paris"),
        (37.9, 23.7, "Europe/Athens"),
    ])
    func geographiesUseRegionalTimeZones(_ location: (Double, Double, String)) {
        #expect(TownTimeZone.at(Coordinate(latitude: location.0, longitude: location.1)).identifier == location.2)
    }

    @Test func longitudeFallbackIsAFixedOffset() throws {
        let zone = TownTimeZone.at(Coordinate(latitude: -20, longitude: 31))
        #expect(zone.secondsFromGMT() == 7200)
        #expect(!zone.isDaylightSavingTime())
    }

    @Test func openingHoursHandleRuleReplacementListsClosuresAndOvernight() {
        let hours = TownOpeningHours("Mo-Su 08:00-18:00; Mo, We-Th 10:00-12:00, 14:00-16:00; Tu closed; Fr 20:00-26:00; PH off",
                                     defaults: 0..<1440)
        #expect(!hours.isOpen(weekday: 1, minute: 9 * 60))
        #expect(hours.isOpen(weekday: 1, minute: 10 * 60))
        #expect(!hours.isOpen(weekday: 3, minute: 13 * 60))
        #expect(hours.isOpen(weekday: 4, minute: 15 * 60))
        #expect(!hours.isOpen(weekday: 2, minute: 10 * 60))
        #expect(!hours.isOpen(weekday: 5, minute: 10 * 60))
        #expect(hours.isOpen(weekday: 6, minute: 119))
        #expect(!hours.isOpen(weekday: 6, minute: 120))
        let replaced = TownOpeningHours("Fr 20:00-26:00; Fr 22:00-23:00", defaults: 0..<1440)
        #expect(!replaced.isOpen(weekday: 6, minute: 60))
        let timedClosure = TownOpeningHours("24/7; Tu 10:00-11:00 off", defaults: 0..<1440)
        #expect(!timedClosure.isOpen(weekday: 2, minute: 630))
        #expect(timedClosure.isOpen(weekday: 2, minute: 690))
        let unknown = TownOpeningHours("Mo 09:00-17:00; Tu sunrise-sunset", defaults: 540..<1200)
        #expect(unknown.isOpen(weekday: 2, minute: 540))
        #expect(!unknown.isOpen(weekday: 2, minute: 539))
    }

    private func town(start: Coordinate? = nil, date: Date = .now) throws -> TownWander {
        try TownWander(area: WanderArea(center: wanderCenter, radiusMeters: 150, startPoint: start),
                       settings: .init(gpsWobble: false), seed: 12, start: date, signal: nil)
    }

    private func visit(_ place: TownPlace, buildings: [TownBuilding], eastNode: Double = 50) throws -> [Coordinate] {
        var builder = StreetGraph.Builder()
        let a = builder.node(wanderCenter), b = builder.node(wanderPoint(eastNode, 0))
        builder.connect(a, b)
        let source = try town(start: wanderCenter)
        #expect(source.useStreets(builder.build(places: [place], buildings: buildings)))
        var samples: [Coordinate] = []
        for _ in 0..<240 {
            samples.append(source.advance(by: 1).onPath)
            if source.activity?.kind == .lingering { return samples }
        }
        Issue.record("The walker did not reach the stop.")
        return samples
    }
}
