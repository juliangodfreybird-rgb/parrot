import Foundation
import os
import Testing
@testable import ParrotCore

/// Revocable permission for testing the transport in isolation.
final class TestStreetConsent: Sendable {
    private struct State {
        var allowed: Bool
        var generation = 0
    }
    private let state: OSAllocatedUnfairLock<State>

    init(_ allowed: Bool = true) { state = OSAllocatedUnfairLock(initialState: State(allowed: allowed)) }

    func setAllowed(_ allowed: Bool) {
        state.withLock {
            if $0.allowed && !allowed { $0.generation += 1 }
            $0.allowed = allowed
        }
    }

    func permission() -> OverpassStreets.Permission? {
        guard let generation = state.withLock({ $0.allowed ? $0.generation : nil }) else { return nil }
        return { self.state.withLock { $0.allowed && $0.generation == generation } }
    }

    func source(_ transport: @escaping OverpassStreets.Transport) -> OverpassStreets {
        OverpassStreets(permission: permission, transport: transport)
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
        let lookup = try #require(TestStreetConsent().source(transport.load).lookup())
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

    @Test func offAndRevokedBeforeDispatchNeverReachTransport() async throws {
        let consent = TestStreetConsent(false)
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

    @Test func revokingAnInFlightRequestCancelsTransportAndDiscardsItsResponse() async throws {
        let consent = TestStreetConsent()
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
