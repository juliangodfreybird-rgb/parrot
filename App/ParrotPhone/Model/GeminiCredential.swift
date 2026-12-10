import Foundation
import ParrotCore
import Security

struct GeminiCredential: Codable {
    let key: String
    let model: String
    // Older Keychain records lack this field and get one Lite-first migration.
    let hasMigratedToLite: Bool?

    init(key: String, model: String) {
        self.key = key
        self.model = model
        self.hasMigratedToLite = true
    }

    private static let query: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "app.parrot.gemini",
        kSecAttrAccount as String: "assistant"
    ]

    static func load() throws -> Self? {
        var attributes: [String: Any] = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let credential = try? JSONDecoder().decode(Self.self, from: data) else {
            throw AssistantToolError("Couldn’t read the Gemini key from the iPhone Keychain.")
        }
        return credential
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        let values: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(Self.query as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return }
        if status == errSecItemNotFound {
            var attributes: [String: Any] = Self.query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            if SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess { return }
        }
        throw AssistantToolError("Couldn’t save the Gemini key to the iPhone Keychain.")
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AssistantToolError("Couldn’t remove the Gemini key from the iPhone Keychain.")
        }
    }
}
