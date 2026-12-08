import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

struct RestoreMapCenterTests {
    private let restoredAt = Date(timeIntervalSince1970: 100)
    private let startSpot = Coordinate(latitude: 1, longitude: 2)
    private let real = Coordinate(latitude: 3, longitude: 4)

    @Test func usesFreshFixFromCurrentRestoreImmediately() {
        let request = RestoreMapCenter(restoredAt: restoredAt, startSpot: startSpot)
        let fix = RestoreMapCenter.Fix(coordinate: real, timestamp: restoredAt, restoredAt: restoredAt)
        #expect(request.target(fix: fix, timedOut: false) == real)
    }

    @Test func waitsBeforeUsingCachedFixFromCurrentRestore() {
        let request = RestoreMapCenter(restoredAt: restoredAt, startSpot: startSpot)
        let fix = RestoreMapCenter.Fix(coordinate: real, timestamp: restoredAt.addingTimeInterval(-1),
                                       restoredAt: restoredAt)
        #expect(request.target(fix: fix, timedOut: false) == nil)
        #expect(request.target(fix: fix, timedOut: true) == real)
    }

    @Test func fallsBackToStartSpotOrPriorRealFix() {
        let fix = RestoreMapCenter.Fix(coordinate: real, timestamp: restoredAt, restoredAt: nil)
        let withStartSpot = RestoreMapCenter(restoredAt: restoredAt, startSpot: startSpot)
        let withoutStartSpot = RestoreMapCenter(restoredAt: restoredAt, startSpot: nil)
        #expect(withStartSpot.target(fix: fix, timedOut: false) == nil)
        #expect(withStartSpot.target(fix: fix, timedOut: true) == startSpot)
        #expect(withoutStartSpot.target(fix: fix, timedOut: true) == real)
        #expect(withoutStartSpot.target(fix: nil, timedOut: true) == nil)
    }

    @Test func zoomsToOneKilometerOfMapWidth() {
        #expect(RestoreMapCenter.cameraDistance(current: 8_000, metersPerCameraMeter: 0.5) == 2_000)
    }

    @Test func preservesCloserZoom() {
        #expect(RestoreMapCenter.cameraDistance(current: 600, metersPerCameraMeter: 0.5) == 600)
    }

    @Test func estimatesZoomBeforeCameraGeometryIsAvailable() {
        #expect(RestoreMapCenter.cameraDistance(current: nil, metersPerCameraMeter: nil) == 1_000)
    }
}
