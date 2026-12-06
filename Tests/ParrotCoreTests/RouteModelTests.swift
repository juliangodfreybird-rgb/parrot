import Foundation
import ParrotCore
import Testing
@testable import ParrotAppModel

@MainActor
struct RouteModelTests {
    @Test func roadPlanningRequiresOptInAndPreferencePersists() async throws {
        let defaults = MemoryDefaults()
        let planner = CountingRoadPlanner()
        let model = RouteModel(planner: planner, player: nil, defaults: defaults)
        let start = MapPin(coordinate: Coordinate(latitude: 1, longitude: 2), name: "Start")
        let end = MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "End")
        model.add(start)
        model.add(end)

        #expect(model.followRealRoads == nil)
        #expect(!model.isPlanning)
        #expect(model.plannedRoute == nil)
        #expect(await planner.requests == 0)

        model.chooseRealRoads(false)
        try await waitForRoute(model)
        #expect(model.plannedRoute?.source == .straightLine)
        #expect(model.planningError == nil)
        #expect(await planner.requests == 0)
        #expect(RouteModel(planner: planner, player: nil, defaults: defaults).followRealRoads == false)

        model.chooseRealRoads(true)
        try await waitForRoute(model)
        #expect(model.plannedRoute?.source == .roads)
        #expect(await planner.requests == 1)
        #expect(RouteModel(planner: planner, player: nil, defaults: defaults).followRealRoads == true)

        model.chooseRealRoads(false)
        try await waitForRoute(model)
        #expect(model.plannedRoute?.source == .straightLine)
        #expect(await planner.requests == 1)
    }

    private func waitForRoute(_ model: RouteModel) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while model.isPlanning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isPlanning)
    }
}

final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func set(_ value: Bool, forKey defaultName: String) { values[defaultName] = value }
}

private actor CountingRoadPlanner: RoutePlanner {
    private(set) var requests = 0

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests += 1
        var route = try await StraightLineRoutePlanner().plan(mode: mode, waypoints: waypoints)
        route.source = .roads
        return route
    }
}
