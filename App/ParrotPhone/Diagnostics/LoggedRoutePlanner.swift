import ParrotCore

struct LoggedRoutePlanner: RoutePlanner {
    let base: any RoutePlanner

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        ParrotLog.write(.planner, "Plan requested: \(mode), \(waypoints.count) waypoints")
        do throws(ParrotError) {
            let route = try await base.plan(mode: mode, waypoints: waypoints)
            ParrotLog.write(.planner, "Plan completed: \(route.source.rawValue), \(route.path.count) points")
            return route
        } catch {
            ParrotLog.write(.planner, "Plan failed (\(error.code)): \(error.message)", level: .error)
            throw error
        }
    }
}
