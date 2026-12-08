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

    @Test func hidesMarkerUntilRestoreAcceptsALocation() {
        #expect(!RestoreMapCenter.showsMarker(trackingAllowed: true, awaitingRestore: true,
                                              locationRestoredAt: restoredAt, restoredAt: restoredAt))
        #expect(!RestoreMapCenter.showsMarker(trackingAllowed: true, awaitingRestore: false,
                                              locationRestoredAt: nil, restoredAt: restoredAt))
        #expect(!RestoreMapCenter.showsMarker(trackingAllowed: false, awaitingRestore: false,
                                              locationRestoredAt: restoredAt, restoredAt: restoredAt))
        #expect(RestoreMapCenter.showsMarker(trackingAllowed: true, awaitingRestore: false,
                                             locationRestoredAt: restoredAt, restoredAt: restoredAt))
    }

    @Test func skipsSimulatedCoordinateForFreshFixAndFallback() {
        let request = RestoreMapCenter(restoredAt: restoredAt, startSpot: startSpot, simulated: real)
        let fix = RestoreMapCenter.Fix(coordinate: real, timestamp: restoredAt, restoredAt: restoredAt)
        #expect(request.target(fix: fix, timedOut: false) == nil)
        #expect(request.target(fix: fix, timedOut: true) == startSpot)

        let unsafeStartSpot = RestoreMapCenter(restoredAt: restoredAt, startSpot: real, simulated: real)
        #expect(unsafeStartSpot.target(fix: fix, timedOut: true) == nil)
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

struct LaunchMapCenterTests {
    private let simulated = Coordinate(latitude: 1, longitude: 2)
    private let real = Coordinate(latitude: 3, longitude: 4)

    @Test func usesTheActiveFakeBeforeConsideringRealLocation() {
        #expect(LaunchMapCenter.target(isFaking: true, simulated: simulated, realFix: real,
                                      authorized: false, tutorialPending: true, userMoved: false) == simulated)
        #expect(LaunchMapCenter.target(isFaking: true, simulated: nil, realFix: real,
                                      authorized: true, tutorialPending: false, userMoved: false) == nil)
    }

    @Test func usesCachedRealFixWhenAuthorized() {
        #expect(LaunchMapCenter.target(isFaking: false, simulated: nil, realFix: real,
                                      authorized: true, tutorialPending: false, userMoved: false) == real)
    }

    @Test func keepsDefaultWithoutAFixOrPermission() {
        #expect(LaunchMapCenter.target(isFaking: false, simulated: nil, realFix: nil,
                                      authorized: true, tutorialPending: false, userMoved: false) == nil)
        #expect(LaunchMapCenter.target(isFaking: false, simulated: nil, realFix: real,
                                      authorized: false, tutorialPending: false, userMoved: false) == nil)
    }

    @Test func keepsUserCameraEvenWhenALocationArrives() {
        #expect(LaunchMapCenter.target(isFaking: false, simulated: nil, realFix: real,
                                      authorized: true, tutorialPending: false, userMoved: true) == nil)
        #expect(LaunchMapCenter.target(isFaking: true, simulated: simulated, realFix: real,
                                      authorized: true, tutorialPending: false, userMoved: true) == nil)
    }

    @Test func defersRealLocationUntilTheTutorialFinishes() {
        #expect(LaunchMapCenter.target(isFaking: false, simulated: nil, realFix: real,
                                      authorized: true, tutorialPending: true, userMoved: false) == nil)
    }
}

struct CurrentSpotMapCenterTests {
    private let simulated = Coordinate(latitude: 1, longitude: 2)
    private let pin = Coordinate(latitude: 3, longitude: 4)
    private let real = Coordinate(latitude: 5, longitude: 6)

    @Test func prefersTheSimulatedLocationOverThePinAndRealFix() {
        #expect(CurrentSpotMapCenter.target(simulated: simulated, pin: pin, realFix: real) == simulated)
    }

    @Test func prefersThePinOverTheRealFix() {
        #expect(CurrentSpotMapCenter.target(simulated: nil, pin: pin, realFix: real) == pin)
    }

    @Test func usesTheRealFixWithoutASimulationOrPin() {
        #expect(CurrentSpotMapCenter.target(simulated: nil, pin: nil, realFix: real) == real)
    }

    @Test func leavesTheCameraAloneWithoutAnyLocation() {
        #expect(CurrentSpotMapCenter.target(simulated: nil, pin: nil, realFix: nil) == nil)
    }
}
