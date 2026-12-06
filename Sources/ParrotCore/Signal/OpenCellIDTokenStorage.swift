import Foundation
import Security

protocol OpenCellIDTokenStorage: Sendable {
    func readToken() throws -> String?
    func writeToken(_ token: String?) throws
}

struct KeychainOpenCellIDTokenStorage: OpenCellIDTokenStorage {
    let service: String

    private var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "token"]
    }

    func readToken() throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8)
        else { throw Self.unavailable }
        return token
    }

    func writeToken(_ token: String?) throws {
        let query = item as CFDictionary
        guard let token else {
            let status = SecItemDelete(query)
            guard status == errSecItemNotFound || status == errSecSuccess else { throw Self.unavailable }
            return
        }
        let data = Data(token.utf8)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = item
            newItem[kSecValueData as String] = data
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            if addStatus == errSecDuplicateItem, SecItemUpdate(query, attributes as CFDictionary) == errSecSuccess {
                return
            }
            guard addStatus == errSecSuccess else { throw Self.unavailable }
        } else if status != errSecSuccess {
            throw Self.unavailable
        }
    }

    static let unavailable = ParrotError(code: "tower_keychain", message:
        "Parrot couldn’t access the OpenCelliD token in your Mac’s Keychain.")
}
