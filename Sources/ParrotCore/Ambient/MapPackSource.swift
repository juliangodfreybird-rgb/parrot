import CryptoKit
import Foundation
import zlib

/// Loads versioned static OSM tiles before consulting a live provider.
public actor MapPackSource {
    public static let defaultServer = "https://pub-3d054ef9eae74759896994cf3da0817a.r2.dev"

    struct Manifest: Codable, Sendable {
        struct Tile: Codable, Sendable {
            let bytes: Int
            let sha256: String
        }

        let version: Int
        let osmTimestamp: String?
        let tiles: [String: Tile]
    }

    struct Tile: Codable, Sendable {
        let version: Int
        let town: OverpassStreets.RawTown
    }

    private enum InvalidPack: Error { case response, coverage, checksum, format, size, timeout }

    static let budget: Duration = .seconds(12)
    private static let tileLimit = 50 * 1024 * 1024
    private static let manifestLimit = 16 * 1024 * 1024
    private typealias Transport = @Sendable (URLRequest, RoutePlanningConsent.Ticket, Int) async throws -> (Data, URLResponse)
    private let server: @Sendable () async -> String
    private let transport: Transport
    private var fetching = false
    private var manifest: (base: URL, expires: ContinuousClock.Instant, value: Manifest)?
    // Keep verified compressed tiles from the latest successful request for nearby areas.
    private var cachedTiles: [String: Data] = [:]

    public init(server: @escaping @Sendable () async -> String = { MapPackSource.defaultServer }) {
        self.server = server
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 6
        let session = URLSession(configuration: configuration)
        transport = { request, ticket, limit in
            try await session.roadData(for: request, ticket: ticket, byteLimit: limit + 1)
        }
    }

    init(server: @escaping @Sendable () async -> String = { MapPackSource.defaultServer },
         transport: @escaping OverpassStreets.Transport) {
        self.server = server
        self.transport = { request, _, _ in try await transport(request) }
    }

    func download(_ area: StreetRequest, ticket: RoutePlanningConsent.Ticket,
                  progress: @escaping TownCache.Progress = { _ in }) async -> OverpassStreets.RawTown? {
        guard !fetching, ticket.check(), !Task.isCancelled, area.center.isValid,
              area.radius.isFinite, (50...10_805).contains(area.radius) else { return nil }
        fetching = true
        defer { fetching = false }

        let address = await server().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        guard let components = URLComponents(string: address), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let base = components.url else {
            ParrotLog.write(.network, "Map pack server URL is invalid", level: .warning)
            return nil
        }

        do {
            let town = try await withThrowingTaskGroup(of: OverpassStreets.RawTown.self) { group in
                group.addTask { try await self.load(area, from: base, ticket: ticket, progress: progress) }
                group.addTask {
                    try await Task.sleep(for: Self.budget)
                    throw InvalidPack.timeout
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            try Self.check(ticket)
            ParrotLog.write(.network, "Map pack area loaded")
            return town
        } catch is CancellationError {
            return nil
        } catch {
            // Transport errors can embed the URL, which contains the tile coordinates.
            ParrotLog.write(.network, "Map pack area unavailable", level: .warning)
            return nil
        }
    }

    private func load(_ area: StreetRequest, from base: URL, ticket: RoutePlanningConsent.Ticket,
                      progress: @escaping TownCache.Progress) async throws -> OverpassStreets.RawTown {
        let box = OverpassStreets.boundingBox(center: area.center, radius: area.downloadStreetRadius)
        let ids = Self.tileIDs(in: box)
        let index: Manifest
        if let manifest, manifest.base == base, manifest.expires > .now {
            index = manifest.value
        } else {
            let data = try await Self.fetch(base.appending(path: "manifest.json"), limit: Self.manifestLimit,
                                            ticket: ticket, transport: transport)
            index = try JSONDecoder().decode(Manifest.self, from: data)
            guard index.version == 1 else { throw InvalidPack.format }
            manifest = (base, .now + .seconds(86_400), index)
        }

        let entries = try ids.map { id in
            guard let entry = index.tiles[id], (1...Self.tileLimit).contains(entry.bytes),
                  entry.sha256.utf8.count == 64,
                  entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw InvalidPack.coverage
            }
            return (id, entry)
        }

        var points: [Int64: Coordinate] = [:]
        var ways: [Int64: OverpassStreets.RawTown.Way] = [:]
        var places: [TownPlace] = []
        var seenPlaces: Set<TownPlace> = []
        var buildings: [Int64: TownBuilding] = [:]
        let frame = WanderPlane(origin: area.center)
        let reach = area.downloadStreetRadius
        var nextCache: [String: Data] = [:]
        var cacheBytes = 0
        let transport = self.transport
        for start in stride(from: 0, to: entries.count, by: 4) {
            let batch = entries[start..<min(start + 4, entries.count)]
            let compressed = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                var result: [Int: Data] = [:]
                for position in batch.indices {
                    let (id, entry) = batch[position]
                    if let data = cachedTiles[entry.sha256], data.count == entry.bytes {
                        result[position] = data
                    } else {
                        group.addTask {
                            let url = base.appending(path: "tiles/\(id)/\(entry.sha256).json.gz")
                            let data = try await Self.fetch(url, limit: entry.bytes, ticket: ticket, transport: transport)
                            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                            guard data.count == entry.bytes, hash == entry.sha256 else { throw InvalidPack.checksum }
                            return (position, data)
                        }
                    }
                }
                for try await (position, data) in group { result[position] = data }
                return result
            }

            for position in batch.indices {
                try Self.check(ticket)
                let entry = batch[position].1
                guard let data = compressed[position] else { throw InvalidPack.response }
                let tile = try JSONDecoder().decode(Tile.self, from: Self.unzip(data, ticket: ticket))
                guard tile.version == 1 else { throw InvalidPack.format }
                if nextCache[entry.sha256] == nil, cacheBytes + data.count <= Self.tileLimit {
                    nextCache[entry.sha256] = data
                    cacheBytes += data.count
                }
                for (id, point) in tile.town.points where points[id] == nil
                    && point.isValid && MovementGeodesy.distance(from: area.center, to: point) <= area.downloadStreetRadius {
                    points[id] = point
                }
                for way in tile.town.ways where ways[way.id] == nil {
                    if zip(way.nodes, way.nodes.dropFirst()).contains(where: { points[$0] != nil && points[$1] != nil }) {
                        ways[way.id] = way
                    }
                }
                for place in tile.town.places where area.contains(place.coordinate) && seenPlaces.insert(place).inserted {
                    places.append(place)
                }
                for building in tile.town.buildings where buildings[building.id] == nil {
                    guard building.outline.count >= 3, building.outline.allSatisfy(\.isValid) else { continue }
                    let outline = building.outline.map(frame.point)
                    // Keep enclosing footprints even when every vertex lies outside the area.
                    if !outline.allSatisfy({ $0.x < -reach }), !outline.allSatisfy({ $0.x > reach }),
                       !outline.allSatisfy({ $0.y < -reach }), !outline.allSatisfy({ $0.y > reach }) {
                        buildings[building.id] = building
                    }
                }
                await progress(Double(position + 1) / Double(entries.count + 1))
            }
        }
        try Self.check(ticket)
        cachedTiles = nextCache
        return .init(points: points, ways: ways.values.sorted { $0.id < $1.id }, places: places,
                     buildings: buildings.values.sorted { $0.id < $1.id }, osmTimestamp: index.osmTimestamp)
    }

    private static func check(_ ticket: RoutePlanningConsent.Ticket) throws {
        try Task.checkCancellation()
        guard ticket.check() else { throw CancellationError() }
    }

    private static func fetch(_ url: URL, limit: Int, ticket: RoutePlanningConsent.Ticket,
                              transport: Transport) async throws -> Data {
        try check(ticket)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        let (data, response) = try await transport(request, ticket, limit)
        try check(ticket)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InvalidPack.response }
        guard data.count <= limit else { throw InvalidPack.size }
        return data
    }

    static func tileIDs(in box: OverpassStreets.Box) -> [String] {
        let south = min(899, Int(floor(box.south * 10)))
        let north = min(899, Int(floor(box.north * 10)))
        let west = Int(floor(box.west * 10))
        let east = min(west + 3_599, Int(floor(box.east * 10)))
        func label(_ index: Int, positive: String, negative: String) -> String {
            let magnitude = abs(index)
            return "\(index < 0 ? negative : positive)\(magnitude / 10).\(magnitude % 10)"
        }
        return (south...north).flatMap { lat in
            (west...east).map { lon in
                let wrapped = ((lon + 1800) % 3600 + 3600) % 3600 - 1800
                return "\(label(lat, positive: "n", negative: "s"))_\(label(wrapped, positive: "e", negative: "w"))"
            }
        }
    }

    private static func unzip(_ data: Data, ticket: RoutePlanningConsent.Ticket) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw InvalidPack.format
        }
        defer { inflateEnd(&stream) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            while true {
                try check(ticket)
                let status = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = UInt32(output.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let count = buffer.count - Int(stream.avail_out)
                guard result.count + count <= tileLimit else { throw InvalidPack.size }
                result.append(contentsOf: buffer.prefix(count))
                if status == Z_STREAM_END, stream.avail_in == 0 { return }
                guard status == Z_OK else { throw InvalidPack.format }
            }
        }
        return result
    }
}
