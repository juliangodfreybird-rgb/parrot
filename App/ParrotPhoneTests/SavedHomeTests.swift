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
}
