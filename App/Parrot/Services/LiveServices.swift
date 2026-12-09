import Foundation
import ParrotCore

enum ServiceFactory {
    struct Services {
        let location: any LocationService
        let tunnel: any TunnelProvider
        let routePlanner: any RoutePlanner
        let routeConsent: RoutePlanningConsent
        let routePlayer: any RoutePlaying
        let townCache: TownCache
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
            let engine = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/parrot_engine.py")
            location = EngineLocationService(packagedEngine: engine)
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
        let consent = RoutePlanningConsent()
        let planner = ValhallaRoutePlanner(consent: consent)
        let streets = OverpassStreets(consent: consent)
        let townCache = TownCache(source: streets)
        return Services(location: location, tunnel: tunnel, routePlanner: planner, routeConsent: consent,
                        routePlayer: RoutePlayer(locationService: location, signalEstimator: estimator,
                                                 streetSource: streets, townCache: townCache),
                        townCache: townCache,
                        signalEstimator: estimator, cellTowers: store, testTowerToken: testTowerToken)
    }
}
