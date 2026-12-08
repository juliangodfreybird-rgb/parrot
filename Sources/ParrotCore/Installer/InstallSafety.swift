import CryptoKit
import Darwin
import Foundation

public enum InstallSafety {
    public static func disableCoreDumps() -> Bool {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        return setrlimit(RLIMIT_CORE, &limit) == 0
    }

    public static func renewalTime(wall: Date, startedAt: Date, elapsed: Duration) -> Date {
        let components = elapsed.components
        return min(wall, startedAt.addingTimeInterval(Double(components.seconds)
            + Double(components.attoseconds) / 1e18))
    }

    public static func matchesPin(_ data: Data, expected: String) -> Bool {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == expected
    }

    public static func accountKey(_ email: String) -> String {
        SHA256.hash(data: Data(email.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct InstallRetryBudget: Codable, Equatable, Sendable {
    public private(set) var attempts = 0
    public private(set) var manualOnly = false
    public private(set) var retryAfter: Date?
    public init() {}

    public mutating func normalize(at now: Date) {
        if let retryAfter {
            self.retryAfter = min(retryAfter, now.addingTimeInterval(attempts == 1 ? 900 : 3_600))
        }
    }

    public mutating func reserve(at now: Date, expired: Bool) -> Bool {
        guard !manualOnly else { return false }
        guard !exhausted(expired: expired) else {
            manualOnly = true
            return false
        }
        attempts += 1
        // Persist the reservation before launch. A crash or lost result
        // therefore requires the user to sign in again.
        manualOnly = true
        retryAfter = now.addingTimeInterval(attempts == 1 ? 900 : 3_600)
        return true
    }

    public func exhausted(expired: Bool) -> Bool { attempts >= (expired ? 1 : 2) }

    public mutating func lock() { manualOnly = true }

    public mutating func finish(code: String, expired: Bool) {
        // Only known post-authentication results reopen the budget.
        // An ambiguous result, refusal or challenge leaves the reservation locked.
        if code == "done" {
            attempts = 0
            manualOnly = false
            return
        }
        let transient = ["portal_unconfirmed", "profile_not_extended"].contains(code)
        manualOnly = !transient || exhausted(expired: expired)
    }
}
