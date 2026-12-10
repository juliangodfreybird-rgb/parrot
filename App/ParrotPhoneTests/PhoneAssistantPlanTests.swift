import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
@Suite struct PhoneAssistantPlanTests {
    private let origin = Coordinate(latitude: 37, longitude: -122)

    @Test func nextRouteWaitsForTheConfirmedArrivalAndKeepsItsApprovedStops() async throws {
        let (session, control, planner) = makePlanSession()
        let firstEnd = origin.moved(meters: 0.3, heading: 90)
        let via = origin.moved(meters: 30, heading: 90)
        let end = origin.moved(meters: 50, heading: 90)
        await session.teleport(to: origin)
        let finalWrite = Suspension()
        control.write = finalWrite
        try session.startAssistantPlan([route([origin, firstEnd]), route([via, end])])

        let awaitingWrite = await waitUntil { control.writes.count > 1 }
        #expect(awaitingWrite)
        #expect(session.current == origin)
        #expect(session.assistantProgress?.number == 1)
        #expect(planner.requests.count == 1)
        finalWrite.resume()
        #expect(await waitUntil { planner.requests.count == 2 })
        #expect(planner.requests.map(\.points) == [[origin, firstEnd], [firstEnd, via, end]])
        #expect(control.writes.contains(firstEnd))

        session.settings.manualBars = 2
        session.mode = .bike
        await session.pause()
        #expect(planner.requests.count == 2)
        #expect(session.assistantProgress?.number == 2)
        await session.stop()
    }

    @Test func timedTeleportHoldsThenHandsOffToAConnectingRouteInTheStepMode() async throws {
        let (session, control, planner) = makePlanSession(duration: { $0 == 1 ? .milliseconds(150) : .seconds($0 * 60) })
        let trail = origin.moved(meters: 0.5, heading: 0)
        let farEnd = trail.moved(meters: 20, heading: 90)
        let park = try #require(WanderArea(parkPaths: [[trail, farEnd]], mode: .bike))
        try session.startAssistantPlan([
            AssistantStep(setup: .teleport(place(origin)), minutes: 1),
            AssistantStep(setup: .wander(park), minutes: 1)
        ])

        #expect(await waitUntil { session.assistantProgress?.deadline != nil })
        #expect(control.location == origin)
        #expect(planner.requests.isEmpty)
        #expect(await waitUntil { !session.isRunningAssistantPlan })
        let request = try #require(planner.requests.first)
        #expect(planner.requests.count == 1)
        #expect(request.mode == .bike)
        #expect(request.points == [origin, trail])
        #expect(control.writes.contains(trail))
        #expect(session.message == nil)
    }

    @Test func travelArrivesBeforeStayAndNextTravelStartsAtTheHeldFix() async throws {
        let (session, control, planner) = makePlanSession(duration: { $0 == 30 ? .milliseconds(300) : .seconds($0 * 60) })
        let destination = origin.moved(meters: 0.3, heading: 90)
        let end = destination.moved(meters: 0.3, heading: 90)
        await session.teleport(to: origin)
        var teleports: [AssistantPlace] = []
        try session.startAssistantPlan([
            .init(setup: .travel(to: place(destination), mode: .walk), minutes: 0),
            .init(setup: .stay(at: place(destination)), minutes: 30),
            .init(setup: .travel(to: place(end), mode: .bike), minutes: 0)
        ]) { teleports.append($0) }

        #expect(await waitUntil { session.assistantProgress?.deadline != nil })
        #expect(session.assistantProgress?.number == 2)
        #expect(control.location == destination)
        #expect(planner.requests.count == 1)
        #expect(await waitUntil { !session.isRunningAssistantPlan })
        #expect(planner.requests.map(\.points) == [[origin, destination], [destination, end]])
        #expect(planner.requests.map(\.mode) == [.walk, .bike])
        #expect(control.location == end)
        #expect(teleports.isEmpty)
        #expect(session.message == nil)
    }

    @Test func travelDeadlineStopsPlaybackAndDoesNotAdvanceThePlan() async throws {
        var durations: [Int] = []
        let (session, control, _) = makePlanSession(duration: { minutes in
            durations.append(minutes)
            return .milliseconds(100)
        })
        await session.teleport(to: origin)
        let destination = origin.moved(meters: 1_000, heading: 90)
        let next = origin.moved(meters: 1_000, heading: 0)
        try session.startAssistantPlan([
            .init(setup: .travel(to: place(destination), mode: .walk), minutes: 0),
            .init(setup: .teleport(place(next)), minutes: 0)
        ])

        #expect(await waitUntil { !session.isRunningAssistantPlan })
        #expect(durations == [58]) // Sixteen estimated minutes, tripled, plus ten.
        #expect(session.message == "Plan ended. Travel took too long to reach the destination.")
        #expect(!session.hasPlayback)
        #expect(!control.writes.contains(destination))
        #expect(!control.writes.contains(next))
    }

    @Test func skipCancelsTheOldPlannerAndNormalStopEndsThePlan() async throws {
        let (session, control, planner) = makePlanSession()
        await session.teleport(to: origin)
        let planning = Suspension()
        planner.suspension = planning
        let routeEnd = origin.moved(meters: 10, heading: 90)
        let teleport = origin.moved(meters: 25, heading: 0)
        let last = origin.moved(meters: 45, heading: 0)
        try session.startAssistantPlan([
            route([origin, routeEnd]),
            AssistantStep(setup: .teleport(place(teleport)), minutes: 1),
            AssistantStep(setup: .teleport(place(last)), minutes: 1)
        ])

        let beganPlanning = await waitUntil { planner.requests.count == 1 }
        #expect(beganPlanning)
        let firstStepID = try #require(session.assistantProgress?.stepID)
        await session.skipAssistantStep(firstStepID)
        #expect(await waitUntil { session.current == teleport })
        #expect(session.assistantProgress?.number == 2)
        await session.skipAssistantStep(firstStepID)
        #expect(session.assistantProgress?.number == 2)
        planning.resume()
        #expect(await waitUntil { planner.cancelledRequest })
        await session.stop()

        #expect(!session.isRunningAssistantPlan)
        #expect(!session.hasPlayback)
        #expect(control.writes == [origin, teleport])
        #expect(planner.requests.count == 1)
    }

    @Test func ambientDurationStartsAfterFirstConfirmedWrite() async throws {
        let (session, control, _) = makePlanSession(duration: { _ in .milliseconds(150) })
        await session.teleport(to: origin)
        let house = HouseArea(outline: [
            origin.moved(meters: 10, heading: 45),
            origin.moved(meters: 10, heading: 135),
            origin.moved(meters: 10, heading: 225),
            origin.moved(meters: 10, heading: 315)
        ])
        let write = Suspension()
        control.write = write
        let next = origin.moved(meters: 20, heading: 0)
        try session.startAssistantPlan([
            AssistantStep(setup: .house(house), minutes: 1),
            AssistantStep(setup: .teleport(place(next)), minutes: 1)
        ])

        #expect(await waitUntil { control.writes.count == 2 })
        #expect(control.writes.last == origin)
        try await Task.sleep(for: .milliseconds(250))
        #expect(session.assistantProgress?.number == 1)
        #expect(session.assistantProgress?.deadline == nil)
        write.resume()
        #expect(await waitUntil { control.location == next })
        await session.stop()
    }

    @Test func preparingAmbientDraftsLeavesThePersistedSetupsIntact() throws {
        let defaults = makeDefaults()
        let model = AmbientModel(defaults: defaults)
        let other = origin.moved(meters: 50, heading: 90)
        let wander = WanderArea(center: origin, radiusMeters: 200)
        let newWander = WanderArea(center: other, radiusMeters: 300)
        let house = HouseArea(outline: [origin, origin.moved(meters: 10, heading: 90),
                                       origin.moved(meters: 10, heading: 0)])
        let newHouse = HouseArea(outline: [other, other.moved(meters: 10, heading: 90),
                                          other.moved(meters: 10, heading: 0)])

        model.load(wander)
        model.load(house)
        model.load(newWander, persist: false)
        model.load(newHouse, persist: false)
        #expect(model.wanderArea?.center == other)
        #expect(model.houseOutline == newHouse.outline)

        let reloaded = AmbientModel(defaults: defaults)
        #expect(reloaded.wanderArea?.center == origin)
        #expect(reloaded.houseOutline == house.outline)
    }

    private func makePlanSession(duration: @escaping (Int) -> Duration = { .seconds($0 * 60) })
        -> (PhoneSession, ControlledLocation, PlanPlanner) {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.followRealRoads = true
        let control = ControlledLocation()
        let planner = PlanPlanner()
        let startSpots = StartSpotStore(locator: FakeLocator(), defaults: defaults)
        let session = PhoneSession(control: control, startSpots: startSpots, settings: settings,
                                   planner: planner, assistantStepDuration: duration)
        return (session, control, planner)
    }

    private func place(_ coordinate: Coordinate) -> AssistantPlace {
        AssistantPlace(name: "Test place", coordinate: coordinate)
    }

    private func route(_ points: [Coordinate]) -> AssistantStep {
        AssistantStep(setup: .route(stops: points.map(place), mode: .walk, speedPercent: nil), minutes: 40)
    }
}

@MainActor
private final class PlanPlanner: RoutePlanner {
    var requests: [(mode: TravelMode, points: [Coordinate])] = []
    var suspension: Suspension?
    var cancelledRequest = false

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        requests.append((mode, waypoints))
        if let suspension {
            self.suspension = nil
            await suspension.pause()
            cancelledRequest = Task.isCancelled
        }
        return try await StraightLineRoutePlanner().plan(mode: mode, waypoints: waypoints)
    }
}
