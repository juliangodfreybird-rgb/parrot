import ParrotCore
import Testing
@testable import ParrotPhone

struct CurrentLocationChoiceTests {
    private let simulated = Coordinate(latitude: 1, longitude: 2)
    private let real = Coordinate(latitude: 3, longitude: 4)

    @Test func fakingUsesSimulated() {
        #expect(CurrentLocationChoice.resolve(isSimulating: true, simulated: simulated, real: real) == simulated)
    }

    @Test func fakingWithoutSimulatedIsUnavailable() {
        #expect(CurrentLocationChoice.resolve(isSimulating: true, simulated: nil, real: real) == nil)
    }

    @Test func notFakingUsesReal() {
        #expect(CurrentLocationChoice.resolve(isSimulating: false, simulated: simulated, real: real) == real)
    }

    @Test func noFixIsUnavailable() {
        #expect(CurrentLocationChoice.resolve(isSimulating: false, simulated: simulated, real: nil) == nil)
    }
}
