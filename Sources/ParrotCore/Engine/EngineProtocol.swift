import Foundation

public enum EngineCommand: String, Codable, Sendable {
    case ping, devices, status, mount, shutdown
    case revealDeveloperMode = "reveal_developer_mode"
    case setLocation = "set_location"
    case bindRouteLocation = "bind_route_location"
    case setRouteLocation = "set_route_location"
    case clearLocation = "clear_location"
    case fenceLocationWrites = "fence_location_writes"
}

public struct EngineRequest: Codable, Sendable {
    public let id: Int
    public let cmd: EngineCommand
    public let udid: String?
    public let lat: Double?
    public let lon: Double?
    public let deadlineMs: Int64
    let previousLocationID: Int?
    let usbDeviceID: Int?

    public init(
        id: Int, cmd: EngineCommand, udid: String? = nil, lat: Double? = nil,
        lon: Double? = nil, deadlineMs: Int64, previousLocationID: Int? = nil, usbDeviceID: Int? = nil
    ) {
        self.id = id
        self.cmd = cmd
        self.udid = udid
        self.lat = lat
        self.lon = lon
        self.deadlineMs = deadlineMs
        self.previousLocationID = previousLocationID
        self.usbDeviceID = usbDeviceID
    }

    enum CodingKeys: String, CodingKey {
        case id, cmd, udid, lat, lon
        case deadlineMs = "deadline_ms"
        case previousLocationID = "previous_location_id"
        case usbDeviceID = "usb_device_id"
    }
}

public struct EngineResponse<Payload: Codable & Sendable>: Codable, Sendable {
    public let id: Int
    public let ok: Bool
    public let data: Payload?
    public let error: EngineFailure?
}

public struct EngineFailure: Codable, LocalizedError, Sendable {
    public let code: String
    public let message: String

    public var errorDescription: String? { message }
}

public struct Phone: Codable, Sendable {
    public let udid: String
    public let name: String
    public let iosVersion: String

    enum CodingKeys: String, CodingKey {
        case udid, name
        case iosVersion = "ios_version"
    }
}

public struct Devices: Codable, Sendable {
    public let devices: [Phone]
}

public struct DeviceStatus: Codable, Sendable {
    public let udid: String
    public let name: String
    public let paired: Bool
    public let iosVersion: String
    public let developerModeEnabled: Bool?
    public let ddiMounted: Bool?
    public let tunnelAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case udid, name, paired
        case iosVersion = "ios_version"
        case developerModeEnabled = "developer_mode_enabled"
        case ddiMounted = "ddi_mounted"
        case tunnelAvailable = "tunnel_available"
    }
}

public struct MountResult: Codable, Sendable {
    public let ddiMounted: Bool

    enum CodingKeys: String, CodingKey {
        case ddiMounted = "ddi_mounted"
    }
}

public struct Pong: Codable, Sendable {
    public let pong: Bool
}

public struct EmptyResult: Codable, Sendable {}

struct WriteFenceResult: Decodable, Encodable, Sendable {
    let locationUncertain: Bool
    let lastAppliedRequestID: Int?

    enum CodingKeys: String, CodingKey {
        case locationUncertain = "location_uncertain"
        case lastAppliedRequestID = "last_applied_request_id"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        locationUncertain = try fields.decode(Bool.self, forKey: .locationUncertain)
        lastAppliedRequestID = try fields.decode(Int?.self, forKey: .lastAppliedRequestID)
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(locationUncertain, forKey: .locationUncertain)
        try fields.encode(lastAppliedRequestID, forKey: .lastAppliedRequestID)
    }
}

struct RouteBindingResult: Codable, Sendable {
    let usbDeviceID: Int

    enum CodingKeys: String, CodingKey {
        case usbDeviceID = "usb_device_id"
    }
}

enum EngineMessage: Decodable {
    case success(id: Int)
    case failure(id: Int, EngineFailure)
    case sessionLost(udid: String, requestID: Int, reason: String)
    case progress(id: Int, fraction: Double?)

    private enum Keys: String, CodingKey {
        case event, udid, reason, id, fraction, ok, data, error
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        if fields.contains(.event) {
            switch try fields.decode(String.self, forKey: .event) {
            case "session_lost":
                self = .sessionLost(
                    udid: try fields.decode(String.self, forKey: .udid),
                    requestID: try fields.decode(Int.self, forKey: .id),
                    reason: try fields.decode(String.self, forKey: .reason)
                )
            case "progress":
                let fraction = try fields.decode(Double?.self, forKey: .fraction)
                if let fraction, !(0...1).contains(fraction) {
                    throw EngineClientError.invalidResponse
                }
                self = .progress(id: try fields.decode(Int.self, forKey: .id), fraction: fraction)
            default:
                throw EngineClientError.invalidResponse
            }
            return
        }

        let id = try fields.decode(Int.self, forKey: .id)
        if try fields.decode(Bool.self, forKey: .ok) {
            guard try fields.decodeNilIfPresent(.error) else {
                throw EngineClientError.invalidResponse
            }
            _ = try fields.nestedContainer(keyedBy: Keys.self, forKey: .data)
            self = .success(id: id)
        } else {
            guard try fields.decodeNilIfPresent(.data) else {
                throw EngineClientError.invalidResponse
            }
            self = .failure(id: id, try fields.decode(EngineFailure.self, forKey: .error))
        }
    }
}

private extension KeyedDecodingContainer {
    func decodeNilIfPresent(_ key: Key) throws -> Bool {
        if !contains(key) { return true }
        return try decodeNil(forKey: key)
    }
}

public enum EngineClientError: LocalizedError, Sendable {
    case couldNotStart(String)
    case stopped
    case timeout(EngineCommand)
    case invalidResponse
    case busy

    public var errorDescription: String? {
        switch self {
        case .couldNotStart(let path):
            "Could not start the Parrot helper. Check that the Python environment and parrot_engine.py are in \(path)."
        case .stopped:
            "The Parrot helper stopped. Try again."
        case .timeout:
            "The Parrot helper took too long to respond. Try again."
        case .invalidResponse:
            "The Parrot helper sent an invalid response. Try again."
        case .busy:
            "The Parrot helper is busy. Try again in a moment."
        }
    }
}
