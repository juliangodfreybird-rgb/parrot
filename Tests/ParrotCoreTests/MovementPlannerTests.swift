import Foundation
import os
import Testing
@testable import ParrotCore

struct MovementPlannerTests {
    private let start = Coordinate(latitude: 0, longitude: 0)
    private let through = Coordinate(latitude: 0, longitude: 0.0003)
    private let join = Coordinate(latitude: 0.0003, longitude: 0.0003)
    private let end = Coordinate(latitude: 0.0003, longitude: 0.0006)

    @Test func polyline6DecodesSignedDeltas() {
        #expect(Polyline6.decode("_izlhA~rlgdF_{geC~ywl@_kwzCn`{nI") == [
            Coordinate(latitude: 38.5, longitude: -120.2),
            Coordinate(latitude: 40.7, longitude: -120.95),
            Coordinate(latitude: 43.252, longitude: -126.453)
        ])
    }

    @Test(arguments: ["", "?", "_", "??_", "??~", "~~~~~~~?", "é?", "~~~~~^?"])
    func polyline6RejectsInvalidShapes(_ encoded: String) {
        #expect(Polyline6.decode(encoded) == nil)
    }

    @Test func postsValhallaRequestAndKeepsManeuverIndicesAfterDensifying() async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"status":0,"summary":{"length":0.100,"time":25},"legs":[
              {"shape":"???wQwQ?","maneuvers":[
                {"begin_shape_index":0,"end_shape_index":1,"length":0.03,"time":10},
                {"begin_shape_index":1,"end_shape_index":2,"length":0.03,"time":5},
                {"begin_shape_index":2,"end_shape_index":2,"length":0,"time":0}
              ]},
              {"shape":"wQwQ?wQ","maneuvers":[
                {"begin_shape_index":0,"end_shape_index":1,"length":0.04,"time":0}
              ]}
            ]}}
            """))
        let input = [start, Coordinate(latitude: 91, longitude: 0), through, end]
        let route = try await stub.planner.plan(mode: .bike, waypoints: input)

        #expect(stub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
        let request = try #require(stub.requests.first)
        #expect(request.url?.path == "/route")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 10)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Parrot/0.2 (open-source location simulator)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try requestBody(request)
        #expect(body["costing"] as? String == "bicycle")
        #expect(body["units"] as? String == "kilometers")
        #expect(body["shape_format"] as? String == "polyline6")
        #expect((body["costing_options"] as? [String: [String: String]])?["bicycle"]?["bicycle_type"] == "Hybrid")
        let locations = try #require(body["locations"] as? [[String: Any]])
        #expect(locations.compactMap { $0["type"] as? String } == ["break", "through", "break"])
        #expect(locations.compactMap { $0["lat"] as? Double } == [start.latitude, through.latitude, end.latitude])
        #expect(locations.compactMap { $0["lon"] as? Double } == [start.longitude, through.longitude, end.longitude])

        let traceRequest = try #require(stub.requests.last)
        #expect(traceRequest.url?.host == request.url?.host)
        #expect(traceRequest.httpMethod == "POST")
        #expect(traceRequest.timeoutInterval == 10)
        let traceBody = try requestBody(traceRequest)
        #expect(traceBody["costing"] as? String == "bicycle")
        #expect(traceBody["shape_match"] as? String == "edge_walk")
        let encoded = try #require(traceBody["encoded_polyline"] as? String)
        #expect(Polyline6.decode(encoded) == [start, through, join, end])
        let filters = try #require(traceBody["filters"] as? [String: Any])
        #expect(filters["action"] as? String == "include")
        let attributes = try #require(filters["attributes"] as? [String])
        #expect(Set(attributes).isSuperset(of: [
            "shape", "edge.speed_limit", "edge.road_class", "edge.use", "edge.tunnel", "edge.length",
            "edge.begin_shape_index", "edge.end_shape_index", "edge.way_id", "edge.traffic_signal", "node.traffic_signal"
        ]))

        #expect(route.source == .roads)
        #expect(route.waypoints == [start, through, end])
        #expect(route.path.first == start)
        #expect(route.path.last == end)
        #expect(route.path.filter { $0 == join }.count == 1)
        checkPathMetrics(route)
        #expect(route.segments == [
            RouteSegment(startIndex: 0, endIndex: 4, typicalSpeedMps: 3),
            RouteSegment(startIndex: 4, endIndex: 8, typicalSpeedMps: 6),
            RouteSegment(startIndex: 8, endIndex: 8, typicalSpeedMps: nil),
            RouteSegment(startIndex: 8, endIndex: 12, typicalSpeedMps: nil)
        ])
        #expect(route.path[4] == through)
        #expect(route.path[8] == join)
        checkSpacing(route.path)
    }

    @Test(arguments: [
        (TravelMode.drive, #", "highway":true"#, 10.0, RoadKind.highway, 10.0 / 0.85),
        (.drive, "", 32.0, .highway, 36.0),
        (.drive, "", 16.0, .ruralRoad, 16.0 / 0.85),
        (.drive, "", 12.1, .urbanStreet, 12.1 / 0.85),
        (.drive, #", "rough":true"#, 6.0, .track, 8.0),
        (.drive, #", "tunnel":true,"highway":true"#, 20.0, .tunnel, 20.0 / 0.85),
        (.walk, #", "travel_type":"footway""#, 1.5, .footpath, nil),
        (.bike, #", "ferry":true"#, 8.0, .ferry, nil)
    ] as [(TravelMode, String, Double, RoadKind, Double?)])
    func readsRoadKindAndEstimatesDriveLimits(
        mode: TravelMode, attributes: String, speed: Double, kind: RoadKind, limit: Double?
    ) async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"???wQ","maneuvers":[
              {"begin_shape_index":0,"end_shape_index":1,"length":\(speed / 1000),"time":1\(attributes)}
            ]}]}}
            """))
        let route = try await stub.planner.plan(mode: mode, waypoints: [start, through])
        let segment = try #require(route.segments.first)
        #expect(stub.requests.count == 2)
        #expect(route.source == .roads)
        #expect(segment.speedLimitSource == .estimated)
        #expect(segment.roadKind == kind)
        #expect(segment.endIndex == route.path.count - 1)
        if let limit {
            #expect(abs((segment.speedLimitMps ?? 0) - limit) < 1e-9)
        } else {
            #expect(segment.speedLimitMps == nil)
        }
    }

    @Test(arguments: ["en_US", "fr_FR"])
    func mapsPostedAndDefaultLimitsAndTrafficControls(localeID: String) async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"???wQwQ??wQ","maneuvers":[
                {"begin_shape_index":0,"end_shape_index":3,"length":0.12,"time":10}
            ]}]}}
            """), trace: .http(200, """
            {"shape":"???wQwQ??wQ","edges":[
              {"begin_shape_index":0,"end_shape_index":1,"speed_limit":40,"road_class":"residential",
               "end_node":{"traffic_signal":true}},
              {"begin_shape_index":1,"end_shape_index":2,"road_class":"primary","tunnel":true,
               "end_node":{"stop_sign":true}},
              {"begin_shape_index":2,"end_shape_index":3,"road_class":"secondary","length":2.5,
               "speed_limit":100,"traffic_signal":true,"target_percent_along":0.8}
            ]}
            """))
        let route = try await stub.planner(locale: Locale(identifier: localeID)).plan(mode: .drive, waypoints: [start, end])
        #expect(stub.requests.count == 2)
        let traveled = route.segments.filter { $0.startIndex < $0.endIndex }
        #expect(traveled.map(\.speedLimitSource) == [.posted, .roadDefault, .posted])
        let defaultLimit = localeID == "en_US" ? 55 * 0.44704 : 90.0 / 3.6
        #expect(traveled.map(\.speedLimitMps) == [40 / 3.6, defaultLimit, 100 / 3.6])
        #expect(traveled.map(\.isMajorRoad) == [false, true, true])
        #expect(traveled.map(\.roadKind) == [.urbanStreet, .tunnel, .ruralRoad])
        #expect(route.path[traveled[0].endIndex] == through)
        #expect(route.path[traveled[1].endIndex] == join)
        #expect(route.trafficControls.map(\.kind) == [.trafficSignal, .stopSign])
        for (control, intersection) in zip(route.trafficControls, [through, join]) {
            #expect(abs(MovementGeodesy.distance(from: route.path[control.pathIndex], to: intersection)) < 0.001)
        }
        checkPathMetrics(route)
        checkSpacing(route.path)
    }

    @Test func matchesCrossingWithDifferentVertexSpacingAndKeepsSnappedConnectors() async throws {
        let midpoint = Coordinate(latitude: 0, longitude: 0.00015)
        let endpoint = Coordinate(latitude: 0, longitude: 0.0006)
        let routedShape = Polyline6.encode([start, endpoint])
        let matchedShape = Polyline6.encode([start, midpoint, endpoint])
        let offRoad = Coordinate(latitude: -0.0001, longitude: 0)
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(routedShape)"}]}}
            """), trace: .http(200, """
            {"shape":"\(matchedShape)","edges":[
                {"begin_shape_index":0,"end_shape_index":1,"road_class":"residential","speed_limit":"unlimited"},
                {"begin_shape_index":1,"end_shape_index":2,"use":"pedestrian_crossing","road_class":"service_other"}
            ]}
            """))
        let route = try await stub.planner.plan(mode: .walk, waypoints: [offRoad, endpoint])
        #expect(route.path.first == offRoad)
        let traveled = route.segments.filter { $0.startIndex < $0.endIndex }
        #expect(traveled.map(\.roadKind) == [.unknown, .urbanStreet, .footpath])
        #expect(traveled.allSatisfy { $0.speedLimitMps == nil })
        let crossing = try #require(route.trafficControls.first)
        #expect(route.trafficControls.count == 1)
        #expect(crossing.kind == .pedestrianCrossing)
        #expect(abs(MovementGeodesy.distance(from: route.path[crossing.pathIndex], to: midpoint)) < 0.001)
        checkPathMetrics(route)
        checkSpacing(route.path)
    }

    @Test func signalNearTheStartKeepsItsReturnApproachAfterSaving() async throws {
        let node = Coordinate(latitude: 0, longitude: 0.00002)
        let finish = Coordinate(latitude: 0, longitude: 0.001)
        let shape = Polyline6.encode([start, node, finish])
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(shape)"}]}}
            """), trace: .http(200, """
            {"shape":"\(shape)","edges":[
              {"begin_shape_index":0,"end_shape_index":1,"traffic_signal":true},
              {"begin_shape_index":1,"end_shape_index":2}
            ]}
            """))
        let planned = try await stub.planner.plan(mode: .drive, waypoints: [start, finish])
        let route = try JSONDecoder().decode(PlannedRoute.self, from: JSONEncoder().encode(planned))
        let control = try #require(route.trafficControls.first)
        #expect(route.trafficControls.count == 1)
        #expect(route.path[control.pathIndex] == node)

        let expected = MovementGeodesy.destination(from: node, bearing: 90, distance: 4)
        let settings = MovementSettings(repeatMode: .backAndForth, gpsWobble: false)
        let hud = MovementHUDContext(route: route, repeatMode: settings.repeatMode)
        var stoppedOnReturn = false
        for seed in 0..<8 {
            var simulator = MovementSimulator(route: route, settings: settings, seed: UInt64(seed))
            for _ in 0..<160 {
                let sample = simulator.advance(by: 0.25)
                if sample.distanceCoveredMeters < route.distanceMeters {
                    #expect(sample.speedMps > 0)
                }
                if hud.isStoppedAtRedLight(sample) {
                    #expect(sample.headingDegrees > 180)
                    let offset = MovementGeodesy.forwardDistance(from: expected, to: sample.onPath, heading: 270)
                    #expect((-20...1.5).contains(offset))
                    stoppedOnReturn = true
                    break
                }
            }
        }
        #expect(stoppedOnReturn)
    }

    @Test func savedRoutesPreserveNewMetadataAndReadOlderRoutes() throws {
        var route = movementTestRoute(mode: .drive, path: [start, through, end])
        route.segments[0].speedLimitMps = 50 / 3.6
        route.segments[0].speedLimitSource = .posted
        route.segments[0].isMajorRoad = true
        route.trafficControls = [TrafficControl(pathIndex: 1, kind: .trafficSignal)]

        let data = try JSONEncoder().encode(route)
        #expect(try JSONDecoder().decode(PlannedRoute.self, from: data) == route)
        var legacy = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var segments = try #require(legacy["segments"] as? [[String: Any]])
        segments[0].removeValue(forKey: "speedLimitSource")
        segments[0].removeValue(forKey: "isMajorRoad")
        legacy["segments"] = segments
        legacy.removeValue(forKey: "trafficControls")
        let decoded = try JSONDecoder().decode(PlannedRoute.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.segments[0].speedLimitSource == .estimated)
        #expect(!decoded.segments[0].isMajorRoad)
        #expect(decoded.trafficControls.isEmpty)
    }

    @Test func traceTimeoutKeepsRoadGeometryAndEstimatesAndDoesNotRetry() async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"???wQ","maneuvers":[
                {"begin_shape_index":0,"end_shape_index":1,"length":0.03,"time":3}
            ]}]}}
            """), trace: .timeout)
        let route = try await stub.planner.plan(mode: .drive, waypoints: [start, through])
        #expect(stub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
        #expect(route.source == .roads)
        #expect(route.segments.first?.speedLimitMps == 10 / 0.85)
        #expect(route.segments.first?.speedLimitSource == .estimated)
        #expect(route.trafficControls.isEmpty)
    }

    @Test func invalidTraceGeometryKeepsTheOriginalRoadRoute() async throws {
        let routeShape = Polyline6.encode([start, through, join, end])
        let shiftedShape = Polyline6.encode([start, through, join, end].map {
            Coordinate(latitude: $0.latitude + 0.0001, longitude: $0.longitude)
        })
        let routeResponse = PlannerStub.Response.http(200, """
            {"trip":{"legs":[{"shape":"\(routeShape)","maneuvers":[
                {"begin_shape_index":0,"end_shape_index":3,"length":0.12,"time":10}
            ]}]}}
            """)
        let baselineStub = PlannerStub(routeResponse)
        let baseline = try await baselineStub.planner.plan(mode: .drive, waypoints: [start, end])
        #expect(baselineStub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
        #expect(baseline.source == .roads)
        let edge = """
            {"begin_shape_index":0,"end_shape_index":1,"speed_limit":82,"traffic_signal":true}
            """
        let outside = """
            {"begin_shape_index":1,"end_shape_index":4,"speed_limit":90}
            """
        let overlapping = """
            {"begin_shape_index":0,"end_shape_index":2,"speed_limit":90}
            """
        for trace in [
            """
            {"edges":[\(edge)]}
            """,
            """
            {"shape":"??_","edges":[\(edge)]}
            """,
            """
            {"shape":"\(shiftedShape)","edges":[\(edge)]}
            """,
            """
            {"shape":"\(routeShape)","edges":[\(edge),\(outside)]}
            """,
            """
            {"shape":"\(routeShape)","edges":[\(edge),\(overlapping)]}
            """,
        ] {
            let stub = PlannerStub(routeResponse, trace: .http(200, trace))
            let result = try await stub.planner.plan(mode: .drive, waypoints: [start, end])
            #expect(stub.requests.map { $0.url?.path } == ["/route", "/trace_attributes"])
            #expect(result == baseline)
        }
    }

    @Test(arguments: [TravelMode.walk, .drive])
    func fallsBackWithoutRetryingOnNetworkAndRoutingFailures(_ mode: TravelMode) async throws {
        for response in [PlannerStub.Response.networkError, .http(503, ""), .http(200, #"{"trip":{"legs":[]}}"#),
                         .http(200, #"{"trip":{"legs":[{"shape":"??_"}]}}"#)] {
            let stub = PlannerStub(response)
            let route = try await stub.planner.plan(mode: mode, waypoints: [start, through, end])
            #expect(stub.requests.count == 1)
            let request = try #require(stub.requests.first)
            let body = try requestBody(request)
            #expect(body["costing"] as? String == (mode == .walk ? "pedestrian" : "auto"))

            #expect(route.source == .straightLine)
            #expect(route.path.first == start)
            #expect(route.path.contains(through))
            #expect(route.path.last == end)
            #expect(route.segments == [RouteSegment(
                startIndex: 0, endIndex: route.path.count - 1, typicalSpeedMps: nil
            )])
            let pathLength = zip(route.path, route.path.dropFirst()).reduce(0.0) {
                $0 + MovementGeodesy.distance(from: $1.0, to: $1.1)
            }
            #expect(abs(route.distanceMeters - pathLength) < 0.001)
            #expect(abs(route.expectedDuration - pathLength / mode.defaultSpeedMps) < 0.001)
            checkSpacing(route.path)
        }
    }

    @Test func rejectsInsufficientValidWaypointsWithoutRequesting() async {
        let stub = PlannerStub(.networkError)
        do {
            _ = try await stub.planner.plan(mode: .walk, waypoints: [
                start, Coordinate(latitude: .nan, longitude: 0)
            ])
            Issue.record("Expected invalid_route")
        } catch {
            #expect(error.code == "invalid_route")
        }
        #expect(stub.requests.isEmpty)
    }

    @Test func densifiesAcrossTheDatelineAlongTheShortArc() async throws {
        let stub = PlannerStub(.networkError)
        let west = Coordinate(latitude: 60, longitude: 179.9995)
        let east = Coordinate(latitude: 60, longitude: -179.9995)
        let route = try await stub.planner.plan(mode: .walk, waypoints: [west, east])
        #expect((55...57).contains(route.distanceMeters))
        #expect(route.path.allSatisfy { abs($0.longitude) >= 179.9995 && $0.isValid })
        checkSpacing(route.path)
    }

    @Test(arguments: ["gE", "wQ"])
    func separatedLegsUseTheLocalFallback(_ latitude: String) async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"???wQ"},{"shape":"\(latitude)wQ?wQ"}]}}
            """))
        let route = try await stub.planner.plan(mode: .walk, waypoints: [start, through, end])
        #expect(stub.requests.count == 1)
        #expect(route.source == .straightLine)
        #expect(!route.path.contains(join))
        checkPathMetrics(route)
    }

    @Test func smallLegJoinsAndSnappedEndpointsAreIncludedInDistanceAndTime() async throws {
        let stub = PlannerStub(.http(200, """
            {"trip":{"summary":{"length":99,"time":999},"legs":[
              {"shape":"???wQ","maneuvers":[{"begin_shape_index":0,"end_shape_index":1,"length":0.03,"time":10}]},
              {"shape":"WwQ?wQ","maneuvers":[{"begin_shape_index":0,"end_shape_index":1,"length":0.04,"time":10}]}
            ]}}
            """))
        let route = try await stub.planner.plan(mode: .walk, waypoints: [start, through, end])
        #expect(route.source == .roads)
        #expect(route.path.contains(Coordinate(latitude: 0.000012, longitude: 0.0003)))
        #expect(route.path.last == end)
        #expect(route.segments.map(\.typicalSpeedMps) == [3, nil, 4, nil])
        checkPathMetrics(route)
    }

    @Test func widensSpacingAcrossLongLegsToCapTotalGeometry() async throws {
        let middle = Coordinate(latitude: 0, longitude: 7)
        let finish = Coordinate(latitude: 1, longitude: 14)
        let route = try await StraightLineRoutePlanner().plan(mode: .drive, waypoints: [start, middle, finish])
        #expect(route.path.count <= 50_000)
        #expect(route.path.count > 40_000)
        #expect(route.path.first == start)
        #expect(route.path.contains(middle))
        #expect(route.path.last == finish)
        checkPathMetrics(route)
    }

    @Test func rejectsAnOversizedRouteBeforeAnyRequest() async {
        let stub = PlannerStub(.networkError)
        let far = Coordinate(latitude: 0, longitude: 20)
        for planner in [stub.planner as any RoutePlanner, StraightLineRoutePlanner()] {
            do {
                _ = try await planner.plan(mode: .drive, waypoints: [start, far])
                Issue.record("Expected invalid_route")
            } catch {
                #expect(error.code == "invalid_route")
                #expect(error.message.contains("shorter routes"))
            }
        }
        #expect(stub.requests.isEmpty)
    }

    @Test func revokingConsentWhileTheRouteIsPendingPreventsEnrichment() async throws {
        let allowed = OSAllocatedUnfairLock(initialState: true)
        let shape = Polyline6.encode([start, end])
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(shape)"}]}}
            """, beforeReply: { allowed.withLock { $0 = false } }))
        let planner = stub.planner(isAllowed: { allowed.withLock { $0 } })
        let route = try await planner.plan(mode: .drive, waypoints: [start, end])

        #expect(route.source == .straightLine)
        #expect(route.waypoints == [start, end])
        #expect(stub.allRequests.map { $0.url?.path } == ["/route"])
    }

    @Test(arguments: [(0, 0), (2, 1), (3, 2)])
    func checksConsentBeforeEachRequest(allowedChecks: Int, expectedRequests: Int) async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let shape = Polyline6.encode([start, end])
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(shape)"}]}}
            """))
        let planner = stub.planner {
            calls.withLock {
                $0 += 1
                return $0 <= allowedChecks
            }
        }
        let route = try await planner.plan(mode: .drive, waypoints: [start, end])

        #expect(route.source == .straightLine)
        #expect(stub.allRequests.count == expectedRequests)
    }

    @Test func sharedConsentOffSkipsRoutingAndEnrichment() async throws {
        let consent = RoutePlanningConsent()
        let stub = PlannerStub(.networkError)
        let route = try await stub.planner(consent: consent).plan(mode: .drive, waypoints: [start, end])
        #expect(route.source == .straightLine)
        #expect(stub.allRequests.isEmpty)
    }

    @Test func revokingImmediatelyBeforeSubmissionInvalidatesTheCapturedTicket() async throws {
        let consent = RoutePlanningConsent()
        consent.setAllowed(true)
        let ticket = try #require(consent.capture())
        #expect(ticket.check())
        let stub = PlannerStub(.http(200, "{}"))
        do {
            _ = try await stub.submit(with: ticket) {
                consent.setAllowed(false)
                consent.setAllowed(true)
                return true
            }
            Issue.record("Expected the old ticket to prevent submission")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(!ticket.check())
        #expect(stub.allRequests.isEmpty)

        let newTicket = try #require(consent.capture())
        _ = try await stub.submit(with: newTicket) { true }
        #expect(stub.allRequests.count == 1)
    }

    @Test func restoringConsentDoesNotAuthorizeEnrichmentForAnEarlierPlan() async throws {
        let consent = RoutePlanningConsent()
        consent.setAllowed(true)
        let revokeOnReply = OSAllocatedUnfairLock(initialState: true)
        let shape = Polyline6.encode([start, end])
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(shape)"}]}}
            """, beforeReply: {
                if revokeOnReply.withLock({ $0 }) {
                    consent.setAllowed(false)
                    consent.setAllowed(true)
                }
            }))
        let planner = stub.planner(consent: consent)
        let route = try await planner.plan(mode: .drive, waypoints: [start, end])

        #expect(route.source == .straightLine)
        #expect(route.waypoints == [start, end])
        #expect(stub.allRequests.map { $0.url?.path } == ["/route"])

        revokeOnReply.withLock { $0 = false }
        let newRoute = try await planner.plan(mode: .drive, waypoints: [start, end])
        #expect(newRoute.source == .roads)
        #expect(Set(stub.allRequests.dropFirst(2).compactMap { $0.url?.path }) == ["/trace_attributes", "/api/interpreter"])
    }

    @Test func cancelledPlansDoNotBuildFallbacksOrMakeRequests() async {
        let stub = PlannerStub(.networkError)
        for planner in [stub.planner as any RoutePlanner, StraightLineRoutePlanner()] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await planner.plan(mode: .drive, waypoints: [start, end])
            }
            switch await task.result {
            case .success:
                Issue.record("Expected cancellation")
            case let .failure(error):
                #expect((error as? ParrotError)?.code == "cancelled")
            }
        }
        #expect(stub.requests.isEmpty)
    }

    private func checkPathMetrics(_ route: PlannedRoute) {
        let lengths = zip(route.path, route.path.dropFirst()).map {
            MovementGeodesy.distance(from: $0.0, to: $0.1)
        }
        let duration = route.segments.reduce(0.0) { duration, segment in
            let distance = lengths[segment.startIndex..<segment.endIndex].reduce(0, +)
            return duration + distance / (segment.typicalSpeedMps ?? route.mode.defaultSpeedMps)
        }
        #expect(abs(route.distanceMeters - lengths.reduce(0, +)) < 0.001)
        #expect(abs(route.expectedDuration - duration) < 0.001)
    }

    private func requestBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try recordedRequestBody(request)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func checkSpacing(_ path: [Coordinate]) {
        #expect(zip(path, path.dropFirst()).allSatisfy {
            MovementGeodesy.distance(from: $0.0, to: $0.1) <= 10.000_001
        })
    }
}

func recordedRequestBody(_ request: URLRequest) throws -> Data {
    var data = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { break }
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
    return data
}

final class PlannerStub: Sendable {
    enum Response: Sendable {
        case http(Int, String, beforeReply: @Sendable () -> Void = {})
        case networkError
        case timeout
    }

    private let host = UUID().uuidString.lowercased() + ".invalid"
    private let session: URLSession

    init(_ response: Response, trace: Response = .http(404, ""),
         overpass: Response = .http(200, #"{"elements":[]}"#)) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
        StubURLProtocol.registry.register(response, trace: trace, overpass: overpass, for: host)
    }

    deinit {
        session.invalidateAndCancel()
        StubURLProtocol.registry.remove(host)
    }

    var planner: ValhallaRoutePlanner { planner(locale: .current) }

    func planner(locale: Locale = .current, consent: RoutePlanningConsent? = nil,
                 isAllowed: @escaping @Sendable () -> Bool = { true }) -> ValhallaRoutePlanner {
        let baseURL = URL(string: "https://\(host)")!
        let overpassURL = baseURL.appendingPathComponent("api/interpreter")
        if let consent {
            return ValhallaRoutePlanner(baseURL: baseURL, session: session, locale: locale,
                                       overpassURL: overpassURL, consent: consent)
        }
        return ValhallaRoutePlanner(baseURL: baseURL, session: session, locale: locale,
                                   overpassURL: overpassURL, isAllowed: isAllowed)
    }

    func submit(with ticket: RoutePlanningConsent.Ticket, isAllowed: @Sendable () -> Bool) async throws
        -> (Data, URLResponse) {
        let request = URLRequest(url: URL(string: "https://\(host)/route")!)
        return try await session.roadData(for: request, ticket: ticket, isAllowed: isAllowed)
    }

    var allRequests: [URLRequest] { StubURLProtocol.registry.requests(for: host) }
    var requests: [URLRequest] { allRequests.filter { $0.url?.path != "/api/interpreter" } }
    var overpassRequests: [URLRequest] { allRequests.filter { $0.url?.path == "/api/interpreter" } }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = Registry()

    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [String: (route: PlannerStub.Response, trace: PlannerStub.Response,
                                         overpass: PlannerStub.Response)] = [:]
        private var recorded: [String: [URLRequest]] = [:]

        func register(_ route: PlannerStub.Response, trace: PlannerStub.Response,
                      overpass: PlannerStub.Response, for host: String) {
            lock.withLock { responses[host] = (route, trace, overpass) }
        }

        func remove(_ host: String) {
            lock.withLock {
                responses[host] = nil
                recorded[host] = nil
            }
        }

        func requests(for host: String) -> [URLRequest] {
            lock.withLock { recorded[host] ?? [] }
        }

        func response(for request: URLRequest, host: String) -> PlannerStub.Response? {
            lock.withLock {
                recorded[host, default: []].append(request)
                switch request.url?.path {
                case "/route": return responses[host]?.route
                case "/trace_attributes": return responses[host]?.trace
                case "/api/interpreter": return responses[host]?.overpass
                default: return nil
                }
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let response = Self.registry.response(for: request, host: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch response {
        case .networkError:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .timeout:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case let .http(statusCode, json, beforeReply):
            beforeReply()
            let response = HTTPURLResponse(
                url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
