import Foundation
import Testing
@testable import ParrotPhone

@Suite struct DDIDownloaderTests {
    private static let manifest = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
    private static let files = [
        DDIDownloader.imageName, DDIDownloader.trustCacheName, DDIDownloader.manifestName
    ]

    private let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { parent.appending(path: "DDI") }

    @Test func skipsValidLocalFiles() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let downloader = DDIDownloader(directory: directory) { _, _, _ in
            Issue.record("Valid cached files should skip the transfer")
        }

        try await downloader.download { _ in Issue.record("A cache hit should skip progress") }
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.imageName)) == Data([1]))
    }

    @Test(arguments: [Data(), Data("invalid plist".utf8)])
    func failedValidationKeepsOldCache(_ invalidManifest: Data) async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let downloader = DDIDownloader(directory: directory) { _, destination, _ in
            let contents = destination.lastPathComponent == DDIDownloader.manifestName ? invalidManifest : Data([2])
            try contents.write(to: destination)
        }

        await #expect(throws: DDIDownloader.Failure.download) {
            try await downloader.download(force: true) { _ in }
        }
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.imageName)) == Data([1]))
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.manifestName)) == Self.manifest)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["DDI"])
    }

    @Test(arguments: [false, true])
    func installsCompleteSetAfterStaging(replacing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        if replacing { try seedCache() }
        let cache = directory
        let downloader = DDIDownloader(directory: cache) { source, destination, _ in
            #expect(source.host == "raw.githubusercontent.com")
            #expect(destination.deletingLastPathComponent() != cache)
            if replacing {
                #expect(try Data(contentsOf: cache.appending(path: DDIDownloader.imageName)) == Data([1]))
                #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == Self.files.sorted())
            } else {
                #expect(!FileManager.default.fileExists(atPath: cache.path))
            }
            let manifest = source.lastPathComponent == DDIDownloader.manifestName
            try (manifest ? Self.manifest : Data([2])).write(to: destination)
        }

        try await downloader.download(force: replacing) { _ in }
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == Self.files.sorted())
        #expect(try Data(contentsOf: cache.appending(path: DDIDownloader.imageName)) == Data([2]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["DDI"])
        try await downloader.delete()
        try await downloader.delete()
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func reportsProgressThroughInstallation() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        let cache = directory
        let downloader = DDIDownloader(directory: cache) { _, destination, progress in
            await progress(0.5)
            try Self.seedFile(destination, image: Data([1]))
        }
        let progress = ProgressValues()

        try await downloader.download { fraction in
            #expect(FileManager.default.fileExists(atPath: cache.path) == (fraction == 1))
            await progress.record(fraction)
        }

        let values = await progress.values
        #expect(values.first == 0)
        #expect(values.last == 1)
        #expect(values.contains { $0 > 0 && $0 < 1 })
        #expect(values == values.sorted())
    }

    private func seedCache() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.files {
            try Self.seedFile(directory.appending(path: name), image: Data([1]))
        }
    }

    private static func seedFile(_ file: URL, image: Data) throws {
        try (file.lastPathComponent == DDIDownloader.manifestName ? manifest : image).write(to: file)
    }

    private actor ProgressValues {
        private(set) var values: [Double] = []
        func record(_ value: Double) { values.append(value) }
    }
}
