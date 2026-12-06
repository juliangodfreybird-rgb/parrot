import ParrotCore
import SwiftUI

@main
struct ParrotPhoneApp: App {
    @State private var model: PhoneModel
    init() {
        let settings = AppSettings()
        let environment = ProcessInfo.processInfo.environment
        let control = Self.makeControl(environment: environment)
        _model = State(initialValue: PhoneModel(control: control,
                                                startSpots: StartSpotStore(locator: Self.makeLocator()),
                                                driver: RoadDriveSimulator(online: ValhallaRoutePlanner(consent: settings.consent)),
                                                settings: settings,
                                                keepAlive: environment["PARROT_DEMO"] == nil ? KeepAlive() : nil))
    }
    @MainActor private static func makeControl(environment: [String: String]) -> any PhoneLocationControl {
        if environment["PARROT_DEMO_DISCONNECTED"] != nil {
            return MockPhoneLocationControl(status: .notConnected)
        }
        #if !targetEnvironment(simulator)
        if environment["PARROT_DEMO"] == nil && environment["XCTestConfigurationFilePath"] == nil {
            // KeepAlive drives resendTick while this app runs the engine.
            return IDevicePhoneLocationControl(link: DeviceLink(ffi: IDeviceFFI()), loadPairing: {
                try PairingStore.shared.load()
            }, automaticallyResends: false)
        }
        #endif
        return MockPhoneLocationControl()
    }

    @MainActor static func makeLocator() -> OneShotLocator {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] != nil { return DemoLocator() }
        #endif
        return CoreLocationOneShot()
    }
    var body: some Scene {
        WindowGroup {
            if let control = model.control as? IDevicePhoneLocationControl {
                MapScreen(model: model, search: MapKitPlaceSearch())
                    .task(id: PairingStore.shared.revision) { await model.reloadPairing(using: control) }
            } else {
                MapScreen(model: model, search: MapKitPlaceSearch())
            }
        }
    }
}

#if DEBUG
@MainActor final class DemoLocator: OneShotLocator {
    func currentLocation() async -> Coordinate? { Coordinate(latitude: 37.7749, longitude: -122.4194) }
}
#endif
