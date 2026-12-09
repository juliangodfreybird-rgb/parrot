import Foundation

public actor TownCache {
    public struct Town: Identifiable, Codable, Sendable {
        public let id: UUID
        public let name: String
        public let center: Coordinate
        public let radius: Double
        public internal(set) var bytes: Int64
        public let downloadedAt: Date
        public let osmTimestamp: String?

        func covers(_ area: StreetRequest) -> Bool {
            MovementGeodesy.distance(from: center, to: area.center) + area.radius <= radius
                && (area.startPoint.map { MovementGeodesy.distance(from: center, to: $0) <= radius } ?? true)
        }
    }

    public struct Match: Sendable {
        public let town: Town
        let graph: StreetGraph
    }

    private struct Archive: Codable {
        var town: Town
        let data: OverpassStreets.RawTown
    }

    public typealias Progress = @Sendable (Double) async -> Void
    private let directory: URL
    private let source: OverpassStreets
    private var towns: [Town]?
    private var refreshing: Set<UUID> = []

    public init(source: OverpassStreets,
                directory: URL = URL.applicationSupportDirectory.appending(path: "Parrot/Towns")) {
        self.source = source
        self.directory = directory
    }

    public func list() -> [Town] {
        if let towns { return towns }
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = ParrotLog.optional(.wander, "List downloaded towns") {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } ?? []
        let found = urls.filter { $0.pathExtension == "town" }
            .compactMap { read($0)?.town }
            .sorted { $0.downloadedAt > $1.downloadedAt }
        towns = found
        return found
    }

    @discardableResult
    public func download(area: WanderArea, name: String? = nil,
                         progress: @escaping Progress = { _ in }) async throws -> Town {
        guard case .town = area.style, area.center.isValid, area.radiusMeters.isFinite,
              (50...3_000).contains(area.radiusMeters), area.startPoint?.isValid != false else {
            throw ParrotLog.recorded(.wander, code: "town_download_area", message: "Choose a Town area up to 3 km in radius.")
        }
        let center = Coordinate(latitude: (area.center.latitude * 100_000).rounded() / 100_000,
                                longitude: (area.center.longitude * 100_000).rounded() / 100_000)
        let offset = MovementGeodesy.distance(from: center, to: area.center)
        let startDistance = area.startPoint.map { MovementGeodesy.distance(from: center, to: $0) } ?? 0
        // Keep the selected circle covered after rounding, including an explicit start.
        let radius = max(area.radiusMeters + offset, startDistance).rounded(.up)
        guard radius <= 3_002 else {
            throw ParrotLog.recorded(.wander, code: "town_download_start", message: "Choose a starting point within the 3 km download area.")
        }
        let fallback = "Town near \(center.latitude.formatted(.number.precision(.fractionLength(3)))), \(center.longitude.formatted(.number.precision(.fractionLength(3))))"
        let request = StreetRequest(center: center, radius: radius, mode: .walk)
        var archive = try await fetch(request, id: UUID(), name: name ?? fallback, progress: progress)
        try save(&archive)
        await progress(1)
        return archive.town
    }

    public func delete(_ town: Town) throws {
        do {
            try FileManager.default.removeItem(at: url(town.id))
            towns?.removeAll { $0.id == town.id }
            ParrotLog.write(.wander, "Deleted downloaded town id=\(town.id)")
        } catch {
            ParrotLog.failure(.wander, "Delete downloaded town", error)
            throw error
        }
    }

    public func lookup(for area: WanderArea) -> Match? {
        guard case .town = area.style, area.mode != .drive else { return nil }
        return lookup(for: StreetRequest(center: area.center, radius: area.radiusMeters, mode: area.mode,
                                         startPoint: area.startPoint))
    }

    func lookup(for area: StreetRequest) -> Match? {
        guard area.center.isValid, WanderArea.radiusRange.contains(area.radius), area.mode != .drive,
              area.startPoint?.isValid != false else { return nil }
        for town in covering(area) {
            if let archive = read(url(town.id)), let graph = archive.data.graph(in: area) {
                ParrotLog.write(.wander, "Using downloaded town id=\(town.id) edges=\(graph.edges.count)")
                return Match(town: archive.town, graph: graph)
            }
        }
        ParrotLog.write(.wander, "No usable downloaded town covers Wander", level: .debug)
        return nil
    }

    func refreshIfStale(_ town: Town, now: Date = .now) async {
        guard now.timeIntervalSince(town.downloadedAt) > 30 * 86_400,
              list().contains(where: { $0.id == town.id && $0.downloadedAt == town.downloadedAt }),
              refreshing.insert(town.id).inserted else { return }
        defer { refreshing.remove(town.id) }
        let request = StreetRequest(center: town.center, radius: town.radius, mode: .walk)
        do {
            ParrotLog.write(.wander, "Refreshing downloaded town id=\(town.id)")
            var archive = try await fetch(request, id: town.id, name: town.name, progress: { _ in })
            guard list().contains(where: { $0.id == town.id && $0.downloadedAt == town.downloadedAt }) else { return }
            try save(&archive)
        } catch {
            ParrotLog.failure(.wander, "Refresh downloaded town", error)
        }
    }

    private func covering(_ area: StreetRequest) -> [Town] {
        list().filter { $0.covers(area) }
    }

    private func fetch(_ request: StreetRequest, id: UUID, name: String,
                       progress: @escaping Progress) async throws -> Archive {
        guard let download = source.downloadLookup() else {
            throw ParrotLog.recorded(.network, code: "town_download_consent", message: "Turn on Use real roads to download a town.")
        }
        ParrotLog.write(.network, "Town download started id=\(id) radiusMeters=\(request.radius)")
        await progress(0)
        let result = await download(request, progress)
        try Task.checkCancellation()
        guard let result, result.graph(in: request) != nil
                || result.graph(in: StreetRequest(center: request.center, radius: request.radius, mode: .bike)) != nil else {
            throw ParrotLog.recorded(.network, code: "town_download_failed", message: "Couldn’t download streets for this town.")
        }
        return Archive(town: Town(id: id, name: name, center: request.center, radius: request.radius,
                                  bytes: 0, downloadedAt: .now, osmTimestamp: result.osmTimestamp), data: result)
    }

    private func url(_ id: UUID) -> URL { directory.appending(path: "\(id).town") }

    private func read(_ url: URL) -> Archive? {
        ParrotLog.optional(.wander, "Read downloaded town") {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            var archive = try PropertyListDecoder().decode(Archive.self, from: data)
            archive.town.bytes = Int64(data.count)
            return archive
        }
    }

    private func save(_ archive: inout Archive) throws {
        var updated = list()
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            var data = try encoder.encode(archive)
            // Updating the embedded byte count can change its encoded width.
            for _ in 0..<3 where archive.town.bytes != data.count {
                archive.town.bytes = Int64(data.count)
                data = try encoder.encode(archive)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url(archive.town.id), options: .atomic)
            archive.town.bytes = Int64(data.count)
            updated.removeAll { $0.id == archive.town.id }
            towns = [archive.town] + updated
            ParrotLog.write(.wander, "Saved downloaded town id=\(archive.town.id) bytes=\(data.count)")
        } catch {
            ParrotLog.failure(.wander, "Save downloaded town", error)
            throw error
        }
    }
}
