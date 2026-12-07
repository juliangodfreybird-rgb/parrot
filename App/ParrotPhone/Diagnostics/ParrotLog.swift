import Foundation
import OSLog

enum ParrotLog {
    enum Category: String, CaseIterable, Sendable {
        case connection, discovery, pairing, ddi, location, keepalive, playback, planner, ui
    }

    enum Level: String, Sendable {
        case info, warning, error

        var osLevel: OSLogType {
            switch self {
            case .info: .default
            case .warning: .default
            case .error: .error
            }
        }
    }

    static let subsystem = "app.parrot.ParrotPhone"
    static let file = LogFile(url: URL.applicationSupportDirectory
        .appending(path: "Diagnostics/parrot.log"))
    private static let loggers = Dictionary(uniqueKeysWithValues: Category.allCases.map {
        ($0, Logger(subsystem: subsystem, category: $0.rawValue))
    })

    static func write(_ category: Category, _ message: String, level: Level = .info) {
        guard let safe = safeMessage(message) else { return }
        loggers[category]?.log(level: level.osLevel, "[\(level.rawValue, privacy: .public)] \(safe, privacy: .public)")
        do {
            try file.appendSanitized(safe, category: category, level: level, at: .now)
        } catch {
            loggers[.ui]?.error("Could not write diagnostics file (code \((error as NSError).code))")
        }
    }

    // Call sites pass operational metadata only. Reject recognizable serialized
    // pairing material if it is accidentally passed to either sink.
    private static let pairingPattern = try! NSRegularExpression(
        pattern: #"(?i)<\?xml|<plist|bplist00|-----BEGIN |(?:host|root|device)certificate|escrowbag|private[_ -]?key|public[_ -]?key|alt_irk"#
    )
    private static let identifierPattern = try! NSRegularExpression(
        pattern: #"(?i)[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}|[a-f0-9]{8}-[a-f0-9]{16}|[a-z0-9+/_-]{20,}={0,2}|[a-f0-9]{16,}"#
    )
    private static let preciseNumber = try! NSRegularExpression(
        pattern: #"(?<![\d.])[-+]?\d+\.\d{4,}(?:[eE][+-]?\d+)?(?!\d)"#
    )

    static func safeMessage(_ message: String) -> String? {
        let range = NSRange(message.startIndex..., in: message)
        guard pairingPattern.firstMatch(in: message, range: range) == nil else { return nil }
        let redacted = identifierPattern.stringByReplacingMatches(
            in: message, range: range, withTemplate: "[redacted]"
        )
        let matches = preciseNumber.matches(in: redacted, range: NSRange(redacted.startIndex..., in: redacted))
        let rounded = NSMutableString(string: redacted)
        for match in matches.reversed() {
            let number = rounded.substring(with: match.range)
            let value = Double(number)
            let replacement = if let value, value.isFinite {
                String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
            } else {
                "[number omitted]"
            }
            rounded.replaceCharacters(in: match.range, with: replacement)
        }
        return String((rounded as String).prefix(4096))
            .components(separatedBy: .controlCharacters).joined(separator: " ")
    }

    static func errorCode(_ error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain)/\(error.code)"
    }
}

final class LogFile: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let capacity: Int

    init(url: URL, capacity: Int = 512 * 1024) {
        self.url = url
        self.capacity = capacity
    }

    private func read() throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Data()
        }
    }

    private func fileSize() throws -> Int {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.intValue ?? 0
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            return 0
        }
    }

    func append(_ message: String, category: ParrotLog.Category, level: ParrotLog.Level, at date: Date) throws {
        guard let safe = ParrotLog.safeMessage(message) else { return }
        try appendSanitized(safe, category: category, level: level, at: date)
    }

    fileprivate func appendSanitized(_ message: String, category: ParrotLog.Category,
                                     level: ParrotLog.Level, at date: Date) throws {
        let timestamp = date.ISO8601Format(.init(includingFractionalSeconds: true))
        let line = Data("\(timestamp) [\(level.rawValue)] [\(category.rawValue)] \(message)\n".utf8)
        guard line.count <= capacity else { return }
        try lock.withLock {
            let bytes = try fileSize()
            if bytes == 0 {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try line.write(to: url, options: .atomic)
            } else if bytes + line.count > capacity {
                let existing = try read()
                // Trim complete lines and leave headroom for subsequent appends.
                let tail = existing.suffix(max(0, capacity - line.count - capacity / 8))
                var rolled = Data()
                if let newline = tail.firstIndex(of: 0x0A) {
                    rolled.append(contentsOf: tail.suffix(from: tail.index(after: newline)))
                }
                rolled.append(line)
                try rolled.write(to: url, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            }
        }
    }

    func size() throws -> Int {
        try lock.withLock { try fileSize() }
    }

    func clear() throws {
        try lock.withLock {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already empty.
            }
        }
    }

    func snapshot(header: String) throws -> Data {
        try lock.withLock {
            var result = Data("\(header)\n\n".utf8)
            try result.append(read())
            return result
        }
    }
}
