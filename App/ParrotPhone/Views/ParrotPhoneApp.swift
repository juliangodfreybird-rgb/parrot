import ParrotCore
import SwiftUI
import UIKit

@main
struct ParrotPhoneApp: App {
    @State private var session: PhoneSession

    init() {
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        let demo = environment["PARROT_DEMO"] == "1"
        let locator: any OneShotLocator = demo ? DemoLocator() : CoreLocationOneShot()
        #else
        let demo = false
        let locator = CoreLocationOneShot()
        #endif
        let settings = AppSettings(defaults: Self.settingsDefaults(demo: demo))
        ParrotLog.configure(fileURL: URL.applicationSupportDirectory.appending(path: "Diagnostics/parrot.log"),
                            fileLoggingEnabled: settings.activityLog)
        ParrotLog.write(.lifecycle, "Launch: \(DiagnosticsExport.deviceHeader)")
        settings.migrateHomeAddressIfNeeded()
        _session = State(initialValue: PhoneSession(
            control: Self.makeControl(environment: environment, demo: demo),
            startSpots: StartSpotStore(locator: locator),
            settings: settings,
            // The demo uses the real planner too (still gated by "Use real roads"), so it shows real routes.
            keepAlive: demo ? nil : KeepAlive()
        ))
    }

    static func settingsDefaults(demo: Bool) -> UserDefaults {
        #if DEBUG
        if demo, let defaults = UserDefaults(suiteName: "app.parrot.demo.\(UUID().uuidString)") {
            if ProcessInfo.processInfo.environment["PARROT_DEMO_ADVANCED"] == "1" {
                defaults.set(true, forKey: "advanced")
                // Screenshots only: shows the Ask Gemini bar without a saved key.
                if ProcessInfo.processInfo.environment["PARROT_DEMO_ASSISTANT"] == "1" {
                    defaults.set(true, forKey: "assistantEnabled")
                }
            }
            // "lat,lon,name" seeds a saved Home for screenshots.
            if let raw = ProcessInfo.processInfo.environment["PARROT_DEMO_HOME"] {
                let parts = raw.split(separator: ",", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count >= 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) {
                    defaults.set(latitude, forKey: "homeLatitude")
                    defaults.set(longitude, forKey: "homeLongitude")
                    defaults.set(parts.count == 3 && !parts[2].isEmpty ? parts[2] : "Home", forKey: "homeName")
                }
            }
            return defaults
        }
        #endif
        return .standard
    }

    @MainActor private static func makeControl(environment: [String: String], demo: Bool) -> any PhoneLocationControl {
        #if DEBUG
        if environment["PARROT_DEMO_DISCONNECTED"] != nil {
            return MockPhoneLocationControl(status: .notConnected)
        }
        #endif
        #if !targetEnvironment(simulator)
        if !demo && environment["XCTestConfigurationFilePath"] == nil {
            return IDevicePhoneLocationControl(link: DeviceLink(ffi: IDeviceFFI()), loadPairing: {
                try PairingStore.shared.load()
            }, automaticallyResends: false)
        }
        #endif
        return MockPhoneLocationControl()
    }

    var body: some Scene {
        WindowGroup {
            PhoneRootView(session: session, search: MapKitPlaceSearch())
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    ParrotLog.write(.lifecycle, "iOS app terminating")
                }
                .task(id: PairingStore.shared.revision) {
                    if let control = session.control as? IDevicePhoneLocationControl {
                        await session.reloadPairing(using: control)
                    }
                }
        }
    }
}

#if DEBUG
@MainActor private final class DemoLocator: OneShotLocator {
    func currentLocation() async -> Coordinate? { Coordinate(latitude: 37.8005, longitude: -122.4587) }
}
#endif
