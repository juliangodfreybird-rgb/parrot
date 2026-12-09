import Foundation
import Observation
import ParrotCore

/// The user's saved Route / Wander / House setups, stored as JSON.
@Observable @MainActor
final class LibraryModel {
    static let maxItems = 500
    nonisolated static let maxRoutePoints = 25
    nonisolated static let simplifiedNotice = "Simplified to 25 points so Parrot can follow real roads."

    static var defaultFile: URL {
        URL.applicationSupportDirectory
            .appending(path: "Parrot", directoryHint: .isDirectory)
            .appending(path: "library.json")
    }

    /// What reading a GPX file produced for the Route tab.
    struct RouteImport: Equatable {
        var name: String?
        var points: [Coordinate]
        var notice: String?
    }

    private(set) var items: [SavedItem] = []
    private(set) var lastError: String?
    let gpx: any GPXCoding
    private let file: URL

    init(file: URL = LibraryModel.defaultFile, gpx: any GPXCoding) {
        self.file = file
        self.gpx = gpx
        let result = Self.load(file)
        items = result.items
        lastError = result.error
    }

    static let damagedMessage = "Your saved items file was damaged; a backup was kept and a new list started."

    /// Set by `AppModel`: false while loading a saved item would be unsafe.
    var canLoad: () -> Bool = { true }
    /// Why the last attempt to load a saved item didn't (fully) happen; shown beside the list.
    private(set) var loadMessage: String?
    func reportLoad(_ message: String?) { loadMessage = message }

    var routes: [SavedItem] { items.filter { if case .route = $0.content { true } else { false } } }
    var wanders: [SavedItem] { items.filter { if case .wander = $0.content { true } else { false } } }
    var houses: [SavedItem] { items.filter { if case .house = $0.content { true } else { false } } }

    @discardableResult
    func add(name: String, content: SavedItem.Content, createdAt: Date = Date()) -> SavedItem {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = SavedItem(name: trimmed.isEmpty ? "Untitled" : trimmed, createdAt: createdAt, content: content)
        var updated = items
        updated.append(item)
        updated = Self.normalized(updated)
        commit(updated)
        return item
    }

    func rename(_ id: SavedItem.ID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = items.firstIndex(where: { $0.id == id }) else { return }
        var updated = items
        updated[index].name = trimmed
        commit(updated)
    }

    func delete(_ id: SavedItem.ID) {
        commit(items.filter { $0.id != id })
    }

    // MARK: GPX

    /// Picks the first track (or route); with no tracks, uses the waypoints in order.
    func routeImport(from data: Data) throws(GPXError) -> RouteImport {
        try Self.routeImport(gpx: gpx, from: data)
    }

    /// Pure and `nonisolated`, so large files can be parsed and simplified off the main actor.
    nonisolated static func routeImport(gpx: any GPXCoding, from data: Data) throws(GPXError) -> RouteImport {
        let contents = try gpx.parse(data)
        let track = contents.tracks.first { $0.points.contains(where: \.isValid) }
        var points = (track?.points ?? contents.waypoints.map(\.coordinate)).filter(\.isValid)
        let name = track?.name
        guard points.count >= 2 else {
            throw .invalid(message: "That GPX file needs at least two points to make a route.")
        }
        var notice: String?
        if points.count > maxRoutePoints {
            points = gpx.simplifyForRouting(points, maxWaypoints: maxRoutePoints)
            notice = simplifiedNotice
        }
        return RouteImport(name: name, points: points, notice: notice)
    }

    func exportGPX(name: String, points: [Coordinate]) -> Data {
        gpx.export(name: name, points: points, times: nil)
    }

    // MARK: Storage

    private func commit(_ updated: [SavedItem]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(updated).write(to: file, options: .atomic)
            items = updated
            lastError = nil
        } catch {
            ParrotLog.failure(.settings, "LibraryModel.commit", error)
            lastError = "Parrot couldn’t save your library. Please try again."
        }
    }

    private static func normalized(_ items: [SavedItem]) -> [SavedItem] {
        Array(items.sorted { $0.createdAt > $1.createdAt }.prefix(maxItems))
    }

    /// Skips entries that can't be read instead of losing the whole library. A file that can't
    /// be read at all is moved aside (never overwritten) and a new list is started.
    private static func load(_ file: URL) -> (items: [SavedItem], error: String?) {
        guard FileManager.default.fileExists(atPath: file.path) else { return ([], nil) }
        struct Lossy: Decodable {
            let item: SavedItem?
            init(from decoder: any Decoder) throws {
                item = ParrotLog.optional(.settings, "LibraryModel.init", operation: { try SavedItem(from: decoder) })
            }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = ParrotLog.optional(.settings, "LibraryModel.load", operation: { try Data(contentsOf: file) }), let entries = ParrotLog.optional(.settings, "LibraryModel.load", operation: { try decoder.decode([Lossy].self, from: data) }) {
            return (normalized(entries.compactMap(\.item)), nil)
        }
        moveAside(file)
        return ([], damagedMessage)
    }

    private static func moveAside(_ file: URL) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = file.lastPathComponent + ".corrupt-" + formatter.string(from: Date())
        let directory = file.deletingLastPathComponent()
        var target = directory.appending(path: base)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = directory.appending(path: "\(base)-\(n)")
            n += 1
        }
        ParrotLog.optional(.settings, "LibraryModel.moveAside", operation: { try FileManager.default.moveItem(at: file, to: target) })
    }
}
