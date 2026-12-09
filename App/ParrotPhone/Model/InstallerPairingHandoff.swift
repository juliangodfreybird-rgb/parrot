import ParrotCore
import Darwin
import Foundation

enum InstallerPairingHandoff {
    /// Container-relative AFC destination. The Mac publishes this file by renaming pairing.incoming beside it.
    static let stagedPath = "Documents/ParrotInstaller/pairing.staged"
    static let maximumBytes = 1_048_576

    enum Candidate: Equatable {
        case missing, symlink, oversized, nonRegular
        case file(Data)
    }

    enum Decision: Equatable {
        case none, reject, discardDuplicate, importFile, askToReplace
    }

    static func withDirectory(_ body: (Int32) throws -> Void) throws {
        let components = stagedPath.split(separator: "/")
        var folder = URL.documentsDirectory.appending(path: String(components[1]), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw filesystemError() }
        defer { close(directory) }

        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try body(directory)
    }

    static func read(in directory: Int32) throws -> Candidate {
        let descriptor = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP: return .symlink
            default: throw filesystemError()
            }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { ParrotLog.optional(.pairing, "InstallerPairingHandoff.read", operation: { try handle.close() }) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw filesystemError() }
        guard metadata.st_mode & S_IFMT == S_IFREG else { return .nonRegular }
        guard metadata.st_size <= maximumBytes else { return .oversized }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        return data.count > maximumBytes ? .oversized : .file(data)
    }

    static func remove(in directory: Int32) throws {
        if unlinkat(directory, filename, 0) == 0 || errno == ENOENT { return }
        // A directory at the staging path is invalid. Only remove it if empty.
        if errno == EPERM || errno == EISDIR {
            if unlinkat(directory, filename, AT_REMOVEDIR) == 0 || errno == ENOENT { return }
        }
        throw filesystemError()
    }

    private static let filename = (stagedPath as NSString).lastPathComponent

    private static func filesystemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
