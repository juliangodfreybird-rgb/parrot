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

    @Test func legacyArchiveNeedsDepartureCoverageAndDropsUnclassifiedShops() async throws {
        let directory = URL.temporaryDirectory.appending(path: "town-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = DownloadFixture()
        let consent = RoutePlanningConsent.streetTestConsent()
        let source = consent.source(fixture.load)
        let initial = TownCache(source: source, directory: directory)
        let area = WanderArea(center: wanderCenter, radiusMeters: 400, startPoint: wanderPoint(450, 0))
        let saved = try await initial.download(area: area)
        #expect(await initial.lookup(for: area) != nil)
        let file = directory.appending(path: "\(saved.id).town")
        var archive = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        var town = try #require(archive["town"] as? [String: Any])
        town.removeValue(forKey: "formatVersion")
        archive["town"] = town
        var data = try #require(archive["data"] as? [String: Any])
        var places = try #require(data["places"] as? [[String: Any]])
        var legacyShop = try #require(places.first)
        legacyShop["kind"] = "shop"
        legacyShop["name"] = "Mather-Hodge"
        places.append(legacyShop)
        data["places"] = places
        archive["data"] = data
        try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0).write(to: file)
        consent.setAllowed(false)
        let cache = TownCache(source: source, directory: directory)
        #expect(await cache.lookup(for: area) == nil)
        let local = WanderArea(center: wanderCenter, radiusMeters: 400)
        let graph = try #require(await cache.lookup(for: local)?.graph)
        #expect(graph.places.compactMap(\.name) == ["Elm Bakery"])
        let player = RoutePlayer(locationService: MovementLocationFake(), streetSource: source, townCache: cache)
        let target = PlaybackTarget.preview(timeScale: 1)
        await player.startAmbient(.wander(local), settings: .init(), target: target)
        #expect(await player.state == .playing(target))
        await player.stop()
        #expect(await fixture.requests.count == 1)
    }

    @Test(arguments: [true, false])
    func partialTilesAndRevokedConsentNeverLeaveAnArchive(revoke: Bool) async throws {
        let directory = URL.temporaryDirectory.appending(path: "town-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = DownloadFixture(partialAfterFirst: !revoke)
        let consent = RoutePlanningConsent.streetTestConsent()
        let cache = TownCache(source: consent.source(fixture.load), directory: directory)
        let area = WanderArea(center: wanderCenter, radiusMeters: 1_200)
        await #expect(throws: ParrotError.self) {
            try await cache.download(area: area) { fraction in
                if revoke, fraction > 0 {
                    consent.setAllowed(false)
                    consent.setAllowed(true)
                }
            }
        }
        #expect(await cache.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(await fixture.requests.count == (revoke ? 1 : 5))
    }

    @Test func deletingDuringRefreshCancelsTheRequestAndKeepsTheTownDeleted() async throws {
        let directory = URL.temporaryDirectory.appending(path: "town-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let consent = RoutePlanningConsent.streetTestConsent()
        let fixture = DownloadFixture()
        let initial = TownCache(source: consent.source(fixture.load), directory: directory)
        let area = WanderArea(center: wanderCenter, radiusMeters: 400)
        let saved = try await initial.download(area: area)
        let paused = StreetTransportFake(blocking: true)
        defer { Task { await paused.releaseAll() } }
        let cache = TownCache(source: consent.source(paused.load), directory: directory)
        let refresh = Task { await cache.refreshIfStale(saved, now: .now.addingTimeInterval(31 * 86_400)) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await paused.active == 0, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await paused.active == 1)
        try await cache.delete(saved)
        await paused.releaseAll()
        await refresh.value
        #expect(await paused.cancellations == 1)
        #expect(await cache.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(saved.id).town").path))
    }

    @Test(arguments: [false, true])
    func cachedPlaybackRefreshesOnlyWithoutAConfirmedStart(preserveStart: Bool) async throws {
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
        await player.startAmbient(.wander(area), settings: .init(gpsWobble: false), target: .preview(timeScale: 20),
                                  startingAt: preserveStart ? startPoint : nil)
        var driver = ticks.makeAsyncIterator()
        let tick = try #require(await driver.next())
        var samples = player.samples.makeAsyncIterator()
        let start = try #require(await samples.next())
        #expect(MovementGeodesy.distance(from: start.onPath, to: startPoint) < 0.05)
        let deadline = ContinuousClock.now + (preserveStart ? .milliseconds(250) : .seconds(3))
        while let town = await cache.list().first, town.downloadedAt < saved.downloadedAt, .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let request = StreetRequest(center: wanderCenter, radius: 400, mode: .walk)
        let updated = try #require(await cache.lookup(for: request)?.graph)
        #expect(updated.edges.contains { $0.name == "New street" } == !preserveStart)
        #expect(await fixture.requests.count == (preserveStart ? 1 : 2))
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
    private let partialAfterFirst: Bool

    init(partialAfterFirst: Bool = false) { self.partialAfterFirst = partialAfterFirst }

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
        var payload: [String: Any] = ["elements": elements, "osm3s": ["timestamp_osm_base": "2026-11-01T18:00:00Z"]]
        if refreshed && partialAfterFirst { payload["remark"] = "tile incomplete" }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
