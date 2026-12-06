import Foundation
@testable import ParrotCore
import Testing
@testable import ParrotAppModel

private struct FakeGPX: GPXCoding {
    var contents: GPXContents
    func parse(_ data: Data) throws(GPXError) -> GPXContents { contents }
    func export(name: String, points: [Coordinate], times: [Date]?) -> Data { Data(name.utf8) }
    func simplifyForRouting(_ points: [Coordinate], maxWaypoints: Int) -> [Coordinate] {
        Array(points.prefix(maxWaypoints))
    }
}

@MainActor
@Suite struct LibraryModelTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "ParrotLibrary-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "library.json")
    }

    private func gpx(_ contents: GPXContents = GPXContents(tracks: [], waypoints: [])) -> FakeGPX {
        FakeGPX(contents: contents)
    }

    private func line(_ count: Int) -> [Coordinate] {
        (0..<count).map { Coordinate(latitude: 10 + Double($0) * 0.001, longitude: 20) }
    }

    private let route = SavedItem.Content.route(mode: .bike, waypoints: [
        Coordinate(latitude: 1, longitude: 2), Coordinate(latitude: 3, longitude: 4)])

    @Test func persistsAndSortsNewestFirst() {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = LibraryModel(file: file, gpx: gpx())
        library.add(name: "Old", content: route, createdAt: Date(timeIntervalSince1970: 100))
        library.add(name: "New", content: .house(HouseArea(outline: line(3), bedroom: nil, activityLevel: 4)),
                    createdAt: Date(timeIntervalSince1970: 200))
        #expect(library.items.map(\.name) == ["New", "Old"])

        let reloaded = LibraryModel(file: file, gpx: gpx())
        #expect(reloaded.items == library.items)
        #expect(reloaded.routes.count == 1 && reloaded.houses.count == 1 && reloaded.wanders.isEmpty)
    }

    @Test func decodeSkipsBadEntries() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let good = LibraryModel(file: file, gpx: gpx())
        good.add(name: "Good", content: route)
        var array = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any])
        array.insert(["nonsense": 1], at: 0)
        array.append("junk")
        try JSONSerialization.data(withJSONObject: array).write(to: file)
        #expect(LibraryModel(file: file, gpx: gpx()).items.map(\.name) == ["Good"])

        try Data("not json".utf8).write(to: file)
        #expect(LibraryModel(file: file, gpx: gpx()).items.isEmpty)
    }

    @Test func capsAtFiveHundredKeepingNewest() {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = LibraryModel(file: file, gpx: gpx())
        for i in 0..<(LibraryModel.maxItems + 3) {
            library.add(name: "Item \(i)", content: route, createdAt: Date(timeIntervalSince1970: Double(i)))
        }
        #expect(library.items.count == LibraryModel.maxItems)
        #expect(library.items.first?.name == "Item \(LibraryModel.maxItems + 2)")
        #expect(!library.items.contains { $0.name == "Item 0" })
    }

    @Test func renameAndDelete() {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = LibraryModel(file: file, gpx: gpx())
        let item = library.add(name: "A", content: route)
        library.rename(item.id, to: "  B  ")
        #expect(library.items.first?.name == "B")
        library.rename(item.id, to: "   ")
        #expect(library.items.first?.name == "B")
        library.delete(item.id)
        #expect(library.items.isEmpty)
        #expect(LibraryModel(file: file, gpx: gpx()).items.isEmpty)
    }

    @Test func importPicksFirstTrackAndSimplifies() throws {
        let long = line(100)
        let contents = GPXContents(
            tracks: [.init(name: "Big", points: long), .init(name: "Other", points: line(5))],
            waypoints: [.init(name: "W", coordinate: Coordinate(latitude: 1, longitude: 1))])
        let library = LibraryModel(file: tempFile(), gpx: gpx(contents))
        let result = try library.routeImport(from: Data())
        #expect(result.name == "Big")
        #expect(result.points.count == 25)
        #expect(result.notice == "Simplified to 25 points so Parrot can follow real roads.")
    }

    @Test func staticImportRunsOffTheMainActorAndMatchesTheInstanceResult() async throws {
        let coding = gpx(GPXContents(tracks: [.init(name: "Big", points: line(100))], waypoints: []))
        let viaInstance = try LibraryModel(file: tempFile(), gpx: coding).routeImport(from: Data())
        let detached = try await Task.detached { try LibraryModel.routeImport(gpx: coding, from: Data()) }.value
        #expect(detached == viaInstance)
    }

    @Test func importUsesWaypointsWhenNoTracksAndRejectsTooFew() throws {
        let wpts = line(3).map { GPXContents.Waypoint(name: nil, coordinate: $0) }
        let library = LibraryModel(file: tempFile(), gpx: gpx(GPXContents(tracks: [], waypoints: wpts)))
        let result = try library.routeImport(from: Data())
        #expect(result.points == line(3))
        #expect(result.notice == nil)

        let empty = LibraryModel(file: tempFile(), gpx: gpx())
        #expect(throws: GPXError.self) { try empty.routeImport(from: Data()) }
    }

    @Test func damagedFileIsMovedAsideNotOverwritten() throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let library = LibraryModel(file: file, gpx: gpx())
        #expect(library.items.isEmpty)
        #expect(library.lastError == LibraryModel.damagedMessage)
        var names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.count == 1 && names[0].hasPrefix("library.json.corrupt-"))
        #expect(try String(contentsOf: dir.appending(path: names[0]), encoding: .utf8) == "not json")
        // A second damaged file never overwrites the first backup.
        try Data("again".utf8).write(to: file)
        _ = LibraryModel(file: file, gpx: gpx())
        names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.count == 2)
        // New list works.
        library.add(name: "A", content: route)
        #expect(LibraryModel(file: file, gpx: gpx()).items.count == 1)
    }

    @Test func missingFileIsNotAnError() {
        let library = LibraryModel(file: tempFile(), gpx: gpx())
        #expect(library.items.isEmpty && library.lastError == nil)
    }
}
