import ParrotCore
import Foundation
import Observation
import Security

protocol PairingKeychain {
    func read() throws -> (data: Data, filenameID: String?)?
    func save(_ data: Data, filenameID: String?) throws
    func remove() throws
}

struct SystemPairingKeychain: PairingKeychain {
    var service = "app.parrot.ParrotPhone.pairing"
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pairing-file",
            kSecAttrSynchronizable as String: false,
        ]
    }

    func read() throws -> (data: Data, filenameID: String?)? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { _, new in new } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw PairingKeychainFailure(status: status) }
        guard let item = result as? [String: Any],
              let data = item[kSecValueData as String] as? Data else {
            throw PairingKeychainFailure(status: errSecDecode)
        }
        let metadata = item[kSecAttrGeneric as String] as? Data ?? Data()
        return (data, metadata.isEmpty ? nil : String(data: metadata, encoding: .utf8))
    }

    func save(_ data: Data, filenameID: String?) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrGeneric as String: Data((filenameID ?? "").utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard updated == errSecSuccess else { throw PairingKeychainFailure(status: updated) }
        } else if status != errSecSuccess {
            throw PairingKeychainFailure(status: status)
        }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PairingKeychainFailure(status: status)
        }
    }
}

struct PairingKeychainFailure: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { PairingStoreError.keychain.rawValue }
}

enum PairingStoreError: String, LocalizedError {
    case unreadable = "Parrot couldn’t open this file. Save it to Files and try importing it again."
    case invalid = "This isn’t a complete Parrot-compatible pairing file. Export it again from iloader on your Mac."
    case keychain = "Parrot couldn’t access its secure storage. Unlock this iPhone and try again."
    case inboxCleanup = "Parrot couldn’t remove the copy of the pairing file in its Inbox. Delete the copy in Files."

    var errorDescription: String? { rawValue }
}

@MainActor @Observable
final class PairingStore {
    static let shared = PairingStore()

    struct Identity: Equatable {
        let label: String
        let value: String
    }

    private let keychain: PairingKeychain
    private(set) var identity: Identity?
    private var kind: PairingFile.Kind?
    private(set) var revision = 0
    var errorMessage: String?
    private var stagedReplacement: Data?
    var hasStagedReplacement: Bool { stagedReplacement != nil }
    private(set) var installerImportConfirmationPending = false

    init(keychain: PairingKeychain = SystemPairingKeychain()) {
        self.keychain = keychain
        do {
            if let item = try keychain.read() {
                let parsed = try Self.parse(item.data, filenameID: item.filenameID)
                identity = parsed.identity
                kind = parsed.file.kind
            }
        } catch {
            ParrotLog.failure(.pairing, "PairingStore.init", error)
            errorMessage = error.localizedDescription
        }
    }

    func load() throws -> PairingFile? {
        guard let item = try keychain.read() else { return nil }
        return try Self.parse(item.data, filenameID: item.filenameID).file
    }

    func importFile(at url: URL) {
        var attemptedImport = false
        defer {
            if !attemptedImport { Self.logChange("Import", kind: nil, succeeded: false) }
        }
        guard url.isFileURL else {
            errorMessage = PairingStoreError.unreadable.localizedDescription
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // iOS may deliver an app-owned Inbox copy. Remove it even if importing fails.
        let inbox = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)
        defer {
            if url.standardizedFileURL.deletingLastPathComponent().path == inbox.standardizedFileURL.path {
                do {
                    let type = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if type.isRegularFile == true || type.isSymbolicLink == true {
                        try FileManager.default.removeItem(at: url)
                    }
                } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                    ParrotLog.failure(.pairing, "PairingStore.importFile", error)
                    // The system or the file provider has already removed the copy.
                } catch {
                    ParrotLog.failure(.pairing, "PairingStore.importFile", error)
                    errorMessage = [errorMessage, PairingStoreError.inboxCleanup.rawValue].compactMap { $0 }.joined(separator: " ")
                }
            }
        }
        do {
            var coordinationError: NSError?
            var readResult: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, error: &coordinationError) { readableURL in
                readResult = Result {
                    guard try readableURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw PairingStoreError.unreadable
                    }
                    let handle = try FileHandle(forReadingFrom: readableURL)
                    defer { ParrotLog.optional(.pairing, "PairingStore.importFile", operation: { try handle.close() }) }
                    return try handle.read(upToCount: InstallerPairingHandoff.maximumBytes + 1) ?? Data()
                }
            }
            guard coordinationError == nil, let data = ParrotLog.optional(.pairing, "PairingStore.importFile", operation: { try readResult?.get() }) else {
                throw PairingStoreError.unreadable
            }
            attemptedImport = true
            try importData(data, filename: url.lastPathComponent)
        } catch {
            ParrotLog.failure(.pairing, "PairingStore.importFile", error)
            errorMessage = error.localizedDescription
        }
    }

    func importData(_ data: Data, filename: String? = nil) throws {
        var importedKind: PairingFile.Kind?
        var succeeded = false
        defer { Self.logChange("Import", kind: importedKind, succeeded: succeeded) }
        let filenameID = filename.flatMap(Self.deviceID(from:))
        let parsed = try Self.parse(data, filenameID: filenameID)
        importedKind = parsed.file.kind
        try keychain.save(data, filenameID: filenameID)
        kind = importedKind
        succeeded = true
        identity = parsed.identity
        revision += 1
        errorMessage = nil
    }

    static nonisolated func stagingDecision(
        for candidate: InstallerPairingHandoff.Candidate, existing: @autoclosure () throws -> Data?
    ) rethrows -> InstallerPairingHandoff.Decision {
        if candidate == .missing { return .none }
        guard case .file(let data) = candidate,
              (ParrotLog.optional(.pairing, "PairingStore.stagingDecision", operation: { try parse(data, filenameID: nil) })) != nil else { return .reject }
        guard let existing = try existing() else { return .importFile }
        return existing == data ? .discardDuplicate : .askToReplace
    }

    func checkInstallerPairing() {
        guard !hasStagedReplacement else { return }
        processInstallerPairing()
    }

    func resolveInstallerPairing(use: Bool) {
        guard let replacement = stagedReplacement else { return }
        stagedReplacement = nil
        processInstallerPairing(response: (replacement, use))
    }

    func dismissInstallerImportConfirmation() {
        installerImportConfirmationPending = false
    }

    private func processInstallerPairing(response: (data: Data, use: Bool)? = nil) {
        do {
            try InstallerPairingHandoff.withDirectory { directory in
                let candidate = try InstallerPairingHandoff.read(in: directory)
                if let response, candidate == .file(response.data) {
                    if response.use {
                        try saveInstallerPairing(response.data)
                    } else {
                        ParrotLog.write(.pairing, "Kept current pairing after installer offer")
                    }
                } else {
                    // Read the raw Keychain item. A read failure must never look like an empty store.
                    switch try Self.stagingDecision(for: candidate, existing: keychain.read()?.data) {
                    case .none:
                        return
                    case .reject:
                        ParrotLog.write(.pairing, "Rejected staged pairing", level: .error)
                    case .discardDuplicate:
                        ParrotLog.write(.pairing, "Discarded duplicate staged pairing")
                    case .importFile:
                        if case .file(let data) = candidate { try saveInstallerPairing(data) }
                    case .askToReplace:
                        if case .file(let data) = candidate { stagedReplacement = data }
                        ParrotLog.write(.pairing, "Staged pairing awaits approval")
                        return
                    }
                }
                try InstallerPairingHandoff.remove(in: directory)
            }
        } catch {
            ParrotLog.write(.pairing, "Could not finish staged pairing handoff", level: .error)
        }
    }

    private func saveInstallerPairing(_ data: Data) throws {
        do {
            try importData(data)
        } catch {
            ParrotLog.failure(.pairing, "PairingStore.saveInstallerPairing", error)
            errorMessage = error.localizedDescription
            throw error
        }
        installerImportConfirmationPending = true
        ParrotLog.write(.pairing, "Imported staged pairing")
    }

    func forget() throws {
        let previousKind = kind
        var succeeded = false
        defer { Self.logChange("Forget", kind: previousKind, succeeded: succeeded) }
        try keychain.remove()
        kind = nil
        succeeded = true
        identity = nil
        revision += 1
        errorMessage = nil
    }

    private static func logChange(_ action: String, kind: PairingFile.Kind?, succeeded: Bool) {
        let name = kind.map { String(describing: $0) } ?? "unknown"
        ParrotLog.write(.pairing, "\(action) pairing (\(name)): \(succeeded ? "succeeded" : "failed")",
                        level: succeeded ? .info : .error)
    }

    private static func deviceID(from filename: String) -> String? {
        let stem = (filename as NSString).deletingPathExtension
        let candidates = stem.split(whereSeparator: { $0 == "_" || $0 == " " })
        let pattern = /^(?:[0-9A-Fa-f]{40}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16})$/
        return candidates.first { $0.wholeMatch(of: pattern) != nil }.map(String.init)
    }

    private static nonisolated func parse(_ data: Data, filenameID: String?) throws -> (file: PairingFile, identity: Identity) {
        guard data.count <= InstallerPairingHandoff.maximumBytes,
              let fields = (ParrotLog.optional(.pairing, "PairingStore.parse", operation: { try PropertyListSerialization.propertyList(from: data, format: nil) })) as? [String: Any]
        else { throw PairingStoreError.invalid }

        func string(_ key: String) -> String? {
            guard let value = fields[key] as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return value
        }
        guard fields["UDID"] == nil || string("UDID") != nil else { throw PairingStoreError.invalid }

        let identity: Identity
        let kind: PairingFile.Kind
        let udid = string("UDID") ?? filenameID
        if fields["public_key"] != nil || fields["private_key"] != nil || fields["identifier"] != nil {
            guard (fields["public_key"] as? Data)?.count == 32,
                  (fields["private_key"] as? Data)?.count == 32,
                  let identifier = string("identifier"),
                  fields["alt_irk"] == nil || (fields["alt_irk"] as? Data)?.count == 16
            else { throw PairingStoreError.invalid }
            kind = .rppairing
            identity = udid.map { Identity(label: "Device ID", value: $0) }
                ?? Identity(label: "Pairing ID", value: identifier)
        } else {
            let requiredData = ["DeviceCertificate", "HostCertificate", "HostPrivateKey",
                                "RootCertificate", "RootPrivateKey", "EscrowBag"]
            guard requiredData.allSatisfy({ (fields[$0] as? Data)?.isEmpty == false }),
                  string("HostID") != nil, string("SystemBUID") != nil,
                  let macAddress = string("WiFiMACAddress")
            else { throw PairingStoreError.invalid }
            kind = .lockdown
            identity = udid.map { Identity(label: "Device ID", value: $0) }
                ?? Identity(label: "Device Wi-Fi address", value: macAddress)
        }
        return (PairingFile(data: data, kind: kind, udid: udid ?? identity.value), identity)
    }
}
