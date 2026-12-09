import Foundation

public struct InstallRenewal: Codable, Equatable, Sendable {
    public let target: InstallTarget
    public let expires: Date
    public let enabled: Bool
    public var address: String?
    public var lastAttempt: Date?
    public var lastReminder: Date?
    public var needsSignIn = false

    public init(target: InstallTarget, expires: Date, enabled: Bool, address: String? = nil) {
        self.target = target
        self.expires = expires
        self.enabled = enabled
        self.address = address
    }

    public func shouldAttempt(at now: Date) -> Bool {
        enabled && !needsSignIn && expires.timeIntervalSince(now) <= 48 * 3_600
            && lastAttempt.map { now.timeIntervalSince($0) >= 15 * 60 } != false
    }

    public func shouldRemind(at now: Date) -> Bool {
        enabled && expires.timeIntervalSince(now) <= 48 * 3_600
            && lastReminder.map { now.timeIntervalSince($0) >= 24 * 3_600 } != false
    }

    public func daysRemaining(at now: Date) -> Int {
        Int(min(2, max(0, ceil(expires.timeIntervalSince(now) / 86_400))))
    }
}
