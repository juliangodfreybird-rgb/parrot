import Foundation
import Testing
@testable import ParrotAppModel
@testable import ParrotCore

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

    @Test func roadToggleSynchronouslyInvalidatesSharedTickets() throws {
        let consent = RoutePlanningConsent()
        let defaults = MemoryDefaults()
        let model = RouteModel(planner: nil, player: nil, defaults: defaults, consent: consent)
        #expect(consent.capture() == nil)
        model.chooseRealRoads(true)
        let ticket = try #require(consent.capture())
        #expect(ticket.check())

        model.chooseRealRoads(false)
        #expect(!ticket.check())
        #expect(consent.capture() == nil)
        model.chooseRealRoads(true)
        #expect(!ticket.check())
        #expect(consent.capture()?.check() == true)
    }

    @Test func revokingRoadConsentCancelsRouteAndWanderPlans() async throws {
        let planner = CancellableRoadPlanner()
        let player = RoutePlayer(locationService: MovementLocationFake(), planner: planner)
        let model = RouteModel(planner: planner, player: player, defaults: MemoryDefaults())
        model.chooseRealRoads(true)
        model.add(MapPin(coordinate: wanderCenter, name: "Start"))
        model.add(MapPin(coordinate: Coordinate(latitude: 40.001, longitude: -75), name: "End"))
        let target = PlaybackTarget.preview(timeScale: 1)
        await model.startAmbient(.wander(WanderArea(center: wanderCenter, radiusMeters: 300)), target: target)

        let startDeadline = ContinuousClock.now + .seconds(2)
        while await planner.requests < 2 && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await planner.requests == 2)

        model.chooseRealRoads(false)
        try await waitForRoute(model)
        let cancellationDeadline = ContinuousClock.now + .seconds(2)
        while await planner.cancellations < 2 && ContinuousClock.now < cancellationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await planner.cancellations == 2)
        #expect(model.plannedRoute?.source == .straightLine)
        // Town never walks without real streets, so revoking consent while loading stops it.
        guard case let .failed(error) = await player.state else {
            Issue.record("Expected Town to stop once consent was revoked.")
            return
        }
        #expect(error.code == "wander_needs_real_roads")
        await model.shutdown()
    }

    private func waitForRoute(_ model: RouteModel) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.isPlanning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isPlanning)
    }
}

private actor CancellableRoadPlanner: RoutePlanner {
    private(set) var requests = 0
    private(set) var cancellations = 0

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests += 1
        do {
            try await Task.sleep(for: .seconds(10))
        } catch {
            cancellations += 1
            throw ParrotError(code: "cancelled", message: "Route planning was cancelled.")
        }
        return try await StraightLineRoutePlanner().plan(mode: mode, waypoints: waypoints)
    }
}

final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func set(_ value: Bool, forKey defaultName: String) { values[defaultName] = value }
}

actor CountingRoadPlanner: RoutePlanner {
    private(set) var requests = 0

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests += 1
        var route = try await StraightLineRoutePlanner().plan(mode: mode, waypoints: waypoints)
        route.source = .roads
        return route
    }
}
