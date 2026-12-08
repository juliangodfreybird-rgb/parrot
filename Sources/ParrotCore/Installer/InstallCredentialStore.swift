import Foundation
import Security

public struct InstallCredentials: Codable, Equatable, Sendable {
    public let email: String
    public let password: String
    public let accountKey: String?

    public init(email: String, password: String, accountKey: String? = nil) {
        self.email = email
        self.password = password
        self.accountKey = accountKey
    }
}

public protocol InstallKeychain {
    func read(account: String) throws -> Data?
    func write(_ data: Data, account: String) throws
    func remove(account: String) throws
}

public struct InstallCredentialStore {
    private let keychain: any InstallKeychain

    public init(keychain: any InstallKeychain = SystemInstallKeychain()) {
        self.keychain = keychain
    }

    public func remove(for target: InstallTarget) throws {
        try keychain.remove(account: target.device)
    }

    public func load(for target: InstallTarget, enabled: Bool = true) throws -> InstallCredentials? {
        guard enabled else { return nil }
        return try keychain.read(account: target.device).map {
            try JSONDecoder().decode(InstallCredentials.self, from: $0)
        }
    }

    public func update(_ credentials: InstallCredentials, for target: InstallTarget, remember: Bool) throws {
        if remember {
            try keychain.write(JSONEncoder().encode(credentials), account: target.device)
        } else {
            try keychain.remove(account: target.device)
        }
    }
}

public struct SystemInstallKeychain: InstallKeychain {
    public init() {}

    static func readQuery(for account: String) -> [CFString: Any] {
        var query = query(for: account)
        query[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
        return query
    }

    private static let interactionLock = NSLock()

    public func read(account: String) throws -> Data? {
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        var previous: DarwinBoolean = false
        try check(SecKeychainGetUserInteractionAllowed(&previous))
        try check(SecKeychainSetUserInteractionAllowed(false))
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        var query = Self.readQuery(for: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw KeychainError(status: errSecDecode) }
        return data
    }

    public func write(_ data: Data, account: String) throws {
        var application: SecTrustedApplication?
        try check(SecTrustedApplicationCreateFromPath(nil, &application))
        guard let application else { throw KeychainError(status: errSecInternalComponent) }
        var access: SecAccess?
        try check(SecAccessCreate("Parrot iPhone renewal" as CFString, [application] as CFArray, &access))
        guard let access else { throw KeychainError(status: errSecInternalComponent) }

        // Recreate the item so a previous trusted application list cannot survive.
        try remove(account: account)
        var attributes = Self.query(for: account)
        attributes[kSecAttrAccess] = access
        attributes[kSecValueData] = data
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    public func remove(account: String) throws {
        let status = SecItemDelete(Self.query(for: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
        try removeLegacy(account: account)
    }

    private func removeLegacy(account: String) throws {
        let legacy = [kSecClass: kSecClassGenericPassword,
                      kSecAttrService: "app.parrot.Parrot.installer", kSecAttrAccount: account] as CFDictionary
        let status = SecItemDelete(legacy)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func query(for account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.parrot.Parrot.installer.v2",
         kSecAttrAccount: account]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private struct KeychainError: Error {
        let status: OSStatus
    }
}
