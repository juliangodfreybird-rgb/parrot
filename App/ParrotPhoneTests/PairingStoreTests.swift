import Foundation
import Security
import Testing
@testable import ParrotPhone

private final class MemoryPairingKeychain: PairingKeychain {
    var item: (data: Data, filenameID: String?)?
    var failWrites = false

    func read() throws -> (data: Data, filenameID: String?)? { item }

    func save(_ data: Data, filenameID: String?) throws {
        if failWrites { throw PairingStoreError.keychain }
        item = (data, filenameID)
    }

    func remove() throws { item = nil }
}

private func simulatorHostHasKeychainAccess() -> Bool {
    let keychain = SystemPairingKeychain(service: "app.parrot.tests.keychain-probe.\(UUID().uuidString)")
    do {
        try keychain.save(Data([0]), filenameID: nil)
        try? keychain.remove()
        return true
    } catch let failure as PairingKeychainFailure {
        return failure.status != errSecMissingEntitlement
    } catch {
        return true
    }
}

@MainActor
@Suite struct PairingStoreTests {
    private let deviceID = "00008110-0000123412341234"

    private var remote: [String: Any] {
        [
            "public_key": Data(repeating: 1, count: 32),
            "private_key": Data(repeating: 2, count: 32),
            "identifier": "remote-pairing-id",
            "alt_irk": Data(repeating: 3, count: 16),
        ]
    }

    private var lockdown: [String: Any] {
        [
            "DeviceCertificate": Data([1]),
            "HostCertificate": Data([2]),
            "HostPrivateKey": Data([3]),
            "RootCertificate": Data([4]),
            "RootPrivateKey": Data([5]),
            "EscrowBag": Data([6]),
            "HostID": "example-host",
            "SystemBUID": "example-system",
            "WiFiMACAddress": "00:11:22:33:44:55",
        ]
    }

    private func encode(_ value: Any, format: PropertyListSerialization.PropertyListFormat = .xml) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: format, options: 0)
    }

    @Test func stagedPairingDecision() throws {
        let valid = try encode(remote, format: .binary)
        let existing = try encode(lockdown)

        #expect(PairingStore.stagingDecision(for: .missing, existing: nil) == .none)
        #expect(PairingStore.stagingDecision(for: .file(valid), existing: nil) == .importFile)
        #expect(PairingStore.stagingDecision(for: .file(valid), existing: valid) == .discardDuplicate)
        #expect(PairingStore.stagingDecision(for: .file(valid), existing: existing) == .askToReplace)
        #expect(PairingStore.stagingDecision(for: .file(Data("invalid".utf8)), existing: existing) == .reject)
        #expect(PairingStore.stagingDecision(for: .oversized, existing: nil) == .reject)
        #expect(PairingStore.stagingDecision(for: .symlink, existing: nil) == .reject)
        #expect(PairingStore.stagingDecision(for: .nonRegular, existing: nil) == .reject)
        #expect(PairingStore.stagingDecision(for: .file(Data(count: InstallerPairingHandoff.maximumBytes + 1)),
                                             existing: nil) == .reject)
        #expect(PairingStore.stagingDecision(for: .file(existing), existing: nil) == .importFile)
    }

    @Test func importsOriginalRemoteBytesAndRecoversDeviceIDOnRelaunch() throws {
        let keychain = MemoryPairingKeychain()
        let data = try encode(remote, format: .binary)
        let store = PairingStore(keychain: keychain)
        try store.importData(data, filename: "remote_\(deviceID).mobiledevicepairing")
        #expect(store.identity == .init(label: "Device ID", value: deviceID))
        let secondStore = PairingStore(keychain: keychain)
        let loaded = try secondStore.load()
        let saved = try #require(loaded)
        #expect(saved.kind == .rppairing)
        #expect(saved.udid == deviceID)
        #expect(saved.data == data)
        #expect(secondStore.identity == store.identity)
    }

    @Test func lockdownUsesDeviceAddressWithoutAnExplicitID() throws {
        let store = PairingStore(keychain: MemoryPairingKeychain())
        let data = try encode(lockdown)
        try store.importData(data)
        let loaded = try store.load()
        let saved = try #require(loaded)
        #expect(saved.kind == .lockdown)
        #expect(saved.data == data)
        #expect(store.identity == .init(label: "Device Wi-Fi address", value: "00:11:22:33:44:55"))

        var withID = lockdown
        withID["UDID"] = deviceID
        try store.importData(encode(withID))
        #expect(store.identity == .init(label: "Device ID", value: deviceID))
    }

    @Test func incompleteAndUnrelatedFilesAreRejectedWithoutReplacingTheSavedFile() throws {
        let store = PairingStore(keychain: MemoryPairingKeychain())
        let saved = try encode(remote)
        try store.importData(saved)
        #expect(store.identity == .init(label: "Pairing ID", value: "remote-pairing-id"))
        for key in ["public_key", "private_key", "identifier"] {
            var incomplete = remote
            incomplete.removeValue(forKey: key)
            #expect(throws: PairingStoreError.invalid) { try store.importData(encode(incomplete)) }
        }
        for key in lockdown.keys {
            var incomplete = lockdown
            incomplete.removeValue(forKey: key)
            #expect(throws: PairingStoreError.invalid) { try store.importData(encode(incomplete)) }
        }

        var wrongKey = remote
        wrongKey["public_key"] = Data([1])
        var wrongIRK = remote
        wrongIRK["alt_irk"] = "invalid"
        #expect(throws: PairingStoreError.invalid) { try store.importData(encode(wrongKey)) }
        #expect(throws: PairingStoreError.invalid) { try store.importData(encode(wrongIRK)) }
        #expect(throws: PairingStoreError.invalid) { try store.importData(encode(["name": "Unrelated plist"])) }
        #expect(throws: PairingStoreError.invalid) { try store.importData(encode(["Unrelated plist"])) }
        #expect(throws: PairingStoreError.invalid) { try store.importData(Data("invalid".utf8)) }
        #expect(try store.load()?.data == saved)
    }

    @Test func failedReplacementRetainsSavedIdentityAndForgetRemovesIt() throws {
        let keychain = MemoryPairingKeychain()
        let store = PairingStore(keychain: keychain)
        let original = try encode(remote)
        try store.importData(original, filename: "\(deviceID).plist")
        keychain.failWrites = true
        #expect(throws: PairingStoreError.keychain) { try store.importData(encode(lockdown)) }
        #expect(store.identity?.value == deviceID)
        #expect(keychain.item?.data == original)

        try store.forget()
        try store.forget()
        #expect(store.identity == nil)
        #expect(try store.load() == nil)
    }

    @Test func inboxCopiesAreRemovedEvenWhenValidationOrKeychainFails() throws {
        let files = FileManager.default
        let inbox = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        let inboxCopy = inbox.appending(path: "\(UUID()).rppairing")
        let outsideCopy = URL.temporaryDirectory.appending(path: "\(UUID()).rppairing")
        defer {
            try? files.removeItem(at: inboxCopy)
            try? files.removeItem(at: outsideCopy)
        }
        let keychain = MemoryPairingKeychain()
        let store = PairingStore(keychain: keychain)

        try Data("invalid".utf8).write(to: inboxCopy)
        store.importFile(at: inboxCopy)
        #expect(store.errorMessage == PairingStoreError.invalid.rawValue)
        #expect(!files.fileExists(atPath: inboxCopy.path))

        let valid = try encode(remote)
        keychain.failWrites = true
        try valid.write(to: inboxCopy)
        store.importFile(at: inboxCopy)
        #expect(store.errorMessage == PairingStoreError.keychain.rawValue)
        #expect(!files.fileExists(atPath: inboxCopy.path))

        keychain.failWrites = false
        try valid.write(to: outsideCopy)
        store.importFile(at: outsideCopy)
        #expect(store.errorMessage == nil && keychain.item?.data == valid)
        #expect(files.fileExists(atPath: outsideCopy.path))
    }

    @Test(.enabled(if: simulatorHostHasKeychainAccess(), "The simulator host needs an application identifier entitlement."))
    func simulatorKeychainStoresRawBytesAndDeviceOnlyAccessibility() throws {
        let service = "app.parrot.tests.pairing.\(UUID().uuidString)"
        let keychain = SystemPairingKeychain(service: service)
        defer { try? keychain.remove() }
        let store = PairingStore(keychain: keychain)
        try store.importData(encode(remote))
        let replacement = try encode(lockdown, format: .binary)
        try store.importData(replacement, filename: "\(deviceID).plist")

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #expect(status == errSecSuccess)
        let item = try #require(result as? [String: Any])
        #expect(item[kSecValueData as String] as? Data == replacement)
        #expect(item[kSecAttrAccessible as String] as? String == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(item[kSecAttrSynchronizable as String] as? Bool != true)
        #expect(try PairingStore(keychain: keychain).load()?.udid == deviceID)

        try store.forget()
        #expect(try keychain.read() == nil)
    }
}
