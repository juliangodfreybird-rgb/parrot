import CryptoKit
import Foundation
import Testing
@testable import ParrotPhone

@Suite struct DDIDownloaderTests {
    private static let files = [
        DDIDownloader.imageName, DDIDownloader.trustCacheName, DDIDownloader.manifestName
    ]

    private let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { parent.appending(path: "DDI") }
    private var staging: URL { parent.appending(path: "DDI-Staging") }

    @Test func skipsValidLocalFiles() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let downloader = DDIDownloader(directory: directory, stagingDirectory: staging) { _, _, _ in
            Issue.record("Valid cached files should skip the transfer")
        }

        try await downloader.download { _ in Issue.record("A cache hit should skip progress") }
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.imageName)) == Data([1]))
    }

    @Test(arguments: [Data(), Data("invalid plist".utf8), try! DDIDownloaderTests.manifest(image: Data([1]))])
    func failedValidationKeepsOldCache(_ invalidManifest: Data) async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let downloader = DDIDownloader(directory: directory, stagingDirectory: staging) { _, destination, _ in
            let contents = destination.lastPathComponent == DDIDownloader.manifestName ? invalidManifest : Data([2])
            try contents.write(to: destination)
        }

        await #expect(throws: DDIDownloader.Failure.download) {
            try await downloader.download(force: true) { _ in }
        }
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.imageName)) == Data([1]))
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.manifestName)) == Self.manifest(image: Data([1])))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["DDI"])
    }

    @Test(arguments: [false, true])
    func installsCompleteSetAfterStaging(replacing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        if replacing { try seedCache() }
        let cache = directory
        let downloader = DDIDownloader(directory: cache, stagingDirectory: staging) { source, destination, _ in
            #expect(source.host == "raw.githubusercontent.com")
            #expect(destination.deletingLastPathComponent() != cache)
            if replacing {
                #expect(try Data(contentsOf: cache.appending(path: DDIDownloader.imageName)) == Data([1]))
                #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == Self.files.sorted())
            } else {
                #expect(!FileManager.default.fileExists(atPath: cache.path))
            }
            try Self.seedFile(destination, image: Data([2]))
        }

        try await downloader.download(force: replacing) { _ in }
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == Self.files.sorted())
        #expect(try Data(contentsOf: cache.appending(path: DDIDownloader.imageName)) == Data([2]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["DDI"])
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try await downloader.delete()
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        try await downloader.delete()
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func reportsProgressThroughInstallation() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        let cache = directory
        let downloader = DDIDownloader(directory: cache, stagingDirectory: staging) { _, destination, progress in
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

    @Test(arguments: [DDIDownloader.imageName, DDIDownloader.trustCacheName])
    func corruptCachedFileTriggersRedownload(_ name: String) async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        try Data([9]).write(to: directory.appending(path: name))
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stale = staging.appending(path: "leftover")
        try Data([1]).write(to: stale)

        let downloader = DDIDownloader(directory: directory, stagingDirectory: staging) { _, destination, _ in
            #expect(!FileManager.default.fileExists(atPath: stale.path))
            try Self.seedFile(destination, image: Data([2]))
        }
        try await downloader.download { _ in }
        #expect(try Data(contentsOf: directory.appending(path: name)) == Data([2]))
    }

    @Test func acceptsManifestWithoutTrustCacheEntry() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let manifest = try Self.manifest(image: Data([1]), includeTrustCache: false)
        try manifest.write(to: directory.appending(path: DDIDownloader.manifestName))
        let downloader = DDIDownloader(directory: directory, stagingDirectory: staging) { _, _, _ in
            Issue.record("The manifest does not require a trust cache digest")
        }
        try await downloader.download { _ in }
    }

    @Test func mountFailureInvalidatesOnlyTheCacheUsedByThatAttempt() async throws {
        defer { try? FileManager.default.removeItem(at: parent) }
        try seedCache()
        let downloader = DDIDownloader(directory: directory, stagingDirectory: staging) { _, destination, _ in
            try Self.seedFile(destination, image: Data([2]))
        }

        let firstRevision = await downloader.cacheRevision
        await downloader.invalidateCache(afterMountUsing: firstRevision)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        try await downloader.download { _ in }
        await downloader.invalidateCache(afterMountUsing: firstRevision)
        #expect(try Data(contentsOf: directory.appending(path: DDIDownloader.imageName)) == Data([2]))
    }

    private static func manifest(image: Data, includeTrustCache: Bool = true) throws -> Data {
        let digest = Data(SHA384.hash(data: image))
        var components = ["PersonalizedDMG": ["Digest": digest]]
        if includeTrustCache { components["LoadableTrustCache"] = ["Digest": digest] }
        return try PropertyListSerialization.data(
            fromPropertyList: ["BuildIdentities": [["Manifest": components]]], format: .xml, options: 0
        )
    }

    private func seedCache() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.files {
            try Self.seedFile(directory.appending(path: name), image: Data([1]))
        }
    }

    private static func seedFile(_ file: URL, image: Data) throws {
        try (file.lastPathComponent == DDIDownloader.manifestName ? manifest(image: image) : image).write(to: file)
    }

    private actor ProgressValues {
        private(set) var values: [Double] = []
        func record(_ value: Double) { values.append(value) }
    }
}
