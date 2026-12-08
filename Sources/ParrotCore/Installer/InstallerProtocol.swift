import Foundation

public struct InstallTarget: Codable, Equatable, Sendable {
    public let device: String
    public let scope: String

    public init(device: String, scope: String) {
        self.device = device
        self.scope = scope
    }
}

public enum InstallEvent: Decodable, Equatable, Sendable {
    case progress(step: String, percent: Int)
    case needVerification(canSubmit: Bool, sms: Bool, retry: Bool, numbers: [String?])
    case needDeviceChoice([String])
    case needTeamChoice([String])
    case done(target: InstallTarget, expires: Date, pairing: String, accountKey: String? = nil)
    case error(String)

    private enum Field: String, CodingKey {
        case version, type, step, percent, canSubmit = "can_submit", sms, retry, numbers, options
        case device, scope, expires, pairing, code, accountKey = "account_key"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        guard try fields.decodeIfPresent(Int.self, forKey: .version) ?? 1 == 1 else {
            throw InstallProtocolError.invalidFrame
        }
        switch try fields.decode(String.self, forKey: .type) {
        case "progress":
            let percent = try fields.decode(Int.self, forKey: .percent)
            guard (0...100).contains(percent) else { throw InstallProtocolError.invalidFrame }
            self = .progress(step: try fields.decode(String.self, forKey: .step), percent: percent)
        case "need_2fa":
            self = .needVerification(
                canSubmit: try fields.decode(Bool.self, forKey: .canSubmit),
                sms: try fields.decode(Bool.self, forKey: .sms),
                retry: try fields.decode(Bool.self, forKey: .retry),
                numbers: try fields.decode([String?].self, forKey: .numbers)
            )
        case "need_device_choice":
            self = .needDeviceChoice(try fields.decode([String].self, forKey: .options))
        case "need_team_choice":
            self = .needTeamChoice(try fields.decode([String].self, forKey: .options))
        case "done":
            let device = try fields.decode(String.self, forKey: .device)
            let scope = try fields.decode(String.self, forKey: .scope)
            let accountKey = try fields.decodeIfPresent(String.self, forKey: .accountKey)
            guard ([device, scope] + (accountKey.map { [$0] } ?? [])).allSatisfy({
                $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }) else { throw InstallProtocolError.invalidFrame }
            let seconds = try fields.decode(UInt64.self, forKey: .expires)
            self = .done(target: InstallTarget(device: device, scope: scope),
                         expires: Date(timeIntervalSince1970: TimeInterval(seconds)),
                         pairing: try fields.decode(String.self, forKey: .pairing), accountKey: accountKey)
        case "error":
            self = .error(try fields.decode(String.self, forKey: .code))
        default:
            throw InstallProtocolError.invalidFrame
        }
    }
}

public enum InstallProtocolError: Error {
    case invalidFrame
}

public struct InstallEventStream: Sendable {
    private var pending = Data()

    public init() {}

    // Version 1 permits additional fields. Unknown types and versions are errors
    // until a terminal event has been delivered.
    public mutating func receive(_ bytes: Data) {
        pending.append(bytes)
    }

    public mutating func next() throws -> InstallEvent? {
        guard let newline = pending.firstIndex(of: 10) else {
            guard pending.count <= 16_384 else { throw InstallProtocolError.invalidFrame }
            return nil
        }
        let line = pending[..<newline]
        guard line.count <= 16_384 else { throw InstallProtocolError.invalidFrame }
        let event = try JSONDecoder().decode(InstallEvent.self, from: line)
        pending.removeSubrange(...newline)
        return event
    }

    public mutating func append(_ bytes: Data) throws -> [InstallEvent] {
        receive(bytes)
        var events: [InstallEvent] = []
        while let event = try next() { events.append(event) }
        return events
    }

    public func finish() throws {
        guard pending.isEmpty else { throw InstallProtocolError.invalidFrame }
    }
}
