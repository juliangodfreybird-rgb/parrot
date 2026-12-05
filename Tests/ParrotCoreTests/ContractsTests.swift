import Testing
@testable import ParrotCore

@Test func coordinateValidation() {
    #expect(Coordinate(latitude: 48.8584, longitude: 2.2945).isValid)
    #expect(!Coordinate(latitude: 91, longitude: 0).isValid)
    #expect(!Coordinate(latitude: 0, longitude: .nan).isValid)
}
