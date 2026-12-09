import ParrotCore
import CryptoKit
import Darwin
import Foundation

actor DDIDownloader {
    typealias Progress = @Sendable (Double) async -> Void
    typealias Transfer = @Sendable (URL, URL, Progress) async throws -> Void

    enum Failure: LocalizedError {
        case download, storage, busy

        var errorDescription: String? {
            switch self {
            case .download:
                "Parrot couldn’t download the developer disk image. Check your internet connection and try again."
            case .storage:
                "Parrot couldn’t update the stored developer disk image. Check available storage and try again."
            case .busy:
                "Parrot is already downloading the developer disk image. Try again when it finishes."
            }
        }
    }

    static let directory = URL.documentsDirectory.appending(path: "DDI", directoryHint: .isDirectory)
    static let shared = DDIDownloader(
        directory: directory,
        stagingDirectory: URL.cachesDirectory.appending(path: "DDI-Staging", directoryHint: .isDirectory)
    )
    static let imageName = "DeveloperDiskImage.dmg"
    static let trustCacheName = "DeveloperDiskImage.dmg.trustcache"
    static let manifestName = "BuildManifest.plist"

    // Keep the native mounter's three reads consistent with a concurrent cache swap.
    static let cacheFilesLock = NSLock()

    private static let source = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/")!
    private static let files = [
        (remote: "Image.dmg", local: imageName, weight: 0.98),
        (remote: "Image.dmg.trustcache", local: trustCacheName, weight: 0.01),
        (remote: manifestName, local: manifestName, weight: 0.01)
    ]

    private let directory: URL
    private let stagingDirectory: URL
    private let transfer: Transfer
    private var downloading = false
    private(set) var cacheRevision = 0

    init(directory: URL, stagingDirectory: URL, session: URLSession = .shared) {
        self.init(directory: directory, stagingDirectory: stagingDirectory) { source, destination, progress in
            let (updates, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let delegate = DownloadProgress(continuation: continuation)
            var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let downloadRequest = request
            async let download: (URL, URLResponse) = {
                defer { continuation.finish() }
                return try await session.download(for: downloadRequest, delegate: delegate)
            }()
            for await fraction in updates { await progress(fraction) }
            let (temporary, response) = try await download
            defer { ParrotLog.optional(.ddi, "DDIDownloader.init", operation: { try FileManager.default.removeItem(at: temporary) }) }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode
            guard status == 200 else {
                ParrotLog.write(.ddi, "Unexpected DDI response (HTTP \(status ?? 0))", level: .error)
                throw Failure.download
            }
            if let length = http?.value(forHTTPHeaderField: "Content-Length") {
                let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, Int64(length.trimmingCharacters(in: .whitespaces)) == Int64(size) else {
                    ParrotLog.write(.ddi, "DDI response size did not match Content-Length", level: .error)
                    throw Failure.download
                }
            }
            do {
                try FileManager.default.moveItem(at: temporary, to: destination)
            } catch {
                ParrotLog.write(.ddi, "Could not stage DDI file (\(ParrotLog.errorCode(error)))", level: .error)
                throw Failure.storage
            }
        }
    }

    init(directory: URL, stagingDirectory: URL, transfer: @escaping Transfer) {
        self.directory = directory
        self.stagingDirectory = stagingDirectory
        self.transfer = transfer
    }

    func download(force: Bool = false, progress: @escaping Progress) async throws {
        guard !downloading else { throw Failure.busy }
        try Task.checkCancellation()
        downloading = true
        defer { downloading = false }

        do {
            try cleanStaging()
            if !force, try Self.isValid(in: directory) {
                try excludeFromBackup(directory)
                ParrotLog.write(.ddi, "Using cached developer disk image")
                return
            }

            let staging = stagingDirectory
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { ParrotLog.optional(.ddi, "DDIDownloader.download", operation: { try FileManager.default.removeItem(at: staging) }) }
            try excludeFromBackup(staging)
            ParrotLog.write(.ddi, "Downloading developer disk image from \(Self.source.host ?? "GitHub")")
            await progress(0)
            // The disk image accounts for almost all transferred bytes.
            var completed = 0.0
            for (index, file) in Self.files.enumerated() {
                try Task.checkCancellation()
                let start = completed
                do {
                    try await transfer(Self.source.appending(path: file.remote), staging.appending(path: file.local)) { fraction in
                        // Reserve completion of the final part for validation and installation.
                        await progress(start + file.weight * min(max(fraction, 0), 0.99))
                    }
                } catch {
                    try Task.checkCancellation()
                    if let failure = error as? Failure { throw failure }
                    ParrotLog.write(.ddi, "DDI transfer failed (\(ParrotLog.errorCode(error)))", level: .error)
                    throw Failure.download
                }
                completed += file.weight
                if index + 1 < Self.files.count { await progress(completed) }
            }
            guard try Self.isValid(in: staging) else {
                ParrotLog.write(.ddi, "Downloaded DDI files failed manifest validation", level: .error)
                throw Failure.download
            }
            try Task.checkCancellation()
            try Self.cacheFilesLock.withLock { try install(staging) }
            cacheRevision += 1
            ParrotLog.write(.ddi, "Installed developer disk image")
            await progress(1)
        } catch let failure as Failure {
            ParrotLog.failure(.ddi, "DDIDownloader.download", failure)
            throw failure
        } catch is CancellationError {
            ParrotLog.failure(.ddi, "DDIDownloader.download", CancellationError())
            throw CancellationError()
        } catch {
            ParrotLog.write(.ddi, "DDI storage update failed (\(ParrotLog.errorCode(error)))", level: .error)
            throw Failure.storage
        }
    }

    func delete() throws {
        guard !downloading else { throw Failure.busy }
        do {
            try cleanStaging()
            try removeCache()
        } catch {
            ParrotLog.write(.ddi, "DDI deletion failed (\(ParrotLog.errorCode(error)))", level: .error)
            throw Failure.storage
        }
    }

    func invalidateCache(afterMountUsing revision: Int) {
        guard revision == cacheRevision else { return }
        do {
            try removeCache()
        } catch {
            ParrotLog.write(.ddi, "DDI cache invalidation failed (\(ParrotLog.errorCode(error)))", level: .error)
        }
    }

    private func removeCache() throws {
        try Self.cacheFilesLock.withLock { try removeIfPresent(directory) }
        cacheRevision += 1
        ParrotLog.write(.ddi, "Deleted cached developer disk image")
    }

    private func cleanStaging() throws {
        try removeIfPresent(stagingDirectory)
        // Versions that staged beside the cache may have left interrupted downloads there.
        let siblings: [URL]
        do {
            siblings = try FileManager.default.contentsOfDirectory(
                at: directory.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            ParrotLog.failure(.ddi, "DDIDownloader.cleanStaging", error)
            return
        }
        for sibling in siblings where sibling.lastPathComponent.hasPrefix(".ddi-") {
            if UUID(uuidString: String(sibling.lastPathComponent.dropFirst(5))) != nil {
                try removeIfPresent(sibling)
            }
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            ParrotLog.failure(.ddi, "DDIDownloader.removeIfPresent", error)
            return
        }
    }

    private static func isValid(in directory: URL) throws -> Bool {
        do {
            for file in files {
                let info = try directory.appending(path: file.local)
                    .resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize, size > 0 else { return false }
            }

            let data = try Data(contentsOf: directory.appending(path: manifestName))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let manifest = plist as? [String: Any],
                  let identities = manifest["BuildIdentities"] as? [[String: Any]] else { return false }
            let image = try digest(of: directory.appending(path: imageName))
            let trustCache = try digest(of: directory.appending(path: trustCacheName))
            return identities.contains { identity in
                guard let components = identity["Manifest"] as? [String: Any],
                      let imageEntry = components["PersonalizedDMG"] as? [String: Any],
                      imageEntry["Digest"] as? Data == image else { return false }
                guard let trustCacheEntry = components["LoadableTrustCache"] else { return true }
                return (trustCacheEntry as? [String: Any])?["Digest"] as? Data == trustCache
            }
        } catch {
            ParrotLog.failure(.ddi, "DDIDownloader.isValid", error)
            try Task.checkCancellation()
            return false
        }
    }

    private static func digest(of url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { ParrotLog.optional(.ddi, "DDIDownloader.digest", operation: { try file.close() }) }
        var hash = SHA384()
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return Data(hash.finalize())
    }

    private func excludeFromBackup(_ directory: URL) throws {
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    private func install(_ staging: URL) throws {
        // Both directories are on the same app container volume. Swap the entire set in a single
        // rename so a failed refresh leaves the previous files in place.
        if FileManager.default.fileExists(atPath: directory.path) {
            let result = staging.path.withCString { source in
                directory.path.withCString { destination in
                    renamex_np(source, destination, UInt32(RENAME_SWAP))
                }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        } else {
            try FileManager.default.createDirectory(
                at: directory.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: staging, to: directory)
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
    let continuation: AsyncStream<Double>.Continuation

    init(continuation: AsyncStream<Double>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        continuation.yield(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
