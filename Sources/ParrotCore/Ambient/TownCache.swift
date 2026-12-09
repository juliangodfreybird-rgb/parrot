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
        // Earlier archives have neither the full departure margin nor filtered shop tags.
        fileprivate var formatVersion: Int? = nil

        func covers(_ area: StreetRequest) -> Bool {
            let offset = MovementGeodesy.distance(from: center, to: area.center)
            let stored = StreetRequest(center: center, radius: radius, mode: area.mode)
            let streetCoverage = formatVersion == nil ? stored.streetRadius : stored.downloadStreetRadius
            guard offset + area.radius <= radius, offset + area.streetRadius <= streetCoverage else { return false }
            guard let start = area.startPoint else { return true }
            let distance = MovementGeodesy.distance(from: center, to: start)
            return distance <= radius && distance + 150 <= streetCoverage
        }
    }

    public struct Match: Sendable {
        public let town: Town
        let graph: StreetGraph
    }

    private struct Header: Decodable { let town: Town }

    private struct Archive: Codable {
        var town: Town
        let data: OverpassStreets.RawTown
    }

    public typealias Progress = @Sendable (Double) async -> Void
    private let directory: URL
    private let source: OverpassStreets
    let mapPacks: MapPackSource?
    private var towns: [Town]?
    private var fetching = false
    private var refresh: (id: UUID, task: Task<Archive, any Error>)?
    private var nextRefreshAttempt: ContinuousClock.Instant?

    public init(source: OverpassStreets, mapPacks: MapPackSource? = nil,
                directory: URL = URL.applicationSupportDirectory.appending(path: "Parrot/Towns")) {
        self.source = source
        self.mapPacks = mapPacks
        self.directory = directory
    }

    public func list() -> [Town] {
        if let towns { return towns }
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = ParrotLog.optional(.wander, "List downloaded towns") {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } ?? []
        let found = urls.filter { $0.pathExtension == "town" }
            .compactMap(readHeader)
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
        let fallback = Self.defaultName(near: center)
        let request = StreetRequest(center: center, radius: radius, mode: .walk)
        guard !fetching else {
            throw ParrotError(code: "town_download_busy", message: "Another town download is in progress.")
        }
        let ticket = try downloadTicket()
        fetching = true
        defer { fetching = false }
        var archive = try await fetch(request, id: UUID(), name: name ?? fallback, progress: progress, ticket: ticket)
        try save(&archive, ticket: ticket)
        await progress(1)
        return archive.town
    }

    public func delete(_ town: Town) throws {
        do {
            try FileManager.default.removeItem(at: url(town.id))
            towns?.removeAll { $0.id == town.id }
            if refresh?.id == town.id { refresh?.task.cancel() }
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

    /// Search named places in existing Town and map-pack archives without fetching more data.
    public func assistantPlaces(matching query: String, near center: Coordinate,
                                radius: Double) -> [AssistantPlace] {
        guard center.isValid, radius.isFinite, radius > 0 else { return [] }
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return [] }
        var matches: [Coordinate: AssistantPlace] = [:]
        for town in list() where MovementGeodesy.distance(from: town.center, to: center) <= town.radius + radius {
            guard !Task.isCancelled else { return [] }
            guard let archive = read(url(town.id)) else { continue }
            for place in archive.data.places {
                guard let name = place.name, !name.isEmpty, place.coordinate.isValid,
                      matches[place.coordinate] == nil,
                      MovementGeodesy.distance(from: place.coordinate, to: center) <= radius else { continue }
                let searchable = "\(name) \(place.kind.rawValue)"
                guard terms.allSatisfy({ searchable.localizedStandardContains(String($0)) }) else { continue }
                matches[place.coordinate] = AssistantPlace(name: name, coordinate: place.coordinate,
                                                            openingHours: place.openingHours)
            }
        }
        return Array(matches.values.sorted {
            MovementGeodesy.distance(from: $0.coordinate, to: center)
                < MovementGeodesy.distance(from: $1.coordinate, to: center)
        }.prefix(8))
    }

    /// Returns a mapped building that contains the verified address, with real corners in order.
    public func assistantHouseOutline(at coordinate: Coordinate) -> [Coordinate] {
        guard coordinate.isValid else { return [] }
        let plane = AmbientPlane(origin: coordinate)
        for town in list() where MovementGeodesy.distance(from: town.center, to: coordinate) <= town.radius {
            guard !Task.isCancelled else { return [] }
            guard let archive = read(url(town.id)) else { continue }
            var best: (corners: [Coordinate], area: Double)?
            for building in archive.data.buildings {
                var corners = building.outline
                if corners.count > 1, corners.first == corners.last { corners.removeLast() }
                guard (3...64).contains(corners.count), corners.allSatisfy(\.isValid) else { continue }
                let polygon = AmbientPolygon(corners.map(plane.local))
                if polygon.area < (best?.area ?? .infinity), polygon.contains(.zero) {
                    best = (corners, polygon.area)
                }
            }
            if let best { return best.corners }
        }
        return []
    }

    func lookup(for area: StreetRequest) -> Match? {
        guard area.center.isValid, WanderArea.radiusRange.contains(area.radius), area.mode != .drive,
              area.startPoint?.isValid != false else { return nil }
        for town in covering(area) {
            if let archive = read(url(town.id)), archive.town.covers(area),
               let graph = archive.data.graph(in: area, excludingLegacyShops: archive.town.formatVersion == nil) {
                ParrotLog.write(.wander, "Using downloaded town id=\(town.id) edges=\(graph.edges.count)")
                return Match(town: archive.town, graph: graph)
            }
        }
        ParrotLog.write(.wander, "No usable downloaded town covers Wander", level: .debug)
        return nil
    }

    func lookupPacks(for area: StreetRequest, ticket: RoutePlanningConsent.Ticket) async -> StreetGraph? {
        guard let mapPacks, !fetching, ticket.check(), !Task.isCancelled,
              area.center.isValid, WanderArea.radiusRange.contains(area.radius), area.mode != .drive else { return nil }
        var radius = area.radius
        if let start = area.startPoint {
            guard start.isValid else { return nil }
            let distance = MovementGeodesy.distance(from: area.center, to: start)
            guard distance <= radius + 805 else { return nil }
            radius = max(radius, distance)
        }
        let coverage = StreetRequest(center: area.center, radius: radius, mode: area.mode)
        fetching = true
        defer { fetching = false }
        guard let result = await mapPacks.download(coverage, ticket: ticket),
              let graph = result.graph(in: area), Self.canStart(area, on: graph),
              ticket.check(), !Task.isCancelled else { return nil }
        var archive = makeArchive(result, for: coverage, id: UUID(), name: Self.defaultName(near: area.center),
                                  version: 2)
        // A disk failure still allows the current session to use the verified graph.
        try? save(&archive, ticket: ticket)
        return ticket.check() && !Task.isCancelled ? graph : nil
    }

    private static func canStart(_ request: StreetRequest, on graph: StreetGraph) -> Bool {
        let graph = graph.addingInteriorJunctions(in: request)
        let interior = Set(graph.nodes.indices.filter {
            !graph.adjacent[$0].isEmpty && request.contains(graph.nodes[$0])
        })
        guard !interior.isEmpty else { return false }
        guard let start = request.startPoint else { return true }
        var rejected = Set<Int>()
        for snap in graph.snaps(near: start, within: 150) where !rejected.contains(snap.node) {
            let component = graph.reachableNodes(from: snap.node)
            if !interior.isDisjoint(with: component) { return true }
            rejected.formUnion(component)
        }
        return false
    }

    func refreshIfStale(_ town: Town, now: Date = .now) async {
        guard !fetching, !Task.isCancelled,
              nextRefreshAttempt.map({ $0 <= .now }) != false,
              now.timeIntervalSince(town.downloadedAt) > 30 * 86_400,
              list().contains(where: { $0.id == town.id && $0.downloadedAt == town.downloadedAt }),
              let ticket = source.downloadTicket() else { return }
        fetching = true
        let request = StreetRequest(center: town.center, radius: town.radius, mode: .walk)
        let task = Task {
            ParrotLog.write(.wander, "Refreshing downloaded town id=\(town.id)")
            return try await fetch(request, id: town.id, name: town.name, progress: { _ in }, ticket: ticket)
        }
        refresh = (town.id, task)
        defer {
            refresh = nil
            fetching = false
        }
        do {
            var archive = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard readHeader(url(town.id))?.downloadedAt == town.downloadedAt else { return }
            try save(&archive, ticket: ticket)
        } catch {
            if !task.isCancelled && !Task.isCancelled && ticket.check() {
                nextRefreshAttempt = .now + .seconds(300)
            }
            ParrotLog.failure(.wander, "Refresh downloaded town", error)
        }
    }

    private func covering(_ area: StreetRequest) -> [Town] {
        list().filter { $0.covers(area) }
    }

    private func downloadTicket() throws -> RoutePlanningConsent.Ticket {
        guard let ticket = source.downloadTicket() else {
            throw ParrotLog.recorded(.network, code: "town_download_consent", message: "Turn on Use real roads to download a town.")
        }
        return ticket
    }

    private func fetch(_ request: StreetRequest, id: UUID, name: String,
                       progress: @escaping Progress, ticket: RoutePlanningConsent.Ticket) async throws -> Archive {
        ParrotLog.write(.network, "Town download started id=\(id) radiusMeters=\(request.radius)")
        await progress(0)
        let bike = StreetRequest(center: request.center, radius: request.radius, mode: .bike)
        if let pack = await mapPacks?.download(request, ticket: ticket, progress: progress),
           pack.graph(in: request) != nil || pack.graph(in: bike) != nil {
            return makeArchive(pack, for: request, id: id, name: name, version: 2)
        }
        try Task.checkCancellation()
        guard ticket.check() else { throw CancellationError() }
        if let result = await source.download(request, progress: progress, ticket: ticket),
           result.graph(in: request) != nil || result.graph(in: bike) != nil {
            return makeArchive(result, for: request, id: id, name: name, version: 1)
        }
        try Task.checkCancellation()
        throw ParrotLog.recorded(.network, code: "town_download_failed", message: "Couldn’t download streets for this town.")
    }

    private static func defaultName(near center: Coordinate) -> String {
        "Town near \(center.latitude.formatted(.number.precision(.fractionLength(3)))), \(center.longitude.formatted(.number.precision(.fractionLength(3))))"
    }

    private func makeArchive(_ result: OverpassStreets.RawTown, for request: StreetRequest,
                             id: UUID, name: String, version: Int) -> Archive {
        Archive(town: Town(id: id, name: name, center: request.center, radius: request.radius, bytes: 0,
                           downloadedAt: .now, osmTimestamp: result.osmTimestamp, formatVersion: version), data: result)
    }

    private func url(_ id: UUID) -> URL { directory.appending(path: "\(id).town") }

    private func readHeader(_ url: URL) -> Town? {
        ParrotLog.optional(.wander, "Read downloaded town metadata") {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let header = try PropertyListDecoder().decode(Header.self, from: data)
            return validated(header.town, at: url, bytes: data.count)
        }
    }

    private func read(_ url: URL) -> Archive? {
        ParrotLog.optional(.wander, "Read downloaded town") {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            var archive = try PropertyListDecoder().decode(Archive.self, from: data)
            guard let town = validated(archive.town, at: url, bytes: data.count) else { return nil }
            archive.town = town
            return archive
        }
    }

    private func validated(_ town: Town, at url: URL, bytes: Int) -> Town? {
        guard url.lastPathComponent == "\(town.id).town",
              town.center.isValid, (50...(town.formatVersion == 2 ? 10_805 : 3_002)).contains(town.radius),
              town.formatVersion == nil || town.formatVersion == 1 || town.formatVersion == 2 else { return nil }
        var town = town
        town.bytes = Int64(bytes)
        return town
    }

    private func save(_ archive: inout Archive, ticket: RoutePlanningConsent.Ticket) throws {
        var updated = list()
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            // The on-disk byte count is derived on read.
            let data = try encoder.encode(archive)
            try Task.checkCancellation()
            guard ticket.check() else { throw CancellationError() }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            var cacheDirectory = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try cacheDirectory.setResourceValues(values)
            #endif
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
