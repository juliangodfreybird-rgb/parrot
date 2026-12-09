import Foundation
import Testing
@testable import ParrotCore

extension RoutePlanningConsent {
    static func streetTestConsent(_ allowed: Bool = true) -> RoutePlanningConsent {
        let consent = RoutePlanningConsent()
        consent.setAllowed(allowed)
        return consent
    }

    func source(_ transport: @escaping OverpassStreets.Transport) -> OverpassStreets {
        OverpassStreets(consent: self, transport: transport)
    }
}

actor StreetTransportFake {
    private let blocking: Bool
    private(set) var requests: [URLRequest] = []
    private(set) var active = 0
    private(set) var maxActive = 0
    private(set) var cancellations = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(blocking: Bool = false) { self.blocking = blocking }

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        active += 1
        maxActive = max(maxActive, active)
        defer { active -= 1 }
        if blocking { await withCheckedContinuation { waiting.append($0) } }
        if Task.isCancelled { cancellations += 1 }
        return Self.response(for: request)
    }

    func releaseAll() {
        let pending = waiting
        waiting.removeAll()
        pending.forEach { $0.resume() }
    }

    static func response(for request: URLRequest) -> (Data, URLResponse) {
        let points = [
            wanderPoint(-80, 0), wanderCenter, wanderPoint(80, 0), wanderPoint(240, 0),
            wanderPoint(0, 65), wanderPoint(65, 65), wanderPoint(25, -25), wanderPoint(45, -25),
            wanderPoint(-24, 30), wanderPoint(-45, 30), wanderPoint(-64, -33), wanderPoint(64, -33),
        ]
        var elements: [[String: Any]] = points.enumerated().map { index, point in
            ["type": "node", "id": index + 1, "lat": point.latitude, "lon": point.longitude]
        }
        elements += [
            ["type": "way", "id": 100, "nodes": [1, 2, 3, 4],
             "tags": ["name": "Elm St", "highway": "residential"]],
            ["type": "way", "id": 101, "nodes": [2, 5, 6],
             "tags": ["name": "Shared Path", "highway": "footway", "bicycle": "yes"]],
            ["type": "way", "id": 102, "nodes": [2, 7, 8],
             "tags": ["name": "Private Way", "highway": "service", "access": "private"]],
            ["type": "way", "id": 103, "nodes": [2, 9, 10],
             "tags": ["name": "Steps", "highway": "steps"]],
            ["type": "way", "id": 104, "nodes": [11, 4, 12],
             "tags": ["name": "Leaves the Circle", "highway": "residential"]],
        ]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (try! JSONSerialization.data(withJSONObject: ["elements": elements]), response)
    }
}

struct AmbientOverpassTests {
    @Test(arguments: [TravelMode.walk, .bike])
    func makesOneBoundedModeSpecificRequestAndDiscardsDisallowedAndOutsideEdges(mode: TravelMode) async throws {
        let transport = StreetTransportFake()
        let lookup = try #require(RoutePlanningConsent.streetTestConsent().source(transport.load).lookup())
        let area = StreetRequest(center: wanderCenter, radius: 150, mode: mode)
        let graph = try #require(await lookup.fetch(area))
        let requests = await transport.requests
        let request = try #require(requests.first)
        let body = try #require(String(bytes: request.httpBody ?? Data(), encoding: .utf8)?.removingPercentEncoding)
        #expect(requests.count == 1)
        #expect(request.url?.host == "overpass-api.de")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 25)
        #expect(body.contains("[timeout:25]"))
        #expect(body.contains("out skel 20000"))
        #expect(body.contains("steps") == (mode == .walk))
        #expect(graph.nodes.allSatisfy(area.contains))
        #expect(Set(graph.edges.compactMap(\.name)) == (mode == .walk
            ? ["Elm St", "Shared Path", "Steps"] : ["Elm St", "Shared Path"]))
        #expect(graph.edges.count == (mode == .walk ? 6 : 4))
    }

    @Test func drivewaysAndPrivateWaysNeverEnterTheGraph() async throws {
        let transport: OverpassStreets.Transport = { request in
            let spots = (0..<20).map { wanderPoint(Double($0 * 10) - 100, 0) }
            var elements: [[String: Any]] = spots.enumerated().map { index, point in
                ["type": "node", "id": index + 1, "lat": point.latitude, "lon": point.longitude]
            }
            func way(_ id: Int, _ nodes: [Int], _ name: String, _ tags: [String: String]) -> [String: Any] {
                ["type": "way", "id": id, "nodes": nodes, "tags": tags.merging(["name": name]) { $1 }]
            }
            elements += [
                way(1, [1, 2, 3], "Maple Ct", ["highway": "residential"]),
                way(2, [3, 4, 5], "Sidewalk", ["highway": "footway", "footway": "sidewalk"]),
                way(3, [5, 6], "Driveway", ["highway": "service", "service": "driveway"]),
                way(4, [6, 7], "Aisle", ["highway": "service", "service": "parking_aisle"]),
                way(5, [5, 8], "Plain service", ["highway": "service"]),
                way(10, [5, 13], "Alley", ["highway": "service", "service": "alley"]),
                way(11, [5, 14], "Private despite foot tag", ["highway": "service", "access": "private", "foot": "yes"]),
                way(12, [5, 15], "Closed Street", ["highway": "residential", "access": "no", "foot": "yes"]),
                way(6, [8, 9], "Private foot", ["highway": "footway", "foot": "private"]),
                way(7, [9, 10], "Customers", ["highway": "footway", "access": "customers"]),
                way(8, [10, 11], "Plaza", ["highway": "pedestrian", "area": "yes"]),
                way(9, [11, 12], "Destination", ["highway": "residential", "access": "destination"]),
            ]
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (try JSONSerialization.data(withJSONObject: ["elements": elements]), response)
        }
        let lookup = try #require(RoutePlanningConsent.streetTestConsent().source(transport).lookup())
        let graph = try #require(await lookup.fetch(StreetRequest(center: wanderCenter, radius: 300, mode: .walk)))
        #expect(Set(graph.edges.compactMap(\.name)) == ["Maple Ct", "Sidewalk", "Plain service"])
    }

    @Test func parsesNodeWayAndRelationPlacesWithHoursInTheStreetRequest() async throws {
        let source = RoutePlanningConsent.streetTestConsent().source { request in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self).removingPercentEncoding ?? ""
            #expect(body.contains("out center"))
            #expect(body.contains("out bb"))
            #expect(body.contains("nwr[\"shop\"~\"^("))
            #expect(body.contains("node[\"entrance\"]"))
            #expect(body.contains("way[\"building\"]"))
            let json = """
            {"elements":[
              {"type":"way","id":1,"nodes":[10,11,12],"tags":{"highway":"residential"}},
              {"type":"node","id":10,"lat":40.002,"lon":-75.002},
              {"type":"node","id":11,"lat":40.002,"lon":-75.001},
              {"type":"node","id":12,"lat":40.002,"lon":-74.997},
              {"type":"node","id":10,"lat":40.002,"lon":-75.002,"tags":{"amenity":"bench"}},
              {"type":"node","id":20,"lat":40.00201,"lon":-75.001,"tags":{"entrance":"yes"}},
              {"type":"way","id":2,"nodes":[20,21,22,20],"tags":{"building":"yes"},"geometry":[
                {"lat":40.00201,"lon":-75.001},{"lat":40.0021,"lon":-75.0009},
                {"lat":40.0021,"lon":-75.0011},{"lat":40.00201,"lon":-75.001}
              ]},
              {"type":"way","id":2,"center":{"lat":40.002,"lon":-75.001},"tags":{"shop":"bakery","name":"Elm Bakery","opening_hours":"Mo-Su 07:00-21:00"}},
              {"type":"relation","id":3,"center":{"lat":40.002,"lon":-75.002},"tags":{"leisure":"park","name":"Elm Park"}},
              {"type":"relation","id":3,"bounds":{"minlat":40.001,"maxlat":40.003,"minlon":-75.003,"maxlon":-75.001},"tags":{"leisure":"park"}}
            ]}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }
        let lookup = try #require(source.lookup())
        let area = StreetRequest(center: wanderCenter, radius: 150, mode: .walk, startPoint: wanderPoint(430, 0))
        let graph = try #require(await lookup.fetch(area))
        #expect(graph.edges.count == 2)
        #expect(Set(graph.places.map(\.kind)) == [.bench, .bakery, .park])
        #expect(graph.places.count == 3)
        let bakery = try #require(graph.places.first { $0.kind == .bakery })
        #expect(bakery.name == "Elm Bakery")
        #expect(bakery.coordinate.longitude == -75.001)
        #expect(bakery.openingHours == "Mo-Su 07:00-21:00")
        #expect(bakery.entrance == Coordinate(latitude: 40.00201, longitude: -75.001))
        #expect(bakery.buildingID == 2)
        #expect(graph.buildings.first?.outline.count == 3)
        #expect(graph.places.first { $0.kind == .park }?.bounds?.contains(wanderCenter) == true)
    }

    @Test func townStopsRequireBrowsableTagsAndSafeNames() async throws {
        let source = RoutePlanningConsent.streetTestConsent().source { request in
            let (data, response) = StreetTransportFake.response(for: request)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var elements = try #require(json["elements"] as? [[String: Any]])
            let excludedShops = ["funeral_directors", "car", "car_repair", "car_parts", "motorcycle", "tyres",
                "storage_rental", "trade", "wholesale", "agrarian", "boat", "caravan", "fuel", "gas",
                "pawnbroker", "money_lender", "e-cigarette", "vape", "tobacco", "weapons", "frame", "vacant",
                "yes", "hairdresser", "beauty", "massage", "tattoo", "laundry", "dry_cleaning", "estate_agent",
                "insurance", "travel_agency", "copyshop", "mobile_phone_repair", "unknown"]
            var tags = excludedShops.map { ["shop": $0, "name": $0 == "funeral_directors" ? "Mather-Hodge Funeral Home" : "Shop \($0)"] }
            tags += [
                ["shop": "funeral_directors", "name": "Mather-Hodge"],
                ["shop": "general", "name": "SELF STORAGE"], ["shop": "gift", "name": "Dove Mortuary"],
                ["shop": "books", "name": "Quick bAiL"], ["shop": "general", "name": "Funeral Services"],
                ["amenity": "bank", "name": "Elm Bank"], ["amenity": "fuel", "shop": "convenience", "name": "Gas Stop"],
                ["shop": "bakery", "name": "Elm Bakery"], ["shop": "books", "name": "Elm Books"],
                ["shop": "chemist", "name": "Elm Chemist"], ["amenity": "library", "name": "Elm Library"],
            ]
            elements += tags.enumerated().map {
                ["type": "node", "id": 1_000 + $0.offset, "lat": wanderCenter.latitude,
                 "lon": wanderCenter.longitude, "tags": $0.element]
            }
            return (try JSONSerialization.data(withJSONObject: ["elements": elements]), response)
        }
        let lookup = try #require(source.lookup())
        let graph = try #require(await lookup.fetch(StreetRequest(center: wanderCenter, radius: 150, mode: .walk)))
        #expect(Set(graph.places.compactMap(\.name)) == ["Elm Bakery", "Elm Books", "Elm Chemist", "Elm Library"])
    }

    @Test func offAndRevokedBeforeDispatchNeverReachTransport() async throws {
        let consent = RoutePlanningConsent.streetTestConsent(false)
        let transport = StreetTransportFake()
        let source = consent.source(transport.load)
        #expect(source.lookup() == nil)
        consent.setAllowed(true)
        let lookup = try #require(source.lookup())
        consent.setAllowed(false)
        consent.setAllowed(true)
        let graph = await lookup.fetch(StreetRequest(center: wanderCenter, radius: 500, mode: .walk))
        #expect(graph == nil)
        #expect(await transport.requests.isEmpty)
    }

    @Test func liveTransportReadsAnOrdinaryResponseFromChunks() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreetStreamingProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = OverpassStreets(consent: .streetTestConsent(), session: session)
        let lookup = try #require(source.lookup())
        let area = StreetRequest(center: wanderCenter, radius: 150, mode: .walk)
        #expect(await lookup.fetch(area)?.edges.count == 6)
    }

    @Test(arguments: ["declared", "streamed"])
    func liveTransportRejectsOversizedDeclaredAndStreamedBodies(_ scenario: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreetStreamingProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let consent = RoutePlanningConsent.streetTestConsent()
        let ticket = try #require(consent.capture())
        let request = URLRequest(url: URL(string: "https://overpass.invalid/\(scenario)")!)
        let limit = 16 * 1024 * 1024
        let errorCode = await withTaskGroup(of: URLError.Code?.self) { group in
            group.addTask {
                do {
                    _ = try await session.roadData(for: request, ticket: ticket, byteLimit: limit)
                    return nil
                } catch {
                    return (error as? URLError)?.code
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let code = await group.next() ?? nil
            group.cancelAll()
            return code
        }
        #expect(errorCode == .dataLengthExceedsMaximum)
    }

    @Test func revokingAnInFlightRequestCancelsTransportAndDiscardsItsResponse() async throws {
        let consent = RoutePlanningConsent.streetTestConsent()
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancelled = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = consent.source { request in
            started.continuation.yield(())
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(3))
            } onCancel: {
                cancelled.continuation.yield(())
            }
            return StreetTransportFake.response(for: request)
        }
        let lookup = try #require(source.lookup())
        let result = Task { await lookup.fetch(StreetRequest(center: wanderCenter, radius: 500, mode: .walk)) }
        var first = started.stream.makeAsyncIterator()
        _ = await first.next()
        consent.setAllowed(false)
        consent.setAllowed(true)
        #expect(await result.value == nil)
        cancelled.continuation.finish()
        var cancellation = cancelled.stream.makeAsyncIterator()
        #expect(await cancellation.next() != nil)
    }
}

private final class StreetStreamingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        if scenario == "declared" || scenario == "streamed" {
            let headers = scenario == "declared" ? ["Content-Length": String(16 * 1024 * 1024 + 1)] : nil
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if scenario == "streamed" {
                let chunk = Data(repeating: 0x20, count: 1024 * 1024)
                for _ in 0..<16 { client?.urlProtocol(self, didLoad: chunk) }
                // Leave the stream open so the consumer has to cancel at the cap.
            } else {
                // URLProtocol may hold the response headers until the fake completes.
                // Send no body, so rejection must come from the declared length.
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let (data, response) = StreetTransportFake.response(for: request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.prefix(data.count / 2)))
        client?.urlProtocol(self, didLoad: Data(data.dropFirst(data.count / 2)))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
