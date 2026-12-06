import Foundation
import ParrotCore

/// Plans and plays the "go home" drive.
@MainActor
protocol DriveSimulator: AnyObject {
    /// Plans a DRIVE route. Uses online roads only when `useRoads` is true; never throws (falls back to a straight line).
    func plan(from: Coordinate, to: Coordinate, useRoads: Bool) async -> PlannedRoute
    /// Plays the route in real time, reporting each position. Returns on arrival; throws CancellationError if stopped.
    func play(route: PlannedRoute, settings: MovementSettings, update: @MainActor (Coordinate) async -> Void) async throws
}

/// Real driver: ParrotCore's online planner + MovementSimulator (limits, lights, lag, wobble) at ~1 Hz.
@MainActor
final class RoadDriveSimulator: DriveSimulator {
    private let online: any RoutePlanner
    private let straight: any RoutePlanner = StraightLineRoutePlanner()
    private let tick: Double

    init(online: any RoutePlanner, tick: Double = 1) { self.online = online; self.tick = tick }

    func plan(from: Coordinate, to: Coordinate, useRoads: Bool) async -> PlannedRoute {
        if useRoads, let r = try? await online.plan(mode: .drive, waypoints: [from, to]) { return r }
        if let r = try? await straight.plan(mode: .drive, waypoints: [from, to]) { return r }
        let d = from.distance(to: to)
        return PlannedRoute(mode: .drive, waypoints: [from, to], path: [from, to],
                            segments: [RouteSegment(startIndex: 0, endIndex: 1, typicalSpeedMps: nil)],
                            distanceMeters: d, expectedDuration: d / 13, source: .straightLine)
    }

    func play(route: PlannedRoute, settings: MovementSettings, update: @MainActor (Coordinate) async -> Void) async throws {
        var sim = MovementSimulator(route: route, settings: settings, seed: UInt64.random(in: .min ... .max))
        while true {
            if tick > 0 { try await Task.sleep(for: .seconds(tick)) }
            try Task.checkCancellation()
            let s = sim.advance(by: 1)
            if !s.lagging { await update(s.reported) }
            if s.finished { if let end = route.path.last { await update(end) }; return }
        }
    }
}
