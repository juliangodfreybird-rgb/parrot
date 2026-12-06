import Foundation
import Testing
@testable import ParrotCore

struct StopSignPlannerTests {
    private let start = Coordinate(latitude: 40, longitude: -75)
    private let end = Coordinate(latitude: 40, longitude: -74.997)
    private var waypoints: [Coordinate] { [start, end] }

    @Test func overpassPostsOnePaddedQueryForStopsAndParentWays() async throws {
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
        try #require(lines.count == 5)
        #expect(lines.first == "[out:json][timeout:15];")
        #expect(lines.last == "out body;")
        let prefix = #"node["highway"="stop"]("#
        let suffix = ")->.stops;"
        try #require(lines[1].hasPrefix(prefix) && lines[1].hasSuffix(suffix))
        #expect(lines[2] == #"way(bn.stops)["highway"]->.roads;"#)
        #expect(lines[3] == "(.stops;.roads;node(w.roads););")
        let box = lines[1].dropFirst(prefix.count).dropLast(suffix.count).split(separator: ",").compactMap { Double($0) }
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

    @Test(arguments: [TravelMode.walk, .bike, .drive])
    func queriesOverpassOnlyForBikeAndDrive(mode: TravelMode) async throws {
        let stub = PlannerStub(trip(waypoints))
        let route = try await stub.planner.plan(mode: mode, waypoints: waypoints)
        #expect(route.source == .roads)
        #expect(stub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
        #expect(stub.overpassRequests.count == (mode == .walk ? 0 : 1))
    }

    @Test func oversizedBoundingBoxSkipsOverpass() async throws {
        let far = MovementGeodesy.destination(from: start, bearing: 0, distance: 49_950)
        let points = [start, far]
        let stub = PlannerStub(trip(points))
        let route = try await stub.planner.plan(mode: .drive, waypoints: points)
        #expect(route.source == .roads)
        #expect(route.distanceMeters < 50_000)
        #expect(stub.overpassRequests.isEmpty)
    }

    @Test func longRouteInSmallBoundingBoxSkipsOverpass() async throws {
        let turn = Coordinate(latitude: 40, longitude: -74.8)
        let points = [start, turn, start, turn, start]
        let stub = PlannerStub(trip(points))
        let route = try await stub.planner.plan(mode: .drive, waypoints: [start, start])
        #expect(route.source == .roads)
        #expect(route.distanceMeters > 50_000)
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

    @Test func matchesTheTraveledWayAndExcludesNearbyStopsOnOtherWays() async throws {
        let snappedFrom = Coordinate(latitude: 39.999, longitude: start.longitude)
        let along = Coordinate(latitude: 40.000018, longitude: -74.9994)
        let sideStreet = Coordinate(latitude: 40.000018, longitude: -74.999)
        let spur = Coordinate(latitude: 40, longitude: -74.9988)
        let tooFar = Coordinate(latitude: 40.000026, longitude: -74.998)
        let connector = Coordinate(latitude: 39.9995, longitude: start.longitude)
        let nonmember = Coordinate(latitude: 40, longitude: -74.9975)
        let stub = PlannerStub(trip(waypoints), overpass: stops([
            node(1, along), node(2, sideStreet), node(3, spur), node(4, tooFar), node(5, connector),
            node(6, nonmember), node(1, along), point(10, start), point(11, end),
            point(12, .init(latitude: 40.001, longitude: sideStreet.longitude)),
            point(13, .init(latitude: 40, longitude: -74.9987)),
            point(14, .init(latitude: 40.001, longitude: -74.9987)), point(15, snappedFrom),
            way(20, [10, 1, 4, 11]), way(21, [2, 12]), way(22, [3, 13, 14]), way(23, [15, 5, 10]),
        ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: [snappedFrom, end])
        #expect(route.trafficControls.map(\.kind) == [.stopSign])
        let control = try #require(route.trafficControls.first)
        let node = route.path[control.pathIndex]
        let projected = Coordinate(latitude: 40, longitude: along.longitude)
        #expect(MovementGeodesy.distance(from: node, to: projected) < 0.01)
        #expect(route.path.first == snappedFrom)
        #expect(route.segments.filter { $0.startIndex < $0.endIndex }.last?.endIndex == route.path.count - 1)
    }

    @Test func honorsWayDirectionAndKeepsTheRuleAfterSaving() async throws {
        let outbound = Coordinate(latitude: 40, longitude: -74.9994)
        let returning = Coordinate(latitude: 40, longitude: -74.9983)
        let stub = PlannerStub(trip(waypoints), trace: trace(waypoints, edges: """
            {"begin_shape_index":0,"end_shape_index":1,"way_id":20,"forward":true}
            """), overpass: stops([
                node(1, outbound, #", "direction":"backward""#),
                node(2, returning, #", "direction":"forward","stop":"all""#),
                point(10, start), point(11, end), way(20, [11, 2, 1, 10]),
            ]))
        let planned = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        let route = try JSONDecoder().decode(PlannedRoute.self, from: JSONEncoder().encode(planned))
        try #require(route.trafficControls.count == 2)
        let rules = StopSignRule.rules(in: route)
        #expect(rules[route.trafficControls[0].pathIndex] == .outbound)
        #expect(rules[route.trafficControls[1].pathIndex] == .allWayReturnOnly)
        let first = route.path[route.trafficControls[0].pathIndex]
        let second = route.path[route.trafficControls[1].pathIndex]
        #expect(MovementGeodesy.distance(from: first, to: outbound) < 0.01)
        #expect(MovementGeodesy.distance(from: second, to: returning) < 0.01)
        #expect(MovementTraffic.nodeIndices(in: route) == Set(route.trafficControls.map(\.pathIndex)))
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
                node(1, before), node(2, after), point(10, start), point(11, end),
                way(20, [10, 1, 2, 11]),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        let rules = StopSignRule.rules(in: route)
        #expect(route.trafficControls.compactMap { rules[$0.pathIndex] } == [.outbound, .returnOnly])
    }

    @Test(arguments: [false, true])
    func skipsDirectionalSignsWhenMatchingWayOrdersDisagree(_ hasWayIDs: Bool) async throws {
        let directional = Coordinate(latitude: 40, longitude: -74.9994)
        let allWay = Coordinate(latitude: 40, longitude: -74.9988)
        let undirected = Coordinate(latitude: 40, longitude: -74.9982)
        let intersection = Coordinate(latitude: 40, longitude: -74.9993)
        let points = hasWayIDs ? [start, directional, allWay, undirected, end] : [start, intersection, end]
        let trace = hasWayIDs ? self.trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1,"way_id":20},
            {"begin_shape_index":1,"end_shape_index":2,"way_id":21},
            {"begin_shape_index":2,"end_shape_index":3,"way_id":20},
            {"begin_shape_index":3,"end_shape_index":4,"way_id":20}
            """) : self.trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1},
            {"begin_shape_index":1,"end_shape_index":2}
            """)
        let stub = PlannerStub(trip(points), trace: trace, overpass: stops([
                node(1, directional, #", "direction":"forward""#),
                node(2, allWay, #", "direction":"forward","stop":"all""#), node(3, undirected),
                point(10, start), point(11, end), way(20, [10, 1, 2, 3, 11]), way(21, [11, 3, 2, 1, 10]),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        try #require(route.trafficControls.count == 1)
        let control = try #require(route.trafficControls.first)
        #expect(MovementGeodesy.distance(from: route.path[control.pathIndex], to: undirected) < 0.01)
    }

    @Test(arguments: [false, true])
    func adjacentEdgeWayIDDoesNotOverrideTheEdgeUnderTheStop(_ hasWayIDAtStop: Bool) async throws {
        let junction = Coordinate(latitude: 40, longitude: -74.9985)
        let stop = Coordinate(latitude: 40, longitude: -74.99851)
        let points = [start, junction, end]
        let currentWay = hasWayIDAtStop ? #","way_id":30"# : ""
        let adjacentWay = hasWayIDAtStop ? 20 : 30
        let stub = PlannerStub(trip(points), trace: trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1\(currentWay)},
            {"begin_shape_index":1,"end_shape_index":2,"way_id":\(adjacentWay)}
            """), overpass: stops([
                node(1, stop, #", "direction":"forward""#), point(10, start), point(11, end), way(20, [10, 1, 11]),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        if hasWayIDAtStop {
            #expect(route.trafficControls.isEmpty)
        } else {
            try #require(route.trafficControls.count == 1)
            let control = try #require(route.trafficControls.first)
            #expect(StopSignRule.rules(in: route)[control.pathIndex] == .outbound)
            #expect(MovementGeodesy.distance(from: route.path[control.pathIndex], to: stop) < 0.01)
        }
    }

    @Test(arguments: [false, true])
    func sharedEndpointUsesGeometryOnTheEdgeWithoutAWayID(_ wayFollowsUnidentifiedEdge: Bool) async throws {
        let junction = Coordinate(latitude: 40, longitude: -74.9985)
        let turnEnd = Coordinate(latitude: 40.001, longitude: junction.longitude)
        let points = [start, junction, turnEnd]
        let stub = PlannerStub(trip(points), trace: trace(points, edges: """
            {"begin_shape_index":0,"end_shape_index":1,"way_id":30},
            {"begin_shape_index":1,"end_shape_index":2}
            """), overpass: stops([
                node(1, junction, #", "direction":"both""#),
                point(10, start), point(11, turnEnd), way(20, wayFollowsUnidentifiedEdge ? [1, 11] : [10, 1]),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: [start, turnEnd])
        #expect(route.trafficControls.count == (wayFollowsUnidentifiedEdge ? 1 : 0))
        if let control = route.trafficControls.first {
            #expect(route.path[control.pathIndex] == junction)
        }
    }

    @Test(arguments: [false, true])
    func acceptsShortWaysTraversedEndToEndAndUsesWayIDsWhenPresent(_ hasWayIDs: Bool) async throws {
        let shortStart = Coordinate(latitude: 40, longitude: -74.9991)
        let stop = Coordinate(latitude: 40, longitude: -74.999)
        let shortEnd = Coordinate(latitude: 40, longitude: -74.9989)
        let parallel = Coordinate(latitude: 40.000012, longitude: -74.998)
        let points = [start, shortStart, shortEnd, end]
        let stub = PlannerStub(trip(points), trace: trace(points, edges: hasWayIDs ? """
            {"begin_shape_index":0,"end_shape_index":1,"way_id":30},
            {"begin_shape_index":1,"end_shape_index":2,"way_id":"20"},
            {"begin_shape_index":2,"end_shape_index":3,"way_id":31}
            """ : """
            {"begin_shape_index":0,"end_shape_index":1},
            {"begin_shape_index":1,"end_shape_index":2},
            {"begin_shape_index":2,"end_shape_index":3}
            """), overpass: stops([
                node(1, stop, #", "direction":"forward""#), node(2, parallel),
                point(10, shortStart), point(11, shortEnd),
                point(12, .init(latitude: parallel.latitude, longitude: shortEnd.longitude)),
                point(13, .init(latitude: parallel.latitude, longitude: end.longitude)),
                way(20, [10, 1, 11]), way(21, [12, 2, 13]),
            ]))
        let route = try await stub.planner.plan(mode: .drive, waypoints: waypoints)
        #expect(stub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
        #expect(route.trafficControls.count == (hasWayIDs ? 1 : 2))
        let control = try #require(route.trafficControls.first)
        #expect(StopSignRule.rules(in: route)[control.pathIndex] == .outbound)
        #expect(MovementGeodesy.distance(from: route.path[control.pathIndex], to: stop) < 0.01)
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
            """), overpass: stops([
                node(1, nearSignal), node(2, stop, #", "stop":"all""#), point(10, start), point(11, end),
                way(20, [10, 1, 2, 11]),
            ]))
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

    private func point(_ id: Int, _ coordinate: Coordinate) -> String {
        #"{"type":"node","id":\#(id),"lat":\#(coordinate.latitude),"lon":\#(coordinate.longitude)}"#
    }

    private func way(_ id: Int, _ nodes: [Int]) -> String {
        #"{"type":"way","id":\#(id),"nodes":\#(nodes),"tags":{"highway":"residential"}}"#
    }

    private func stops(_ elements: [String]) -> PlannerStub.Response {
        .http(200, #"{"elements":[\#(elements.joined(separator: ","))]}"#)
    }
}
