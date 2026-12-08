import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
struct SavedHomeTests {
    private let home = SavedHome(coordinate: Coordinate(latitude: 1, longitude: 2), name: "1 Main St")
    private let spot = Coordinate(latitude: 3, longitude: 4)

    @Test func savedHomeBeatsStartSpot() {
        #expect(GoHomeTarget.choose(savedHome: home, startSpot: spot) == .savedHome(home.coordinate))
    }

    @Test func startSpotWhenNoHome() {
        #expect(GoHomeTarget.choose(savedHome: nil, startSpot: spot) == .startSpot(spot))
    }

    @Test func noneWhenNeither() {
        #expect(GoHomeTarget.choose(savedHome: nil, startSpot: nil) == nil)
    }

    @Test func homeRoundTripsThroughDefaults() {
        let defaults = UserDefaults(suiteName: "test.home.\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        #expect(settings.home == nil)
        settings.home = home
        #expect(AppSettings(defaults: defaults).home == home)
        settings.home = nil
        #expect(AppSettings(defaults: defaults).home == nil)
    }

    @Test func formatsStreetAddressAndCoordinateFallback() {
        #expect(SavedHome.streetAddress(number: " 123 ", street: "Main St", town: "Town") == "123 Main St, Town")
        #expect(SavedHome.streetAddress(number: nil, street: "Main St", town: " ") == "Main St")
        #expect(SavedHome.streetAddress(number: nil, street: nil, town: "Town") == nil)
        #expect(SavedHome.coordinateFallback(spot) == SavedHome(coordinate: spot, name: "3.0000, 4.0000"))
    }

    @Test func onlyLegacySubtitleNeedsMigration() {
        #expect(SavedHome(coordinate: spot, name: "Current Location").needsAddressMigration)
        #expect(!home.needsAddressMigration)
        #expect(!SavedHome.coordinateFallback(spot).needsAddressMigration)
    }

    @Test func migrationPersistsFallbackBeforeLookupAndAttemptsOnlyOnce() async {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.home = SavedHome(coordinate: spot, name: "Current Location")
        let read = Suspension()
        settings.migrateHomeAddressIfNeeded { coordinate in
            #expect(coordinate == spot)
            await read.pause()
            return nil
        }
        await read.waitForEntry()
        let reopened = AppSettings(defaults: defaults)
        #expect(reopened.home == .coordinateFallback(spot))
        reopened.migrateHomeAddressIfNeeded { _ in
            Issue.record("The migrated coordinate should never be geocoded again")
            return nil
        }
        read.resume()
    }
}
