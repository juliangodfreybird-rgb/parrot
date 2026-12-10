import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
struct PhoneRouteTests {
    private static func point(_ n: Int) -> Coordinate {
        Coordinate(latitude: 40 + Double(n) * 0.001, longitude: -70)
    }

    private final class Calls {
        var plans: [[Coordinate]] = []
    }

    private func draft(editable: @escaping @MainActor () -> Bool = { true },
                       calls: Calls = Calls()) -> PhoneRouteDraft {
        PhoneRouteDraft(debounce: .milliseconds(20), canEdit: editable) { mode, points throws(ParrotError) in
            calls.plans.append(points)
            return PlannedRoute(mode: mode, waypoints: points, path: points,
                                segments: [RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: nil)],
                                distanceMeters: 100, expectedDuration: 60, source: .straightLine)
        }
    }

    @Test func addingPinsAppendsAndPlansOnceTwoExist() async {
        let draft = draft()
        draft.add(Self.point(0))
        await draft.waitForPlanning()
        #expect(draft.plannedRoute == nil)
        draft.add(Self.point(1))
        #expect(draft.isPlanning)
        await draft.waitForPlanning()
        #expect(draft.waypoints.count == 2)
        #expect(draft.plannedRoute?.waypoints == [Self.point(0), Self.point(1)])
        #expect(!draft.isPlanning)
    }

    @Test func draftWaitsForAnExplicitRoadsChoice() async {
        let planner = SlowPlanner()
        let (session, _, _) = makeSession(planner: planner)
        let draft = RouteTab.makeDraft(for: session)
        draft.add(Self.point(0))
        draft.add(Self.point(1))
        await draft.waitForPlanning()
        #expect(draft.plannedRoute == nil && !draft.isPlanning)
        #expect(planner.planCalls == 0)

        session.settings.followRealRoads = false
        draft.replan()
        await draft.waitForPlanning()
        #expect(draft.plannedRoute?.source == .straightLine)
        #expect(planner.planCalls == 0)
    }

    @Test func startRefreshesTheCurrentLocationWaypointAfterPreview() async throws {
        let planner = FakePlanner()
        let (session, locator, _) = makeSession(planner: planner)
        session.settings.followRealRoads = true
        let previewOrigin = Self.point(0)
        let liveOrigin = Self.point(1)
        let destination = Self.point(2)
        session.lastRealFix = .init(coordinate: previewOrigin, timestamp: .now, restoredAt: nil)
        locator.result = liveOrigin
        let draft = draft()
        draft.load(mode: .drive, waypoints: [
            .init(coordinate: previewOrigin, name: "Current location", isCurrentLocation: true),
            .init(coordinate: destination, name: "Destination")
        ])
        await draft.waitForPlanning()
        let preview = try #require(draft.plannedRoute)
        #expect(preview.waypoints == [previewOrigin, destination])

        let liveOriginIndex = draft.waypoints.firstIndex(where: \.isCurrentLocation)
        await session.start(route: preview, settings: draft.movement, liveOriginIndex: liveOriginIndex)
        #expect(session.playingRoute?.waypoints == [liveOrigin, destination])
        #expect(await planner.calls == 1)
        await session.stop()
    }

    @Test func capsAtTwentyFivePoints() {
        let draft = draft()
        for n in 0..<30 { draft.add(Self.point(n)) }
        #expect(draft.waypoints.count == 25)
        #expect(draft.notice == PhoneRouteDraft.limitMessage)
    }

    @Test func invalidCoordinateIsIgnored() {
        let draft = draft()
        #expect(!draft.add(Coordinate(latitude: 200, longitude: 0)))
        #expect(draft.waypoints.isEmpty)
    }

    @Test func reorderAndDelete() {
        let draft = draft()
        for n in 0..<3 { draft.add(Self.point(n)) }
        draft.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(draft.points == [Self.point(1), Self.point(2), Self.point(0)])
        draft.move(draft.waypoints[2].id, by: -2)
        #expect(draft.points == [Self.point(0), Self.point(1), Self.point(2)])
        draft.remove(atOffsets: IndexSet(integer: 1))
        #expect(draft.points == [Self.point(0), Self.point(2)])
        draft.clear()
        #expect(draft.waypoints.isEmpty)
        #expect(draft.plannedRoute == nil)
    }

    @Test func rapidEditsPlanOnlyTheLatest() async {
        let calls = Calls()
        let draft = draft(calls: calls)
        for n in 0..<4 { draft.add(Self.point(n)) }
        await draft.waitForPlanning()
        #expect(calls.plans.count == 1)
        #expect(calls.plans.first?.count == 4)
    }

    @Test func clearingCancelsPendingPlan() async {
        let calls = Calls()
        let draft = draft(calls: calls)
        draft.add(Self.point(0))
        draft.add(Self.point(1))
        draft.clear()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(calls.plans.isEmpty)
        #expect(draft.plannedRoute == nil)
        #expect(!draft.isPlanning)
    }

    @Test func editingAndLoadingBlockedWhileActive() {
        var active = false
        let draft = draft(editable: { !active })
        draft.add(Self.point(0))
        active = true
        #expect(!draft.add(Self.point(1)))
        draft.clear()
        #expect(draft.waypoints.count == 1)
        #expect(!draft.load(mode: .drive, points: [Self.point(2), Self.point(3)]))
        #expect(draft.notice == SavedLoad.blockedMessage)
        #expect(draft.mode == .walk)
        active = false
        #expect(draft.load(mode: .drive, points: [Self.point(2), Self.point(3)]))
        #expect(draft.mode == .drive)
        #expect(draft.waypoints.count == 2)
    }

    @Test func loadCaps() async {
        let draft = draft()
        draft.load(mode: .bike, points: (0..<40).map(Self.point))
        #expect(draft.waypoints.count == 25)
    }
}
