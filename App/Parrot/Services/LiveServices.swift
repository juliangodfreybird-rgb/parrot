import Foundation
import ParrotCore

enum ServiceFactory {
    struct Services {
        let location: any LocationService
        let tunnel: any TunnelProvider
        let routePlanner: any RoutePlanner
        let routePlayer: any RoutePlaying
        let signalEstimator: any SignalEstimator
        let cellTowers: any CellTowerData
        let testTowerToken: (@Sendable (String) async throws(ParrotError) -> Void)?
    }

    /// Demo mode runs the whole app without an iPhone, using simulated services.
    /// Turn it on with the `--demo` launch argument or `PARROT_DEMO=1`.
    static var isDemoMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--demo")
            || ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1"
    }

    static func make() -> Services {
        let location: any LocationService
        let tunnel: any TunnelProvider
        if isDemoMode {
            let demoTunnel = MockTunnelProvider()
            tunnel = demoTunnel
            location = MockLocationService(tunnel: demoTunnel)
        } else {
            tunnel = TunnelManager()
            location = EngineLocationService()
        }

        // Demo mode keeps a fake tower store (no Keychain, no downloads); the
        // estimator is real in both modes so Preview shows genuine signal levels.
        let store: any CellTowerData
        let testTowerToken: (@Sendable (String) async throws(ParrotError) -> Void)?
        if isDemoMode {
            store = MockCellTowerData()
            testTowerToken = nil
        } else {
            let liveStore = OpenCellIDStore()
            store = liveStore
            testTowerToken = liveStore.testToken
        }
        let estimator = LocalSignalEstimator(towers: store)
        let planner = ValhallaRoutePlanner()
        return Services(location: location, tunnel: tunnel, routePlanner: planner,
                        routePlayer: RoutePlayer(locationService: location, planner: PrivacyGatedPlanner(roads: planner),
                                                 signalEstimator: estimator),
                        signalEstimator: estimator, cellTowers: store, testTowerToken: testTowerToken)
    }
}

/// Wander plans its own legs inside RoutePlayer, so it must honour the same
/// "Use real roads" privacy choice as the Route tab. Read at call time: until the
/// user has chosen "Use real roads", nothing is sent and legs are straight lines.
struct PrivacyGatedPlanner: RoutePlanner {
    let roads: any RoutePlanner

    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        let allowed = UserDefaults.standard.object(forKey: "followRealRoads") as? Bool == true
        let planner: any RoutePlanner = allowed ? roads : StraightLineRoutePlanner()
        return try await planner.plan(mode: mode, waypoints: waypoints)
    }
}
