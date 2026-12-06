import Foundation
import ParrotCore

/// Plans and plays the "go home" drive.
@MainActor
protocol DriveSimulator: AnyObject {
    /// Plans a drive, using online roads only when requested and falling back to a straight line.
    func plan(from: Coordinate, to: Coordinate, useRoads: Bool) async throws -> PlannedRoute
    /// Returns on arrival, or throws if stopped or a location write fails.
    func play(route: PlannedRoute, settings: MovementSettings, update: @MainActor (Coordinate) async throws -> Void) async throws
}

/// ParrotCore's online planner and movement simulator, played at roughly 1 Hz.
@MainActor
final class RoadDriveSimulator: DriveSimulator {
    private let online: any RoutePlanner
    private let straight = StraightLineRoutePlanner()
    private let tick: Double

    init(online: any RoutePlanner, tick: Double = 1) {
        self.online = online
        self.tick = tick
    }

    func plan(from: Coordinate, to: Coordinate, useRoads: Bool) async throws -> PlannedRoute {
        try Task.checkCancellation()
        let waypoints = [from, to]
        if useRoads, let route = try? await online.plan(mode: .drive, waypoints: waypoints) {
            try Task.checkCancellation()
            return route
        }
        try Task.checkCancellation()
        return try await straight.plan(mode: .drive, waypoints: waypoints)
    }

    func play(route: PlannedRoute, settings: MovementSettings, update: @MainActor (Coordinate) async throws -> Void) async throws {
        guard let end = route.path.last else {
            throw ParrotError(code: "invalid_route", message: "The drive needs a destination.")
        }
        var sim = MovementSimulator(route: route, settings: settings, seed: UInt64.random(in: .min ... .max))
        while true {
            if tick > 0 { try await Task.sleep(for: .seconds(tick)) }
            try Task.checkCancellation()
            let sample = sim.advance(by: 1)
            if sample.finished {
                try await update(end)
                try Task.checkCancellation()
                return
            }
            if !sample.lagging { try await update(sample.reported) }
        }
    }
}
