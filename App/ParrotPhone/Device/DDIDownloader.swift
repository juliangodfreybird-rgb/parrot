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
    static let shared = DDIDownloader(directory: directory)
    static let imageName = "DeveloperDiskImage.dmg"
    static let trustCacheName = "DeveloperDiskImage.dmg.trustcache"
    static let manifestName = "BuildManifest.plist"

    private static let source = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/")!
    private static let files = [
        (remote: "Image.dmg", local: imageName, weight: 0.98),
        (remote: "Image.dmg.trustcache", local: trustCacheName, weight: 0.01),
        (remote: manifestName, local: manifestName, weight: 0.01)
    ]

    private let directory: URL
    private let transfer: Transfer
    private var downloading = false

    init(directory: URL, session: URLSession = .shared) {
        self.init(directory: directory) { source, destination, progress in
            let (updates, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let delegate = DownloadProgress(continuation: continuation)
            let request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData)
            async let download: (URL, URLResponse) = {
                defer { continuation.finish() }
                return try await session.download(for: request, delegate: delegate)
            }()
            for await fraction in updates { await progress(fraction) }
            let (temporary, response) = try await download
            defer { try? FileManager.default.removeItem(at: temporary) }
            let status = (response as? HTTPURLResponse)?.statusCode
            guard status == 200 else {
                ParrotLog.write(.ddi, "Unexpected DDI response (HTTP \(status ?? 0))", level: .error)
                throw Failure.download
            }
            do {
                try FileManager.default.moveItem(at: temporary, to: destination)
            } catch {
                ParrotLog.write(.ddi, "Could not stage DDI file (\(ParrotLog.errorCode(error)))", level: .error)
                throw Failure.storage
            }
        }
    }

    init(directory: URL, transfer: @escaping Transfer) {
        self.directory = directory
        self.transfer = transfer
    }

    func download(force: Bool = false, progress: @escaping Progress) async throws {
        guard !downloading else { throw Failure.busy }
        try Task.checkCancellation()
        downloading = true
        defer { downloading = false }

        do {
            if !force, Self.files.allSatisfy({ Self.isValid($0.local, in: directory) }) {
                try excludeFromBackup(directory)
                ParrotLog.write(.ddi, "Using cached developer disk image")
                return
            }

            let staging = directory.deletingLastPathComponent()
                .appending(path: ".ddi-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: staging) }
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
                guard Self.isValid(file.local, in: staging) else {
                    ParrotLog.write(.ddi, "Downloaded DDI file failed validation: \(file.local)", level: .error)
                    throw Failure.download
                }
                completed += file.weight
                if index + 1 < Self.files.count { await progress(completed) }
            }
            try Task.checkCancellation()
            try install(staging)
            ParrotLog.write(.ddi, "Installed developer disk image")
            await progress(1)
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            ParrotLog.write(.ddi, "DDI storage update failed (\(ParrotLog.errorCode(error)))", level: .error)
            throw Failure.storage
        }
    }

    func delete() throws {
        guard !downloading else { throw Failure.busy }
        do {
            try FileManager.default.removeItem(at: directory)
            ParrotLog.write(.ddi, "Deleted cached developer disk image")
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            ParrotLog.write(.ddi, "DDI deletion failed (\(ParrotLog.errorCode(error)))", level: .error)
            throw Failure.storage
        }
    }

    private static func isValid(_ name: String, in directory: URL) -> Bool {
        let file = directory.appending(path: name)
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0 else { return false }
        guard name == manifestName else { return true }
        guard let data = try? Data(contentsOf: file) else { return false }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) != nil
    }

    private func excludeFromBackup(_ directory: URL) throws {
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    private func install(_ staging: URL) throws {
        // Both directories share a parent. Swap the entire set in a single
        // rename so a failed refresh leaves the previous files in place.
        if FileManager.default.fileExists(atPath: directory.path) {
            let result = staging.path.withCString { source in
                directory.path.withCString { destination in
                    renamex_np(source, destination, UInt32(RENAME_SWAP))
                }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        } else {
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
