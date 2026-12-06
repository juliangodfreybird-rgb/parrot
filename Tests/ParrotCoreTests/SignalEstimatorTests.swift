import Foundation
import Testing
@testable import ParrotCore

struct SignalEstimatorTests {
    @Test func usesRoadDefaultsAndFillsEverySegmentWithoutTowers() async {
        let start = Coordinate(latitude: 40, longitude: 120)
        let kinds: [RoadKind] = [.urbanStreet, .highway, .ruralRoad, .track, .footpath, .tunnel, .ferry, .unknown]
        let route = signalTestRoute(start: start, lengths: Array(repeating: 300, count: kinds.count), kinds: kinds)
        let annotated = await LocalSignalEstimator(towers: nil).annotate(route)
        #expect(annotated.segments.map(\.signalEstimate) == [.four, .three, .three, .two, .two, .one, .two, .three])
        #expect(annotated.path == route.path)
        #expect(annotated.waypoints == route.waypoints)
        #expect(annotated.distanceMeters == route.distanceMeters)
    }

    @Test func cancelledAnnotationReturnsTheOriginalRoute() async {
        let start = Coordinate(latitude: 0, longitude: 0)
        let route = signalTestRoute(start: start, lengths: [400, 25, 400], kinds: [.urbanStreet, .track, .urbanStreet])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await LocalSignalEstimator(towers: nil).annotate(route)
        }
        #expect(await task.value == route)
    }

    @Test func smoothsShortChangesAndPreservesConfirmedTunnels() async {
        let start = Coordinate(latitude: 0, longitude: 0)
        let route = signalTestRoute(start: start, lengths: [400, 25, 400, 60, 300, 20],
                                    kinds: [.urbanStreet, .track, .urbanStreet, .tunnel, .highway, .ferry])
        let annotated = await LocalSignalEstimator(towers: nil).annotate(route)
        #expect(annotated.segments.map(\.signalEstimate) == [.four, .four, .four, .one, .three, .three])
        #expect(annotated.segments.map(\.roadKind) == route.segments.map(\.roadKind))
    }
}

func signalTestRoute(start: Coordinate, lengths: [Double], kinds: [RoadKind]) -> PlannedRoute {
    var distance = 0.0
    var path = [start]
    for length in lengths {
        distance += length
        path.append(MovementGeodesy.offset(from: start, east: distance, north: 0))
    }
    let segments = kinds.enumerated().map { index, kind in
        RouteSegment(startIndex: index, endIndex: index + 1, typicalSpeedMps: 12, roadKind: kind)
    }
    return movementTestRoute(mode: .drive, path: path, segments: segments)
}
