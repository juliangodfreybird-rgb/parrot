import Foundation
import ParrotCore

struct Place: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var coordinate: Coordinate
    var created = Date()
}

@Observable @MainActor
final class PlacesStore {
    private struct SavedPlaces: Codable {
        var favorites: [Place] = []
        var recents: [Place] = []
    }

    private var saved = SavedPlaces()
    private let file: URL
    private(set) var loadError: ParrotError?

    var favorites: [Place] { saved.favorites }
    var recents: [Place] { saved.recents }

    init(file: URL = URL.applicationSupportDirectory
        .appending(path: "Parrot", directoryHint: .isDirectory)
        .appending(path: "places.json")) {
        self.file = file
        do {
            saved = try JSONDecoder().decode(SavedPlaces.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            ParrotLog.failure(.settings, "PlacesStore.init", error)
            // Parrot has not saved any places yet.
        } catch {
            ParrotLog.failure(.settings, "PlacesStore.init", error)
            loadError = ParrotError(code: "places_read", message: "Parrot couldn’t open your saved places.")
        }
    }

    func addFavorite(name: String, coordinate: Coordinate) throws(ParrotError) {
        var updated = saved
        updated.favorites.append(Place(name: name, coordinate: coordinate))
        try save(updated)
    }

    func renameFavorite(_ id: UUID, to name: String) throws(ParrotError) {
        guard let index = saved.favorites.firstIndex(where: { $0.id == id }) else { return }
        var updated = saved
        updated.favorites[index].name = name
        try save(updated)
    }

    func deleteFavorite(_ id: UUID) throws(ParrotError) {
        var updated = saved
        updated.favorites.removeAll { $0.id == id }
        try save(updated)
    }

    func recordTeleport(name: String, coordinate: Coordinate) throws(ParrotError) {
        var updated = saved
        updated.recents.insert(Place(name: name, coordinate: coordinate), at: 0)
        updated.recents = Array(updated.recents.prefix(10))
        try save(updated)
    }

    private func save(_ updated: SavedPlaces) throws(ParrotError) {
        if let loadError { throw loadError }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            saved = updated
        } catch {
            ParrotLog.failure(.settings, "PlacesStore.save", error)
            throw ParrotLog.recorded(.settings, code: "places_write", message: "Parrot couldn’t save that change. Please try again.")
        }
    }
}
