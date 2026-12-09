import Foundation
import Testing
@testable import ParrotCore

struct TownCacheTests {
    @Test func persistsBothModesWithCoverageAndDeletesTheFile() async throws {
        let directory = URL.temporaryDirectory.appending(path: "town-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = DownloadFixture()
        let source = RoutePlanningConsent.streetTestConsent().source(fixture.load)
        let cache = TownCache(source: source, directory: directory)
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderPoint(500, 0))
        let progress = DownloadProgress()
        let saved = try await cache.download(area: area, name: "Elm", progress: progress.add)
        #expect(saved.bytes > 0)
        #expect(saved.osmTimestamp == "2026-11-01T18:00:00Z")
        #expect(await progress.values == [0, 0.5, 1])
        #expect(await fixture.requests.first?.timeoutInterval == 90)
        let reloaded = TownCache(source: source, directory: directory)
        #expect(await reloaded.list().map(\.name) == ["Elm"])
        #expect(await reloaded.lookup(for: area)?.town.id == saved.id)
        #expect(await reloaded.lookup(for: WanderArea(center: wanderPoint(120, 0), radiusMeters: 400)) == nil)
        #expect(await reloaded.lookup(for: WanderArea(center: wanderCenter, radiusMeters: 400,
                                                       startPoint: wanderPoint(520, 0))) == nil)
        for mode in [TravelMode.walk, .bike] {
            let request = StreetRequest(center: wanderCenter, radius: 400, mode: mode)
            let graph = try #require(await reloaded.lookup(for: request)?.graph)
            #expect(graph.places.first?.openingHours == "24/7")
            #expect(graph.edges.contains { $0.name == "Steps" } == (mode == .walk))
            #expect(graph.edges.contains { $0.name == "Bridleway" } == (mode == .bike))
        }
        try await reloaded.delete(saved)
        #expect(await reloaded.list().isEmpty)
        #expect(await TownCache(source: source, directory: directory).list().isEmpty)
        #expect(await fixture.requests.count == 1)
    }

    @Test func staleRefreshStartsAfterCachedPlaybackAndKeepsItsGraph() async throws {
        let directory = URL.temporaryDirectory.appending(path: "town-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = DownloadFixture()
        let source = RoutePlanningConsent.streetTestConsent().source(fixture.load)
        let initial = TownCache(source: source, directory: directory)
        let startPoint = wanderPoint(90, 0)
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: startPoint)
        let saved = try await initial.download(area: area, name: "Elm")
        let file = directory.appending(path: "\(saved.id).town")
        let persisted = try Data(contentsOf: file)
        var archive = try #require(PropertyListSerialization.propertyList(from: persisted, format: nil) as? [String: Any])
        var metadata = try #require(archive["town"] as? [String: Any])
        metadata["downloadedAt"] = Date.now.addingTimeInterval(-31 * 86_400)
        archive["town"] = metadata
        try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0).write(to: file)

        let cache = TownCache(source: source, directory: directory)
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: MovementLocationFake(), seed: 18,
                                 streetSource: source, townCache: cache) { clock.yield($0) }
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: .preview(timeScale: 20))
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        let start = try #require(await samples.next())
        #expect(MovementGeodesy.distance(from: start.onPath, to: startPoint) < 0.05)
        let deadline = ContinuousClock.now + .seconds(3)
        while let town = await cache.list().first, town.downloadedAt < saved.downloadedAt, .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let request = StreetRequest(center: wanderCenter, radius: 400, mode: .walk)
        let updated = try #require(await cache.lookup(for: request)?.graph)
        #expect(updated.edges.contains { $0.name == "New street" })
        #expect(await fixture.requests.count == 2)
        for _ in 0..<25 { #expect(await tick()) }
        let walking = try #require(await samples.next())
        #expect(walking.distanceCoveredMeters > 10)
        #expect(abs(WanderPlane(origin: wanderCenter).point(walking.onPath).y) < 0.05)
        await player.stop()
    }
}

private actor DownloadProgress {
    private(set) var values: [Double] = []
    func add(_ value: Double) async { values.append(value) }
}

private actor DownloadFixture {
    private(set) var requests: [URLRequest] = []

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let refreshed = requests.count > 1
        let coordinates = [wanderCenter, refreshed ? wanderPoint(0, 120) : wanderPoint(120, 0),
                           wanderPoint(170, 0), wanderPoint(-150, 0)]
        var elements: [[String: Any]] = coordinates.enumerated().map {
            ["type": "node", "id": $0.offset + 1, "lat": $0.element.latitude, "lon": $0.element.longitude]
        }
        elements[0]["tags"] = ["shop": "bakery", "name": "Elm Bakery", "opening_hours": "24/7"]
        elements += [
            ["type": "way", "id": 10, "nodes": [1, 2], "tags": ["highway": "residential", "name": refreshed ? "New street" : "Elm Street"]],
            ["type": "way", "id": 11, "nodes": [2, 3], "tags": ["highway": "steps", "name": "Steps"]],
            ["type": "way", "id": 12, "nodes": [1, 4], "tags": ["highway": "bridleway", "bicycle": "yes", "name": "Bridleway"]],
        ]
        let body = try JSONSerialization.data(withJSONObject: [
            "elements": elements, "osm3s": ["timestamp_osm_base": "2026-11-01T18:00:00Z"],
        ])
        return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
