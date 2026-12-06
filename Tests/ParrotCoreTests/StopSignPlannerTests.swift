import Foundation
import Testing
@testable import ParrotCore

struct StopSignPlannerTests {
    private let start = Coordinate(latitude: 40, longitude: -75)
    private let end = Coordinate(latitude: 40, longitude: -74.997)
    private var waypoints: [Coordinate] { [start, end] }

    @Test func overpassPostsOnePaddedNodeQueryWithoutRouteDetails() async throws {
        let stub = PlannerStub(trip(waypoints))
        let route = try await stub.planner.plan(mode: .bike, waypoints: waypoints)
        #expect(route.source == .roads)
        #expect(stub.allRequests.first?.url?.path == "/route")
        #expect(stub.overpassRequests.count == 1)
        let request = try #require(stub.overpassRequests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 15)
        #expect(request.url?.query == nil)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Parrot/0.3 (open-source location simulator)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let body = String(decoding: try recordedRequestBody(request), as: UTF8.self)
        #expect(body.hasPrefix("data="))
        let query = try #require(body.dropFirst(5).removingPercentEncoding)
        let lines = query.split(separator: "\n")
        try #require(lines.count == 3)
        #expect(lines.first == "[out:json][timeout:15];")
        #expect(lines.last == "out body;")
        let prefix = #"node["highway"="stop"]("#
        try #require(lines[1].hasPrefix(prefix) && lines[1].hasSuffix(");"))
        let box = lines[1].dropFirst(prefix.count).dropLast(2).split(separator: ",").compactMap { Double($0) }
        try #require(box.count == 4)
        #expect(box[0] < start.latitude && box[1] < start.longitude)
        #expect(box[2] > end.latitude && box[3] > end.longitude)
        let paddedEdges = [
            Coordinate(latitude: box[0], longitude: start.longitude),
            Coordinate(latitude: start.latitude, longitude: box[1]),
            Coordinate(latitude: box[2], longitude: end.longitude),
            Coordinate(latitude: end.latitude, longitude: box[3]),
        ]
        for (edge, point) in zip(paddedEdges, [start, start, end, end]) {
            #expect((49.9...50.1).contains(MovementGeodesy.distance(from: edge, to: point)))
        }
    }

    @Test func longRouteSkipsOverpass() async throws {
        let points = [start, Coordinate(latitude: 40.4, longitude: -74.6)]
        let stub = PlannerStub(trip(points))
        let route = try await stub.planner.plan(mode: .drive, waypoints: points)
        #expect(route.source == .roads)
        #expect(stub.overpassRequests.isEmpty)
    }

    @Test func straightLineFallbackSkipsOverpass() async throws {
        let stub = PlannerStub(.http(503, ""))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        #expect(route.source == .straightLine)
        #expect(stub.allRequests.map { $0.url?.path } == ["/route"])
    }

    @Test(arguments: [PlannerStub.Response.http(429, ""), .timeout, .networkError, .http(200, "{}"),
                      .http(200, #"{"remark":"runtime error","elements":[]}"#)])
    func overpassFailureKeepsRoadRouteWithoutRetry(response: PlannerStub.Response) async throws {
        let stub = PlannerStub(trip(waypoints), overpass: response)
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        #expect(route.source == .roads)
        #expect(route.trafficControls.isEmpty)
        #expect(stub.overpassRequests.count == 1)
    }

    @Test func matchesRoadNodesAndExcludesSideStreetAndSnappingConnector() async throws {
        let snappedFrom = Coordinate(latitude: 39.999, longitude: start.longitude)
        let along = Coordinate(latitude: 40.000018, longitude: -74.9994)
        let sideStreet = Coordinate(latitude: 40.000026, longitude: -74.9986)
        let connector = Coordinate(latitude: 39.9995, longitude: start.longitude)
        let stub = PlannerStub(trip(waypoints), overpass: stops([
            node(1, along), node(2, sideStreet), node(3, connector), node(1, along),
        ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: [snappedFrom, end])
        #expect(route.trafficControls.map(\.kind) == [.stopSign])
        let control = try #require(route.trafficControls.first)
        let line = route.path[control.pathIndex]
        let projected = Coordinate(latitude: 40, longitude: along.longitude)
        #expect(line.longitude < projected.longitude)
        #expect(abs(MovementGeodesy.distance(from: line, to: projected) - 4) < 0.01)
        #expect(route.path.first == snappedFrom)
        #expect(route.segments.last?.endIndex == route.path.count - 1)
    }

    @Test func honorsWayDirectionAndKeepsTheRuleAfterSaving() async throws {
        let outbound = Coordinate(latitude: 40, longitude: -74.9994)
        let returning = Coordinate(latitude: 40, longitude: -74.9983)
        let stub = PlannerStub(trip(waypoints), trace: trace(waypoints, edges: """
            {"begin_shape_index":0,"end_shape_index":1,"forward":false}
            """), overpass: stops([
                node(1, outbound, #", "direction":"backward""#),
                node(2, returning, #", "direction":"forward","stop":"all""#),
            ]))
        let planned = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        let route = try JSONDecoder().decode(PlannedRoute.self, from: JSONEncoder().encode(planned))
        try #require(route.trafficControls.count == 2)
        let rules = StopSignRule.rules(in: route)
        #expect(rules[route.trafficControls[0].pathIndex] == .outbound)
        #expect(rules[route.trafficControls[1].pathIndex] == .allWayReturnOnly)
        let first = route.path[route.trafficControls[0].pathIndex]
        let second = route.path[route.trafficControls[1].pathIndex]
        #expect(first.longitude < outbound.longitude)
        #expect(second.longitude > returning.longitude)
        #expect(abs(MovementGeodesy.distance(from: first, to: outbound) - 4) < 0.01)
        #expect(abs(MovementGeodesy.distance(from: second, to: returning) - 4) < 0.01)
        #expect(route == planned)
    }

    @Test func infersTheApproachingDirectionFromTheNearestTraceNode() async throws {
        let intersection = Coordinate(latitude: 40, longitude: -74.9985)
        let points = [start, intersection, end]
        let before = Coordinate(latitude: 40, longitude: -74.9986)
        let after = Coordinate(latitude: 40, longitude: -74.9984)
        let stub = PlannerStub(trip(points), trace: trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1},
            {"begin_shape_index":1,"end_shape_index":2}
            """), overpass: stops([
                node(1, before, #", "direction":"backward""#),
                node(2, after, #", "direction":"backward""#),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        let rules = StopSignRule.rules(in: route)
        #expect(route.trafficControls.compactMap { rules[$0.pathIndex] } == [.outbound, .returnOnly])
    }

    @Test func trafficSignalTakesPrecedenceAndAnExistingStopGainsTheAllWayRule() async throws {
        let signal = Coordinate(latitude: 40, longitude: -74.9994)
        let stop = Coordinate(latitude: 40, longitude: -74.998)
        let points = [start, signal, stop, end]
        let nearSignal = Coordinate(latitude: 40, longitude: -74.9993)
        let stub = PlannerStub(trip(points), trace: trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1,"traffic_signal":true},
            {"begin_shape_index":1,"end_shape_index":2,"stop_sign":true},
            {"begin_shape_index":2,"end_shape_index":3}
            """), overpass: stops([node(1, nearSignal), node(2, stop, #", "stop":"all""#)]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        #expect(route.trafficControls.map(\.kind) == [.trafficSignal, .stopSign])
        let control = try #require(route.trafficControls.last)
        #expect(StopSignRule.rules(in: route)[control.pathIndex] == .allWay)
    }

    private func trip(_ points: [Coordinate]) -> PlannerStub.Response {
        .http(200, #"{"trip":{"legs":[{"shape":"\#(Polyline6.encode(points))"}]}}"#)
    }

    private func trace(_ points: [Coordinate], edges: String) -> PlannerStub.Response {
        .http(200, #"{"shape":"\#(Polyline6.encode(points))","edges":[\#(edges)]}"#)
    }

    private func node(_ id: Int, _ coordinate: Coordinate, _ extraTags: String = "") -> String {
        #"{"type":"node","id":\#(id),"lat":\#(coordinate.latitude),"lon":\#(coordinate.longitude),"tags":{"highway":"stop"\#(extraTags)}}"#
    }

    private func stops(_ nodes: [String]) -> PlannerStub.Response {
        .http(200, #"{"elements":[\#(nodes.joined(separator: ","))]}"#)
    }
}
