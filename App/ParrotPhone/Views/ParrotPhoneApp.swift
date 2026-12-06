import ParrotCore
import SwiftUI

@main
struct ParrotPhoneApp: App {
    @State private var model: PhoneModel
    init() {
        // Skip heavy setup when hosting unit tests.
        let settings = AppSettings()
        let mode = ProcessInfo.processInfo.environment["PARROT_DEMO_DISCONNECTED"] != nil
        let control = MockPhoneLocationControl(status: mode ? .notConnected : .ready)
        _model = State(initialValue: PhoneModel(control: control,
                                                startSpots: StartSpotStore(locator: Self.makeLocator()),
                                                driver: RoadDriveSimulator(online: ValhallaRoutePlanner(consent: settings.consent)),
                                                settings: settings))
    }
    @MainActor static func makeLocator() -> OneShotLocator {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] != nil { return DemoLocator() }
        #endif
        return CoreLocationOneShot()
    }
    var body: some Scene {
        WindowGroup { MapScreen(model: model, search: MapKitPlaceSearch()) }
    }
}

#if DEBUG
@MainActor final class DemoLocator: OneShotLocator {
    func currentLocation() async -> Coordinate? { Coordinate(latitude: 37.7749, longitude: -122.4194) }
}
#endif
