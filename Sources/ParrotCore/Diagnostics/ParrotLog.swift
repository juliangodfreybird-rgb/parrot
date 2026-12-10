import Foundation
import OSLog
import os

public enum ParrotLog {
    public enum Category: String, CaseIterable, Sendable {
        case connection, discovery, pairing, ddi, location, keepalive, playback, planner, network, wander, ambient, route, engine, tunnel, settings, ui, lifecycle
    }

    public enum Level: String, Sendable {
        case debug, info, warning, error

        var osLevel: OSLogType {
            switch self {
            case .debug: .debug
            case .info: .default
            case .warning: .default
            case .error: .error
            }
        }
    }

    public static let subsystem = "app.parrot"
    private struct FileConfiguration {
        var file: LogFile?
        var enabled = true
    }

    private static let configuration = OSAllocatedUnfairLock(initialState: FileConfiguration())
    public static var file: LogFile? { configuration.withLock { $0.file } }

    public static func configure(fileURL: URL, fileLoggingEnabled: Bool = true) {
        configuration.withLock {
            $0 = FileConfiguration(file: LogFile(url: fileURL), enabled: fileLoggingEnabled)
        }
    }

    static func resetFileConfiguration() {
        configuration.withLock { $0 = FileConfiguration() }
    }

    public static var isFileLoggingEnabled: Bool {
        get { configuration.withLock { $0.enabled } }
        set {
            configuration.withLock { state in
                guard state.enabled != newValue else { return }
                if !newValue { append("Activity log turned off", to: state.file, category: .settings, level: .info) }
                state.enabled = newValue
                if newValue { append("Activity log turned on", to: state.file, category: .settings, level: .info) }
            }
        }
    }

    public typealias Sink = @Sendable (Category, Level, String) -> Void

    /// Overrides both sinks for this task and its structured child tasks.
    @TaskLocal public static var sink: Sink?

    private static let loggers = Dictionary(uniqueKeysWithValues: Category.allCases.map {
        ($0, Logger(subsystem: subsystem, category: $0.rawValue))
    })

    public static func write(_ category: Category, _ message: String, level: Level = .info) {
        guard let safe = safeMessage(message) else { return }
        emit(category, safe, level: level)
    }

    static func geminiQuota(_ classification: String, quotaIDs: [String], retryDelay: Double?) {
        let ids = quotaIDs.compactMap { id -> String? in
            guard id.utf8.count <= 128, id.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil else {
                return nil
            }
            // Known Google quota names would otherwise match the generic long-identifier redaction.
            let known = #"\AGenerate(?:Content)?(?:Requests|InputTokens|OutputTokens|Tokens)(?:Per(?:Minute|Day|Project|Model|User|Region))+(?:-(?:FreeTier|PaidTier|Tier[1-9]))?\z"#
            return id.range(of: known, options: .regularExpression) != nil ? id : safeMessage(id)
        }
        let delay = retryDelay.map { "\($0)s" } ?? "none"
        let quota = ids.isEmpty ? "none" : ids.joined(separator: ", ")
        emit(.network, "Gemini 429 (\(classification), quota ID: \(quota), retry delay: \(delay))", level: .warning)
    }

    private static func emit(_ category: Category, _ safe: String, level: Level) {
        if let sink {
            sink(category, level, safe)
            return
        }
        configuration.withLock { state in
            if state.enabled || level == .error {
                loggers[category]?.log(level: level.osLevel, "[\(level.rawValue, privacy: .public)] \(safe, privacy: .public)")
            }
            if state.enabled { append(safe, to: state.file, category: category, level: level) }
        }
    }

    private static func append(_ message: String, to file: LogFile?, category: Category, level: Level) {
        do {
            try file?.appendSanitized(message, category: category, level: level, at: .now)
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

    public static func safeMessage(_ message: String) -> String? {
        let range = NSRange(message.startIndex..., in: message)
        guard pairingPattern.firstMatch(in: message, range: range) == nil else { return nil }
        let withoutSecrets = message
            .replacingOccurrences(of: #"(?i)https?://[^/\s<>"']+[^\s<>"']*"#,
                                  with: "[url redacted]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)[a-z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-z0-9.-]+"#,
                                  with: "[redacted]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(?:apple[ _-]?id|password|passwd|token|api[ _-]?key|secret|authorization|udid|serial(?:[ _-]?number)?)["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|(?:bearer\s+)?[^\s,;<>]+)"#,
                                  with: "[credential redacted]", options: .regularExpression)
        let redacted = identifierPattern.stringByReplacingMatches(
            in: withoutSecrets, range: NSRange(withoutSecrets.startIndex..., in: withoutSecrets),
            withTemplate: "[redacted]"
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

    @discardableResult
    public static func optional<Value>(_ category: Category, _ context: String,
                                       operation: () throws -> Value?) -> Value? {
        do { return try operation() }
        catch {
            write(category, "\(context): \(errorCode(error))", level: .debug)
            return nil
        }
    }

    @discardableResult
    public static nonisolated(nonsending) func optionalAsync<Value>(
        _ category: Category, _ context: String, operation: () async throws -> Value?
    ) async -> Value? {
        do { return try await operation() }
        catch {
            failure(category, context, error)
            return nil
        }
    }

    public static func recorded(_ category: Category, code: String, message: String) -> ParrotError {
        let error = ParrotError(code: code, message: message)
        failure(category, "Operation failed", error)
        return error
    }

    public static func failure(_ category: Category, _ operation: String, _ error: any Error) {
        let details = (error as? ParrotError).flatMap { safeMessage($0.message) } ?? ""
        let rawCode = errorCode(error)
        // ParrotError codes are machine-readable slugs. Sanitize the rest of
        // the event separately so long slugs retain their diagnostic value.
        let code = if error is ParrotError, rawCode.count <= 64,
                      rawCode.range(of: #"^[a-z]{2,}(?:_[a-z0-9]{2,})+$"#,
                                    options: .regularExpression) != nil {
            rawCode
        } else {
            safeMessage(rawCode) ?? "[code omitted]"
        }
        let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
        guard let context = safeMessage(operation) else { return }
        emit(category, "\(context): \(code) \(details)", level: cancelled ? .debug : .error)
    }

    public static func errorCode(_ error: any Error) -> String {
        if let error = error as? ParrotError { return error.code }
        #if os(macOS)
        if let error = error as? EngineFailure { return error.code }
        #endif
        let error = error as NSError
        return "\(error.domain)/\(error.code)"
    }
}

public final class LogFile: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let capacity: Int

    public init(url: URL, capacity: Int = 2 * 1024 * 1024) {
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

    public func append(_ message: String, category: ParrotLog.Category, level: ParrotLog.Level, at date: Date) throws {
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
                defer {
                    do { try handle.close() }
                    catch {
                        // A log-file failure must not re-enter the rolling sink.
                        Logger(subsystem: ParrotLog.subsystem, category: "ui")
                            .error("Diagnostics close failed (code \((error as NSError).code))")
                    }
                }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            }
        }
    }

    public func size() throws -> Int {
        try lock.withLock { try fileSize() }
    }

    public func clear() throws {
        try lock.withLock {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already empty.
            }
        }
    }

    public func snapshot(header: String) throws -> Data {
        try lock.withLock {
            var result = Data("\(header)\n\n".utf8)
            try result.append(read())
            return result
        }
    }
}
