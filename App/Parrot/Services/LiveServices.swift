import Foundation
import ParrotCore

enum ServiceFactory {
    struct Services {
        let location: any LocationService
        let tunnel: any TunnelProvider
        let routePlanner: any RoutePlanner
        let routePlayer: any RoutePlaying
    }

    /// Demo mode runs the whole app without an iPhone, using simulated services.
    /// Turn it on with the `--demo` launch argument or `PARROT_DEMO=1`.
    static var isDemoMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--demo")
            || ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1"
    }

    static func make() -> Services {
        // Routes and movement are real in both modes: demo mode only fakes the
        // phone and the tunnel, so Preview shows the genuine movement engine.
        if isDemoMode {
            let tunnel = MockTunnelProvider()
            let location = MockLocationService(tunnel: tunnel)
            return Services(location: location, tunnel: tunnel, routePlanner: ValhallaRoutePlanner(),
                            routePlayer: RoutePlayer(locationService: location))
        }
        let location = EngineLocationService()
        return Services(location: location, tunnel: TunnelManager(),
                        routePlanner: ValhallaRoutePlanner(),
                        routePlayer: RoutePlayer(locationService: location))
    }
}
