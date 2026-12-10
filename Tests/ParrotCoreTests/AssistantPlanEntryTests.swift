import Foundation
import XCTest
@testable import ParrotCore

final class AssistantPlanEntryTests: XCTestCase {
    private let center = Coordinate(latitude: 37, longitude: -122)

    func testTownConnectsOnlyIfOutsideTheCircle() throws {
        let start = MovementGeodesy.destination(from: center, bearing: 90, distance: 10)
        let setup = AssistantSetup.wander(WanderArea(center: center, radiusMeters: 50))
        XCTAssertNil(try setup.ambientEntry(from: center))
        let outside = MovementGeodesy.destination(from: center, bearing: 0, distance: 60)
        XCTAssertEqual(try setup.ambientEntry(from: outside), center)

        let withStart = AssistantSetup.wander(WanderArea(center: center, radiusMeters: 50, startPoint: start))
        XCTAssertEqual(try withStart.ambientEntry(from: outside), start)
        XCTAssertEqual(try withStart.ambientEntry(from: center), start)
        XCTAssertNil(try withStart.ambientEntry(from: start))
    }

    func testParkConnectsToNearestDrawnPath() throws {
        let end = MovementGeodesy.destination(from: center, bearing: 90, distance: 40)
        let area = try XCTUnwrap(WanderArea(parkPaths: [[center, end]]))
        let setup = AssistantSetup.wander(area)
        XCTAssertNil(try setup.ambientEntry(from: end))
        let outside = MovementGeodesy.destination(from: end, bearing: 90, distance: 10)
        XCTAssertEqual(try setup.ambientEntry(from: outside), end)
    }

    func testHouseConnectsToInteriorAndKeepsConfirmedStartEvenAtNight() throws {
        let plane = AmbientPlane(origin: center)
        let outline = [SIMD2<Double>(0, 0), .init(12, 0), .init(12, 10), .init(0, 10)].map(plane.coordinate)
        let bedroom = plane.coordinate(.init(9, 8))
        let area = HouseArea(outline: outline, bedroom: bedroom)
        let setup = AssistantSetup.house(area)
        let outside = plane.coordinate(.init(-3, 5))
        let entry = try XCTUnwrap(setup.ambientEntry(from: outside))
        XCTAssertNil(try setup.ambientEntry(from: entry))
        let start = plane.coordinate(.init(1, 1))
        let source = try AmbientFactory.make(plan: .house(area), settings: .init(gpsWobble: false), seed: 0,
                                             start: Date(timeIntervalSince1970: 8 * 3600), startingAt: start)
        XCTAssertEqual(MovementGeodesy.distance(from: source.advance(by: 0).reported, to: start), 0, accuracy: 0.001)
    }
}
