import Foundation
import Observation
import ParrotCore
import Testing
@testable import ParrotPhone

struct CurrentLocationChoiceTests {
    private let simulated = Coordinate(latitude: 1, longitude: 2)
    private let real = Coordinate(latitude: 3, longitude: 4)

    @Test func fakingUsesSimulated() {
        #expect(CurrentLocationChoice.resolve(isFaking: true, simulated: simulated, real: real) == simulated)
    }

    @Test func fakingWithoutSimulatedIsUnavailable() {
        #expect(CurrentLocationChoice.resolve(isFaking: true, simulated: nil, real: real) == nil)
    }

    @Test func notFakingUsesReal() {
        #expect(CurrentLocationChoice.resolve(isFaking: false, simulated: simulated, real: real) == real)
    }

    @Test func noFixIsUnavailable() {
        #expect(CurrentLocationChoice.resolve(isFaking: false, simulated: simulated, real: nil) == nil)
    }

    @Test(arguments: [false, true]) func unstableLocationIsUnavailable(isFaking: Bool) {
        #expect(CurrentLocationChoice.resolve(isFaking: isFaking, simulated: simulated, real: real,
                                              isUpdating: true) == nil)
        #expect(CurrentLocationChoice.resolve(isFaking: isFaking, simulated: simulated, real: real,
                                              isUncertain: true) == nil)
    }
}

@MainActor
struct CurrentLocationReadTests {
    @Test(arguments: [true, false]) func publishesFixOutcomeWithoutQueryChanges(succeeds: Bool) async {
        let model = CurrentLocationRead()
        let locator = FakeLocator()
        let read = Suspension()
        locator.reading = read
        if !succeeds { locator.result = nil }
        let store = StartSpotStore(locator: locator, defaults: makeDefaults())

        let refresh = Task { await model.refresh { await store.freshLocation() } }
        await read.waitForEntry()

        await confirmation("The location state invalidates its observer") { changed in
            withObservationTracking {
                #expect(model.state == .locating)
            } onChange: {
                changed()
            }

            read.resume()
            await refresh.value
            #expect(model.state == (locator.result.map(CurrentLocationRead.State.ready) ?? .unavailable))
        }
        #expect(locator.reads == 1)
    }
}

@MainActor
struct SharedLocationReadTests {
    @Test(arguments: [false, true]) func searchAndStartSpotShareTheFix(cancelSearch: Bool) async {
        let locator = FakeLocator()
        let read = Suspension()
        locator.reading = read
        let store = StartSpotStore(locator: locator, defaults: makeDefaults())
        let search = Task { await store.freshLocation() }
        await read.waitForEntry()
        let finishRead = Task { @MainActor in
            if cancelSearch {
                search.cancel()
                #expect(await search.value == nil)
            }
            read.resume()
        }
        let startFix = await store.readForFake()
        await finishRead.value
        let searchFix = await search.value
        #expect(searchFix == (cancelSearch ? nil : locator.result))
        #expect(startFix == locator.result)
        #expect(locator.reads == 1)
    }
}

struct RealLocationFixPolicyTests {
    @Test func filtersCachedAndSoftwareSimulatedFixesAfterRestore() {
        let restoredAt = Date(timeIntervalSince1970: 100)
        let old = restoredAt.addingTimeInterval(-1)
        let lastSimulated = Coordinate(latitude: 10, longitude: 20)
        let nearby = Coordinate(latitude: 10.0001, longitude: 20)
        let distant = Coordinate(latitude: 10.001, longitude: 20)

        func accepts(_ coordinate: Coordinate, timestamp: Date, elapsed: TimeInterval = 3,
                     simulated: Bool? = nil, demo: Bool = false) -> Bool {
            RealLocationFixPolicy.accepts(timestamp: timestamp, isSimulated: simulated, coordinate: coordinate,
                                          restoredAt: restoredAt, receivedAt: restoredAt.addingTimeInterval(elapsed),
                                          lastSimulated: lastSimulated, allowsDemoLocation: demo)
        }

        #expect(!accepts(nearby, timestamp: old))
        #expect(!accepts(distant, timestamp: old, elapsed: 1))
        #expect(accepts(distant, timestamp: old))
        #expect(accepts(nearby, timestamp: old, elapsed: 0, simulated: false))
        #expect(!accepts(nearby, timestamp: restoredAt))
        #expect(accepts(distant, timestamp: restoredAt))
        #expect(accepts(nearby, timestamp: restoredAt, simulated: false))
        #expect(!accepts(lastSimulated, timestamp: restoredAt, simulated: false))
        #expect(!accepts(distant, timestamp: restoredAt, simulated: true))
        #expect(accepts(nearby, timestamp: old, simulated: true, demo: true))
    }
}
