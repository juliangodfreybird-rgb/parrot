import Foundation
import Testing
@testable import ParrotCore

struct TownOutingTests {
    @Test(arguments: [UInt64(7), 24, 64])
    func twoHourOutingExploresAndSpreadsVisits(seed: UInt64) throws {
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-12T10:30:00Z"))
        var builder = StreetGraph.Builder()
        var nodes: [[Int]] = []
        for row in 0...6 {
            var street: [Int] = []
            for col in 0...6 {
                let node = builder.node(wanderPoint(Double(col - 3) * 85, Double(row - 3) * 85))
                if let west = street.last {
                    builder.connect(west, node, name: row == 3 ? "Nassau St" : "Side St \(row)",
                                    walkingCost: row == 3 ? 1.35 : 1, busyRoad: row == 3)
                }
                if row > 0 { builder.connect(nodes[row - 1][col], node, name: "Lane \(col)") }
                street.append(node)
            }
            nodes.append(street)
        }
        var places = (0..<25).map {
            TownPlace(coordinate: wanderPoint(Double($0 - 12) * 6, 8), kind: .shop, name: "Shop \($0)")
        }
        places += (0..<7).map {
            TownPlace(coordinate: wanderPoint(Double($0 - 3) * 22, -6), kind: .restaurant, name: "Restaurant \($0)")
        }
        places += [
            TownPlace(coordinate: wanderPoint(255, 170), kind: .shop, name: "Bookshop"),
            TownPlace(coordinate: wanderPoint(-255, 170), kind: .cafe, name: "North Café"),
            TownPlace(coordinate: wanderPoint(-170, -170), kind: .shop, name: "Hardware"),
            TownPlace(coordinate: wanderPoint(170, -170), kind: .bakery, name: "South Bakery"),
        ]

        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderCenter)
        let town = try TownWander(area: area, settings: .init(gpsWobble: false),
                                  seed: seed, start: start, signal: nil, timeZone: .gmt)
        #expect(town.useStreets(builder.build(places: places)))
        _ = town.advance(by: 0)
        var exploring = 0
        var moving = 0
        var visits: [(place: TownPlace, arrival: Double, dwell: Double)] = []
        var previous: AmbientActivity?
        var leftCircle = false
        for _ in 0..<7_200 {
            let sample = town.advance(by: 1)
            let activity = town.activity
            leftCircle = leftCircle || !town.request.contains(sample.onPath)
            if sample.speedMps > 0.05 {
                moving += 1
                if activity?.description.hasPrefix("Strolling") == true { exploring += 1 }
            }
            if activity != previous, let until = activity?.until,
               let place = places.first(where: { activity?.description == "At \($0.name ?? "") (\($0.kind.rawValue))" }) {
                visits.append((place, sample.elapsed, until.timeIntervalSince(start) - sample.elapsed))
            }
            previous = activity
        }
        let share = Double(exploring) / Double(moving)
        #expect((0.35...0.65).contains(share), "Exploration share \(share)")
        #expect(!leftCircle)
        #expect(visits.count >= 2)
        #expect(visits.contains { a in visits.contains { b in
            MovementGeodesy.distance(from: a.place.coordinate, to: b.place.coordinate) > 150
        } })
        let meals = visits.filter { $0.place.kind == .restaurant }
        #expect(meals.count <= 1)
        #expect(meals.allSatisfy { (3_600..<7_200).contains($0.arrival) })
        let refreshments = visits.filter { [.cafe, .bakery, .iceCream].contains($0.place.kind) }
        #expect(zip(refreshments, refreshments.dropFirst()).allSatisfy { $1.arrival - $0.arrival >= 5_400 })
        #expect(visits.filter { $0.place.kind == .shop }.allSatisfy { (240...1_080).contains($0.dwell) })
    }

    @Test func shopVisitsUseTheShortRangeAboutEightyPercentOfTheTime() {
        let kind = TownPlace.Kind.shop
        var random = SplitMix64(state: 17)
        let durations = (0..<1_000).map { _ in kind.dwell(random: &random, minutes: kind.dwellMinutes) / 60 }
        #expect(durations.allSatisfy { (4...18).contains($0) })
        #expect((170...230).contains(durations.filter { $0 > 10 }.count))
    }

    @Test func mealHistoryAppliesBothTheWindowAndElapsedTime() throws {
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-12T13:55:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var history = TownVisitHistory()
        let restaurant = TownPlace(coordinate: wanderCenter, kind: .restaurant)
        history.record(restaurant, at: start, minute: 835, calendar: calendar)
        #expect(!history.allows(.restaurant, at: start.addingTimeInterval(240), minute: 839, calendar: calendar))
        // Exercise the interval independently of the meal window with a late lunch.
        #expect(!history.allows(.restaurant, at: start.addingTimeInterval(8_999), minute: 1050, calendar: calendar))
        #expect(history.allows(.restaurant, at: start.addingTimeInterval(12_900), minute: 1050, calendar: calendar))
    }
}
