import Foundation
import ParrotCore

enum ServiceFactory {
    /// Demo mode runs the whole app without an iPhone, using simulated services.
    /// Turn it on with the `--demo` launch argument or `PARROT_DEMO=1`.
    static var isDemoMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--demo")
            || ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1"
    }

    static func make() -> (LocationService, TunnelProvider) {
        if isDemoMode {
            let tunnel = MockTunnelProvider()
            return (MockLocationService(tunnel: tunnel), tunnel)
        }
        return (EngineLocationService(), TunnelManager())
    }
}
