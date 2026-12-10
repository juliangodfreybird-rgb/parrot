import Foundation
import Testing
import Security
@testable import ParrotCore
@testable import ParrotInstallerModel

@Test func installerProtocolDecodesFragmentedAndBatchedFrames() throws {
    var stream = InstallEventStream()
    #expect(try stream.append(Data(#"{"type":"progr"#.utf8)).isEmpty)
    let completion = """
        ess","step":"sign","percent":65}
        {"type":"need_2fa","can_submit":true,"sms":true,"retry":false,"numbers":["14",null]}
        {"type":"need_device_choice","options":["USB iPhone 1234…5678"]}
        {"type":"need_team_choice","options":["Personal Team AB…CD"]}
        {"type":"error","code":"no_device"}

        """
    #expect(try stream.append(Data(completion.utf8)) == [
        .progress(step: "sign", percent: 65),
        .needVerification(canSubmit: true, sms: true, retry: false, numbers: ["14", nil]),
        .needDeviceChoice(["USB iPhone 1234…5678"]),
        .needTeamChoice(["Personal Team AB…CD"]),
        .error("no_device"),
    ])
    let device = String(repeating: "a", count: 64)
    let scope = String(repeating: "b", count: 64)
    let done = """
        {"type":"done","device":"\(device)","scope":"\(scope)","expires":100,"pairing":"ready"}

        """
    #expect(try stream.append(Data(done.utf8)) == [
        .done(target: InstallTarget(device: device, scope: scope),
              expires: Date(timeIntervalSince1970: 100), pairing: "ready")
    ])
    try stream.finish()
}

@Test func installerProtocolRejectsTruncatedInvalidAndOversizedFrames() throws {
    var truncated = InstallEventStream()
    _ = try truncated.append(Data(#"{"type":"done""#.utf8))
    #expect(throws: InstallProtocolError.self) { try truncated.finish() }

    var invalid = InstallEventStream()
    #expect(throws: InstallProtocolError.self) {
        try invalid.append(Data("{\"type\":\"progress\",\"step\":\"sign\",\"percent\":101}\n".utf8))
    }

    var oversized = InstallEventStream()
    #expect(throws: InstallProtocolError.self) {
        try oversized.append(Data(repeating: 32, count: 16_385))
    }
}

@Test func renewalRespectsExpiryRetryConsentAndVerification() {
    let expiry = Date(timeIntervalSince1970: 1_000_000)
    let target = InstallTarget(device: "phone", scope: "team")
    var renewal = InstallRenewal(target: target, expires: expiry, enabled: true)
    let due = expiry.addingTimeInterval(-48 * 3_600)
    #expect(!renewal.shouldAttempt(at: due.addingTimeInterval(-1)))
    #expect(renewal.shouldAttempt(at: due))
    #expect(renewal.daysRemaining(at: due) == 2)
    renewal.lastAttempt = due
    #expect(!renewal.shouldAttempt(at: due.addingTimeInterval(899)))
    #expect(renewal.shouldAttempt(at: due.addingTimeInterval(900)))
    #expect(renewal.shouldRemind(at: due))
    renewal.lastReminder = due
    #expect(!renewal.shouldRemind(at: due.addingTimeInterval(86_399)))
    #expect(renewal.shouldRemind(at: due.addingTimeInterval(86_400)))
    #expect(renewal.daysRemaining(at: due.addingTimeInterval(86_400)) == 1)
    #expect(renewal.daysRemaining(at: expiry.addingTimeInterval(86_400)) == 0)
    renewal.needsSignIn = true
    #expect(!renewal.shouldAttempt(at: expiry))
    #expect(renewal.shouldRemind(at: expiry))
    let disabled = InstallRenewal(target: target, expires: expiry, enabled: false)
    #expect(!disabled.shouldAttempt(at: expiry))
    #expect(!disabled.shouldRemind(at: expiry))
}

@Test func installerKeychainOptInUpdatesAndRemovesOnlyTheSelectedPhone() throws {
    let keychain = MockInstallKeychain()
    let store = InstallCredentialStore(keychain: keychain)
    let first = InstallTarget(device: "first", scope: "team")
    let second = InstallTarget(device: "second", scope: "team")
    let account = InstallCredentials(email: "example@example.invalid", password: "fixture")
    let changed = InstallCredentials(email: account.email, password: "updated fixture")
    #expect(try store.load(for: first) == nil)
    try store.update(account, for: first, remember: true)
    try store.update(account, for: second, remember: true)
    try store.update(changed, for: first, remember: true)
    #expect(try store.load(for: first) == changed)
    try store.update(changed, for: first, remember: false)
    #expect(try store.load(for: first) == nil)
    #expect(try store.load(for: second) == account)
    keychain.failure = true
    #expect(throws: MockInstallKeychain.Failure.self) {
        try store.update(changed, for: second, remember: false)
    }
}

private final class MockInstallKeychain: InstallKeychain {
    enum Failure: Error { case unavailable }

    var values: [String: Data] = [:]
    var failure = false
    var reads = 0

    func read(account: String) throws -> Data? {
        reads += 1
        return values[account]
    }
    func write(_ data: Data, account: String) throws { values[account] = data }
    func remove(account: String) throws {
        if failure { throw Failure.unavailable }
        values.removeValue(forKey: account)
    }
}

@Suite @MainActor
struct InstallerModelTests {
    private let phone = InstallTarget(device: "phone", scope: "team")
    private let expiry = Date(timeIntervalSince1970: 1_000_000)
    private let saved = InstallCredentials(email: "saved@example.invalid", password: "saved fixture")

    @Test(arguments: [true, false])
    func deviceRequestPreservesTypedSignInAndRemember(_ remember: Bool) throws {
        let renewal = InstallRenewal(target: phone, expires: expiry, enabled: false, address: "phone.local")
        try withInstaller(records: [renewal]) { model, _, _ in
            model.show()
            model.email = "typed@example.invalid"
            model.password = "typed fixture"
            model.setRemember(remember)
            model.stagePairing = false
            model.address = "edited.local"

            model.show(targetDevice: phone.device)

            #expect(model.email == "typed@example.invalid")
            #expect(model.password == "typed fixture")
            #expect(model.remember == remember)
            #expect(!model.stagePairing)
            #expect(model.address == "edited.local")
            #expect(model.savedAddress == "phone.local")
            #expect(model.renewing)
        }
    }

    @Test func deviceRequestKeepsTheSelectedPhoneAndRefillsAnEmptyField() throws {
        let first = InstallRenewal(target: phone, expires: expiry, enabled: true, address: "phone.local")
        let other = InstallTarget(device: "other", scope: "team")
        let second = InstallRenewal(target: other, expires: expiry.addingTimeInterval(-1), enabled: true)
        try withInstaller(records: [first, second]) { model, store, _ in
            try store.update(saved, for: phone, remember: true)
            model.show()
            model.show(targetDevice: other.device)

            #expect(model.savedAddress == "phone.local")
            #expect(model.email == saved.email)
            #expect(model.password == saved.password)

            model.password = ""
            model.show(targetDevice: phone.device)
            #expect(model.password == saved.password)

            model.email = "different@example.invalid"
            model.password = ""
            model.show(targetDevice: phone.device)
            #expect(model.email == "different@example.invalid")
            #expect(model.password.isEmpty)
        }
    }

    @Test func disabledRenewalStartsWithRememberOn() throws {
        let renewal = InstallRenewal(target: phone, expires: expiry, enabled: false)
        try withInstaller(records: [renewal]) { model, store, _ in
            try store.update(saved, for: phone, remember: true)
            model.show(targetDevice: phone.device)

            #expect(model.renewing)
            #expect(model.remember)
            #expect(model.email.isEmpty)
            #expect(model.password.isEmpty)
            #expect(try store.load(for: phone) == saved)
        }
    }

    @Test func successfulInstallSavesAndEnablesRenewalAfterTurningRememberBackOn() throws {
        let renewal = InstallRenewal(target: phone, expires: expiry, enabled: true)
        try withInstaller(records: [renewal]) { model, store, defaults in
            try store.update(saved, for: phone, remember: true)
            model.show(targetDevice: phone.device)

            model.setRemember(false)
            #expect(try store.load(for: phone) == nil)
            let disabledData = try #require(defaults.data(forKey: "iphoneInstallRenewals"))
            #expect(try JSONDecoder().decode([InstallRenewal].self, from: disabledData).first?.enabled == false)

            model.setRemember(true)
            model.recordInstall(target: phone, account: saved, expires: expiry.addingTimeInterval(604_800),
                                remember: model.remember, automatic: false, pairing: "ready", address: nil)

            #expect(try store.load(for: phone) == saved)
            let installedData = try #require(defaults.data(forKey: "iphoneInstallRenewals"))
            #expect(try JSONDecoder().decode([InstallRenewal].self, from: installedData).first?.enabled == true)
            model.show(targetDevice: phone.device)
            #expect(model.progress == 100)
        }
    }

    private func withInstaller(
        records: [InstallRenewal],
        _ run: (InstallerModel, InstallCredentialStore, UserDefaults) throws -> Void
    ) throws {
        let suite = "InstallerModelTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(records), forKey: "iphoneInstallRenewals")
        let store = InstallCredentialStore(keychain: MockInstallKeychain())
        let model = InstallerModel(defaults: defaults, credentials: store, clearRenewalNotifications: { _ in })
        try run(model, store, defaults)
    }
}

@Test func helperPinRejectsReplacedBytes() {
    let pin = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    #expect(InstallSafety.matchesPin(Data("abc".utf8), expected: pin))
    #expect(!InstallSafety.matchesPin(Data("substitute".utf8), expected: pin))
    #expect(!InstallSafety.matchesPin(Data("abc".utf8), expected: ""))
}

@Test(arguments: ["verification_required", "two_factor_failed", "apple_rejected_credentials",
                  "apple_refused_request", "unexpected_exit"])
func accountReservationSurvivesLostResultAndAuthRefusal(_ code: String) throws {
    let now = Date()
    let first = InstallSafety.accountKey(" Example@example.invalid ")
    let second = InstallSafety.accountKey("example@example.invalid")
    var budget = InstallRetryBudget()
    let reserved = budget.reserve(at: now, expired: false)
    #expect(reserved)
    let stored = try JSONEncoder().encode([first: budget])
    var recovered = try #require(JSONDecoder().decode([String: InstallRetryBudget].self, from: stored)[second])
    let restarted = recovered.reserve(at: now.addingTimeInterval(3_600), expired: false)
    #expect(!restarted)
    recovered.finish(code: code, expired: false)
    #expect(recovered.manualOnly)
}

@Test func expiredAndTransientRenewalsHaveBoundedBudgets() {
    let now = Date()
    var expired = InstallRetryBudget()
    let expiredReservation = expired.reserve(at: now, expired: true)
    #expect(expiredReservation)
    expired.finish(code: "profile_not_extended", expired: true)
    #expect(expired.manualOnly)

    var ordinary = InstallRetryBudget()
    let ordinaryReservation = ordinary.reserve(at: now, expired: false)
    #expect(ordinaryReservation)
    #expect(ordinary.retryAfter == now.addingTimeInterval(900))
    ordinary.finish(code: "portal_unconfirmed", expired: false)
    let ordinaryRetry = ordinary.reserve(at: now.addingTimeInterval(900), expired: false)
    #expect(ordinaryRetry)
    #expect(ordinary.retryAfter == now.addingTimeInterval(4_500))
    ordinary.finish(code: "portal_unconfirmed", expired: false)
    #expect(ordinary.manualOnly)
    ordinary.normalize(at: now.addingTimeInterval(-86_400))
    #expect(ordinary.retryAfter == now.addingTimeInterval(-86_400 + 3_600))
    #expect(ordinary.attempts == 2)
    #expect(ordinary.manualOnly)
}

@Test func keychainReadIsNoninteractiveAndUsesMigratedService() {
    let query = SystemInstallKeychain.readQuery(for: "fixture")
    #expect(query[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String)
    #expect(query[kSecAttrService] as? String == "app.parrot.Parrot.installer.v2")
}

@Test func disabledRenewalNeverReadsAndRemovalCanBeRetried() throws {
    let keychain = MockInstallKeychain()
    let store = InstallCredentialStore(keychain: keychain)
    let phone = InstallTarget(device: "phone", scope: "team")
    let account = InstallCredentials(email: "fixture@example.invalid", password: "synthetic")
    try store.update(account, for: phone, remember: true)
    keychain.failure = true
    #expect(throws: MockInstallKeychain.Failure.self) { try store.remove(for: phone) }
    #expect(try store.load(for: phone, enabled: false) == nil)
    #expect(keychain.reads == 0)
    keychain.failure = false
    try store.remove(for: phone)
    #expect(try store.load(for: phone) == nil)
}

@Test func trailingFrameCannotHideTerminalError() throws {
    let terminal = Data("{\"version\":1,\"type\":\"error\",\"code\":\"verification_required\"}\n".utf8)
    let extensionFrame = Data("{\"version\":2,\"type\":\"future\"}\n".utf8)
    for split in 0...terminal.count {
        var stream = InstallEventStream()
        stream.receive(terminal.prefix(split))
        let first = try stream.next()
        if split == terminal.count {
            #expect(first == .error("verification_required"))
        } else {
            #expect(first == nil)
            stream.receive(terminal.dropFirst(split) + extensionFrame)
            let event = try stream.next()
            #expect(event == .error("verification_required"))
            #expect(throws: InstallProtocolError.self) { try stream.next() }
        }
    }
}

@Test func forwardClockJumpCannotAdvanceRenewalWindow() {
    let now = Date(timeIntervalSince1970: 10_000)
    let target = InstallTarget(device: "fixture", scope: "team")
    let renewal = InstallRenewal(target: target, expires: now.addingTimeInterval(172_860), enabled: true)
    let jumped = now.addingTimeInterval(86_400)
    #expect(!renewal.shouldAttempt(at: InstallSafety.renewalTime(wall: jumped, startedAt: now,
                                                                elapsed: .seconds(59))))
    #expect(renewal.shouldAttempt(at: InstallSafety.renewalTime(wall: jumped, startedAt: now,
                                                               elapsed: .seconds(60))))
}

@Test func installerAddressAcceptsOnlyIPAddressesAndHostnames() {
    for address in ["100.64.0.10", "2001:db8::1", "fe80::1%en0", "fe80::1%12", "phone", "iphone-1.example."] {
        #expect(InstallAddress.isValid(address))
    }
    for address in [
        "", " phone", "phone\n", "https://phone", "phone:62078", "100.64.0.10:62078",
        "[2001:db8::1]", "fe80::1%", "fe80::1%en0%1", "fe80::1%4294967296", "192.0.2.1%en0", "phone/path", "user@phone", "-phone",
        "phone-", "phone..local", "_phone.local", "999.1.2.3", "☎.local", "::1\0other",
        String(repeating: "a", count: 64),
    ] {
        #expect(!InstallAddress.isValid(address))
    }
    #expect(InstallAddress.normalize("  phone.example  ") == "phone.example")
}

@Test func installerRenewalAddressRoundTripsAndIsOptionalForExistingRecords() throws {
    let legacy = Data(#"{"target":{"device":"fixture-device","scope":"fixture-scope"},"expires":0,"enabled":true,"needsSignIn":false}"#.utf8)
    var renewal = try JSONDecoder().decode(InstallRenewal.self, from: legacy)
    #expect(renewal.address == nil)
    renewal.address = "phone.example"
    let encoded = try JSONEncoder().encode(renewal)
    #expect(try JSONDecoder().decode(InstallRenewal.self, from: encoded) == renewal)
}

@Test func installerMapsAResetToItsSpecificRecoveryMessage() throws {
    let event = try JSONDecoder().decode(InstallEvent.self, from: Data(#"{"type":"error","code":"address_reset"}"#.utf8))
    guard case .error(let code) = event else {
        Issue.record("Expected an installer error")
        return
    }
    #expect(InstallAddress.connectionErrorMessage(for: code) ==
        "Your iPhone refused the connection. Make sure it's on the same Wi-Fi as this Mac (VPNs like Tailscale don't work).")
    #expect(InstallAddress.connectionErrorMessage(for: "address_unreachable").contains("unlocked"))
}

@Test func installerDistinguishesFailedUSBPreflightFromSuccessfulDeviceDiscovery() throws {
    var stream = InstallEventStream()
    #expect(try stream.append(Data(("""
        {"type":"progress","step":"device","percent":10}
        {"type":"error","code":"device_locked"}
        """ + "\n").utf8)) == [.progress(step: "device", percent: 10), .error("device_locked")])
    #expect(try stream.append(Data(("""
        {"type":"progress","step":"device","percent":10}
        {"type":"progress","step":"sign_in","percent":25}
        """ + "\n").utf8)) == [.progress(step: "device", percent: 10), .progress(step: "sign_in", percent: 25)])
}
