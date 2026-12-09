import CryptoKit
import Foundation
import Testing
import zlib
@testable import ParrotCore

struct MapPackSourceTests {
    @Test func mergesBorderStreetsAndSavesAnOfflineTown() async throws {
        let fixture = try PackFixture()
        let consent = RoutePlanningConsent.streetTestConsent()
        let source = consent.source { _ in throw URLError(.notConnectedToInternet) }
        let directory = URL.temporaryDirectory.appending(path: "map-pack-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let packs = MapPackSource(transport: fixture.load)
        let cache = TownCache(source: source, mapPacks: packs, directory: directory)
        let lookup = try #require(source.lookup(preferPacksFrom: cache))
        let graph = try #require(await lookup.fetch(fixture.area))
        #expect(graph.edges.count == 2)
        #expect(graph.reachableNodes(from: 0).count == 3)
        #expect(graph.places.first?.openingHours == "24/7")
        #expect(await fixture.requests.count == 3)

        let nearby = StreetRequest(center: fixture.area.center, radius: 250, mode: .walk)
        let ticket = try #require(consent.capture())
        #expect(await packs.download(nearby, ticket: ticket) != nil)
        #expect(await fixture.requests.count == 3)

        consent.setAllowed(false)
        let offline = TownCache(source: source, directory: directory)
        #expect(await offline.lookup(for: fixture.area)?.graph.edges.count == 2)
        #expect(await offline.list().first?.osmTimestamp == "2026-12-01T00:00:00Z")
    }

    @Test func v2FetchesOnlyNeededCellsAndJoinsTheirTiles() async throws {
        let fixture = try PackFixture(version: 2)
        let packs = MapPackSource(transport: fixture.load)
        let ticket = try #require(RoutePlanningConsent.streetTestConsent().capture())
        let town = try #require(await packs.download(fixture.area, ticket: ticket))
        let graph = try #require(town.graph(in: fixture.area))
        #expect(graph.edges.count == 2)
        #expect(graph.reachableNodes(from: 0).count == 3)
        #expect(graph.edges.allSatisfy { $0.name == "Elm Street" })
        let place = try #require(graph.places.first)
        #expect(place.openingHours == "24/7")
        #expect(place.entrance == place.coordinate)
        #expect(graph.buildings.count == 1)
        #expect(graph.buildings.first?.id == place.buildingID)

        let requests = await fixture.requests
        #expect(requests.count == 5)
        #expect(requests.first == "/manifest.json")
        #expect(requests[1..<3].contains { $0.hasPrefix("/cells/n40_w76/") })
        #expect(requests[1..<3].contains { $0.hasPrefix("/cells/n40_w75/") })
        #expect(requests[3..<5].allSatisfy { $0.hasSuffix(".json.xz") })
        #expect(await packs.download(fixture.area, ticket: ticket) != nil)
        #expect(await fixture.requests == requests)
    }

    @Test func v2RejectsCorruptCellBeforeFetchingTiles() async throws {
        let fixture = try PackFixture(version: 2, corruptCell: true)
        let packs = MapPackSource(transport: fixture.load)
        let ticket = try #require(RoutePlanningConsent.streetTestConsent().capture())
        #expect(await packs.download(fixture.area, ticket: ticket) == nil)
        #expect(await fixture.requests.contains { $0.hasPrefix("/cells/") })
        #expect(await fixture.requests.allSatisfy { !$0.hasPrefix("/tiles/") })
    }

    @Test func rejectsMismatchedSHA() async throws {
        let fixture = try PackFixture(corrupt: true)
        let packs = MapPackSource(transport: fixture.load)
        let ticket = try #require(RoutePlanningConsent.streetTestConsent().capture())
        #expect(await packs.download(fixture.area, ticket: ticket) == nil)
        #expect(await fixture.requests.contains { $0.contains("/tiles/") })
    }

    @Test func fallsBackToOverpassWhenThePackServerFails() async throws {
        let fixture = try PackFixture(unavailable: true)
        let consent = RoutePlanningConsent.streetTestConsent()
        let source = consent.source(fixture.overpass)
        let cache = TownCache(source: source, mapPacks: MapPackSource(transport: fixture.load))
        let lookup = try #require(source.lookup(preferPacksFrom: cache))
        let graph = try #require(await lookup.fetch(fixture.area))
        #expect(graph.edges.map(\.name) == ["Overpass Street"])
        #expect(await fixture.requests == ["/manifest.json", "overpass"])
    }

    @Test func manualDownloadUsesPacksFirst() async throws {
        let fixture = try PackFixture()
        let source = RoutePlanningConsent.streetTestConsent().source { _ in
            throw URLError(.notConnectedToInternet)
        }
        let directory = URL.temporaryDirectory.appending(path: "map-pack-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = TownCache(source: source, mapPacks: MapPackSource(transport: fixture.load), directory: directory)
        let area = WanderArea(center: fixture.area.center, radiusMeters: fixture.area.radius)
        let saved = try await cache.download(area: area)
        #expect(await cache.lookup(for: area)?.town.id == saved.id)
        #expect(await fixture.requests.count == 3)
    }

    @Test func wrapsTileIDsAcrossTheAntimeridian() {
        let box = OverpassStreets.Box(south: -0.09, west: 179.99, north: -0.01, east: 180.01)
        #expect(MapPackSource.tileIDs(in: box) == ["s0.1_e179.9", "s0.1_w180.0"])
    }
}

private actor PackFixture {
    let area: StreetRequest
    private let manifest: Data
    private let tiles: [String: Data]
    private let unavailable: Bool
    private(set) var requests: [String] = []

    init(version: Int = 1, corrupt: Bool = false, unavailable: Bool = false, corruptCell: Bool = false) throws {
        self.unavailable = unavailable
        area = StreetRequest(center: Coordinate(latitude: 40.35, longitude: version == 2 ? -75 : -74.7),
                             radius: 300, mode: .walk)
        if version == 2 {
            let fixture = try Self.v2(corruptCell: corruptCell)
            manifest = fixture.manifest
            tiles = fixture.objects
            return
        }
        let west = """
        {"version":1,"town":{"points":[101,{"latitude":40.35,"longitude":-74.701},
          102,{"latitude":40.35,"longitude":-74.7}],"ways":[
          {"id":1,"nodes":[101,102],"tags":{"highway":"residential","name":"Elm Street"}}
        ],"places":[],"buildings":[]}}
        """
        let east = """
        {"version":1,"town":{"points":[102,{"latitude":40.35,"longitude":-74.7},
          103,{"latitude":40.35,"longitude":-74.699}],"ways":[
          {"id":2,"nodes":[102,103],"tags":{"highway":"residential","name":"Elm Street"}}
        ],"places":[{"coordinate":{"latitude":40.35,"longitude":-74.699},"kind":"bakery",
          "name":"Elm Bakery","openingHours":"24/7"}],"buildings":[]}}
        """
        var entries: [String: MapPackSource.Manifest.Tile] = [:]
        var tiles: [String: Data] = [:]
        for (id, json) in [("n40.3_w74.8", west), ("n40.3_w74.7", east)] {
            var data = try Self.gzip(json)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            entries[id] = .init(bytes: data.count, sha256: hash)
            if corrupt { data[data.startIndex + 10] ^= 1 }
            tiles["/tiles/\(id)/\(hash).json.gz"] = data
        }
        manifest = try JSONEncoder().encode(MapPackSource.Manifest(
            version: 1, osmTimestamp: "2026-12-01T00:00:00Z", tiles: entries))
        self.tiles = tiles
    }

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let path = url.path()
        requests.append(path)
        let data = unavailable ? nil : (path == "/manifest.json" ? manifest : tiles[path])
        return (data ?? Data(), try #require(HTTPURLResponse(
            url: url, statusCode: data == nil ? 503 : 200, httpVersion: nil, headerFields: nil)))
    }

    func overpass(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append("overpass")
        let json = """
        {"elements":[
          {"type":"node","id":1,"lat":40.35,"lon":-74.701},
          {"type":"node","id":2,"lat":40.35,"lon":-74.699},
          {"type":"way","id":3,"nodes":[1,2],"tags":{"highway":"residential","name":"Overpass Street"}}
        ]}
        """
        let url = try #require(request.url)
        return (Data(json.utf8), try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    private static func v2(corruptCell: Bool) throws -> (manifest: Data, objects: [String: Data]) {
        // Python stdlib XZ, CRC32, preset 3, matching the builder.
        let west = "/Td6WFoAAAFpIt42AgAhARQAAAD/5+wJ4ACVAHZdAD2IisaUU5CGpmN9JTuW2FXogDO5EqAYFu3CkzVDJBhnUK+wCGplY/E/UZpKjgieLMVPsF64EGQ8OB3hCS3zmllyteUlW3qwDUEF8Upi6MmYSVkVivim9mgT7TWq9vjQa6c5hCNVbJhPFigLkQxLM3Es4HzaIgAAAAA0rbmLAAGOAZYBAACKXGZDPjANiwIAAAAAAVla"
        let east = "/Td6WFoAAAFpIt42AgAhARQAAAD/5+wJ4AFZAN1dAD2IisaUU5CGpmN9JTuW2FXogDO5EqAYFu3CkzVH+cS8KabY3yEvFFYunh7CrAjQBRk+GRPo5Ouycge7jB7/uHJAIGfVkcyuNWlIFOWW2HChX4XMvtCCO9/UZPdlcIeyM6bIvRtWFqhz8EFZADoCVZW+kxfy26azIJIaatdQMh56x2wmNhe6JvZzAHK8N5gt8AzpEwd6eFKmpa7rdiUdJhOoihGjoiaf6ujw0YonaREVj7N2fqToOy2nHxnmNHvk/e32a34iFsgKJyQYM3owU7p2dmlduSdBZNmI14QAAAAAAIcNcQEAAfUB2gIAAFT4B/E+MA2LAgAAAAABWVo="
        func entry(_ data: Data) -> MapPackSource.Manifest.Tile {
            .init(bytes: data.count, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        var cells: [String: MapPackSource.Manifest.Tile] = [
            "n41_w75": .init(bytes: 1, sha256: String(repeating: "a", count: 64)),
        ]
        var objects: [String: Data] = [:]
        for (tileID, cellID, encoded) in [("n40.3_w75.1", "n40_w76", west), ("n40.3_w75.0", "n40_w75", east)] {
            let tile = try #require(Data(base64Encoded: encoded))
            let tileEntry = entry(tile)
            objects["/tiles/\(tileID)/\(tileEntry.sha256).json.xz"] = tile
            var cell = try JSONEncoder().encode(["tiles": [tileID: tileEntry]])
            let cellEntry = entry(cell)
            if corruptCell, cellID == "n40_w75" { cell[0] ^= 1 }
            objects["/cells/\(cellID)/\(cellEntry.sha256).json"] = cell
            cells[cellID] = cellEntry
        }
        let manifest = try JSONEncoder().encode(MapPackSource.Manifest(
            version: 2, osmTimestamp: "2026-12-01T00:00:00Z", cells: cells))
        return (manifest, objects)
    }

    private static func gzip(_ json: String) throws -> Data {
        var stream = z_stream()
        let initialized = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16,
                                       8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        try #require(initialized == Z_OK)
        defer { deflateEnd(&stream) }
        var bytes = Array(json.utf8)
        var compressed = [UInt8](repeating: 0, count: Int(deflateBound(&stream, UInt(bytes.count))))
        let result = bytes.withUnsafeMutableBufferPointer { input in
            compressed.withUnsafeMutableBufferPointer { output in
                stream.next_in = input.baseAddress
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = UInt32(output.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        try #require(result == Z_STREAM_END)
        return Data(compressed.prefix(Int(stream.total_out)))
    }
}
