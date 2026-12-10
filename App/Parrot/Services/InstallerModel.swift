import AppKit
import Foundation
import Observation
import ParrotCore
import UserNotifications

@MainActor
@Observable
final class InstallerModel {
    enum Prompt: Equatable {
        case verification(canSubmit: Bool, sms: Bool, retry: Bool, numbers: [String?])
        case choice(title: String, options: [String])
    }

    var presented = false
    var email = ""
    var password = ""
    private(set) var remember = true
    var stagePairing = true
    var address = ""
    private(set) var savedAddress = ""
    private(set) var renewing = false
    private(set) var busy = false
    private(set) var prompt: Prompt?
    private(set) var status = ""
    private(set) var progress = 0
    private(set) var cancelling = false
    private(set) var deletionError = false
    private(set) var uncertainInstall = false
    private(set) var confirmedDeviceRestart = false
    let canAcceptCredentials = InstallSafety.disableCoreDumps()

    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var shuttingDown = false
    @ObservationIgnored private let clockStart = ContinuousClock.now
    @ObservationIgnored private let wallStart = Date()
    @ObservationIgnored private var clockObserver: NSObjectProtocol?
    @ObservationIgnored private let budgetsKey = "iphoneInstallAccountBudgets"
    @ObservationIgnored private let uncertainKey = "iphoneInstallAwaitingReconciliation"
    @ObservationIgnored private var manualNotifications: Set<String> = []
    @ObservationIgnored private var budgets: [String: InstallRetryBudget] = [:]
    @ObservationIgnored private var accountCooldowns: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var attemptCooldowns: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var reminderCooldowns: [String: ContinuousClock.Instant] = [:]

    @ObservationIgnored private var probe: InstallProbe?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let credentials: InstallCredentialStore
    @ObservationIgnored private let clearRenewalNotifications: (String) -> Void
    @ObservationIgnored private let addressKey = "iphoneInstallAddress"
    @ObservationIgnored private let recordsKey = "iphoneInstallRenewals"
    @ObservationIgnored private var records: [InstallRenewal] = []
    @ObservationIgnored private var selectedTarget: InstallTarget?
    @ObservationIgnored private var pendingTargetDevice: String?

    init(defaults: UserDefaults = .standard, credentials: InstallCredentialStore = InstallCredentialStore(),
         clearRenewalNotifications: @escaping (String) -> Void = { device in
             UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [device])
             UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [device])
         }) {
        self.defaults = defaults
        self.credentials = credentials
        self.clearRenewalNotifications = clearRenewalNotifications
        if let data = defaults.data(forKey: recordsKey),
           let saved = try? JSONDecoder().decode([InstallRenewal].self, from: data) {
            records = saved
        }
        uncertainInstall = defaults.bool(forKey: uncertainKey)
        if let data = defaults.data(forKey: budgetsKey) {
            // A damaged budget cannot safely authorize an automatic sign-in.
            if let saved = try? JSONDecoder().decode([String: InstallRetryBudget].self, from: data) {
                budgets = saved
            } else {
                for index in records.indices { records[index].needsSignIn = true }
            }
        }
        normalizeTimestamps()
    }

    func show(targetDevice: String? = nil) {
        if busy {
            pendingTargetDevice = targetDevice
            presented = true
            return
        }
        if presented {
            guard progress < 100, let targetDevice,
                  let record = records.first(where: { $0.target.device == targetDevice }),
                  selectedTarget == nil || selectedTarget == record.target else { return }
            if selectedTarget == nil {
                selectedTarget = record.target
                renewing = true
                let addressWasEdited = address != savedAddress
                savedAddress = record.address ?? ""
                if !addressWasEdited { address = savedAddress }
            }
            fillSavedSignIn(for: record)
            return
        }

        // "Install on iPhone…" names no device: reuse the most recently installed iPhone's saved sign-in.
        let record = if let targetDevice {
            records.first { $0.target.device == targetDevice }
        } else {
            records.filter(\.enabled).max { $0.expires < $1.expires }
        }
        selectedTarget = record?.target
        savedAddress = if let record {
            record.address ?? ""
        } else {
            defaults.string(forKey: addressKey) ?? ""
        }
        address = savedAddress
        deletionError = false
        email = ""
        password = ""
        remember = true
        if let record { fillSavedSignIn(for: record) }
        stagePairing = record == nil
        renewing = record != nil
        progress = 0
        status = canAcceptCredentials ? "" : "Parrot couldn’t protect installer credentials on this Mac."
        presented = true
    }

    private func fillSavedSignIn(for record: InstallRenewal) {
        guard canAcceptCredentials, email.isEmpty || password.isEmpty,
              let saved = try? credentials.load(for: record.target, enabled: record.enabled) else { return }
        if email.isEmpty { email = saved.email }
        if password.isEmpty, InstallSafety.accountKey(email) == InstallSafety.accountKey(saved.email) {
            password = saved.password
        }
    }

    func dismiss() {
        if busy { cancel(); return }
        password = ""
        presented = false
    }

    var normalizedAddress: String { InstallAddress.normalize(address) }

    var addressIsValid: Bool {
        normalizedAddress.isEmpty || InstallAddress.isValid(normalizedAddress)
    }

    func saveAddress() {
        guard !busy, addressIsValid else { return }
        savedAddress = normalizedAddress
        address = savedAddress
        let value = savedAddress.isEmpty ? nil : savedAddress
        if let target = selectedTarget, let index = records.firstIndex(where: { $0.target == target }) {
            records[index].address = value
            saveRecords()
        } else {
            defaults.set(value, forKey: addressKey)
        }
    }

    var canStartManual: Bool {
        guard canAcceptCredentials, !busy, prompt == nil, progress < 100,
              !shuttingDown, !password.isEmpty, addressIsValid,
              !uncertainInstall || confirmedDeviceRestart else { return false }

        let appleID = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if appleID.wholeMatch(of: /[^@\s]+@[^@\s.]+(?:\.[^@\s.]+)+/) != nil {
            return true
        }
        let phoneNumber = appleID.filter { !" ().-".contains($0) }
        return phoneNumber.wholeMatch(of: /\+?[0-9]{7,15}/) != nil
    }

    func startManual() {
        guard canStartManual else { return }
        saveAddress()
        let previous: InstallCredentials? = if remember,
            let record = records.first(where: { $0.target == selectedTarget }) {
            try? credentials.load(for: record.target, enabled: record.enabled)
        } else {
            nil
        }
        let priorKey = previous.flatMap {
            InstallSafety.accountKey($0.email) == InstallSafety.accountKey(email) ? $0.accountKey : nil
        }
        let account = InstallCredentials(email: email, password: password, accountKey: priorKey)
        password = ""
        let remember = remember
        let target = selectedTarget
        let pair = stagePairing
        if !remember, let target {
            disableRenewal(for: target)
        }
        if remember {
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        }
        launch(account: account, target: target, automatic: false, remember: remember, pair: pair,
               address: savedAddress.isEmpty ? nil : savedAddress)
    }

    func select(_ index: Int) {
        respond(InstallAnswer(type: "select", index: index))
    }

    func verify(_ action: String, code: String? = nil, index: Int? = nil) {
        respond(InstallAnswer(type: "verify", index: index, action: action, code: code))
    }

    private func respond(_ answer: InstallAnswer) {
        guard let probe, prompt != nil else { return }
        do {
            try probe.send(answer)
            prompt = nil
        } catch {
            cancel()
            status = Self.message("unexpected_exit")
        }
    }

    func cancel() {
        guard busy, !cancelling else { return }
        cancelling = true
        prompt = nil
        status = "Cancelling the iPhone installer…"
        probe?.requestCancellation()
    }

    func shutdown(deadline: ContinuousClock.Instant) async {
        shuttingDown = true
        polling?.cancel()
        polling = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
        cancel()
        while busy && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func confirmDeviceRestart() {
        guard !busy else { return }
        confirmedDeviceRestart = true
        status = "Parrot will check the iPhone before signing in."
    }

    func setRemember(_ value: Bool) {
        remember = value
        if !value, let selectedTarget { disableRenewal(for: selectedTarget) }
    }

    func removeSavedCredentials() {
        guard !busy, let selectedTarget else { return }
        remember = false
        password = ""
        disableRenewal(for: selectedTarget)
    }

    @discardableResult
    private func setUncertain(_ value: Bool) -> Bool {
        uncertainInstall = value
        confirmedDeviceRestart = false
        defaults.set(value, forKey: uncertainKey)
        return defaults.synchronize()
    }

    private func normalizeTimestamps() {
        let now = Date()
        let monotonic = ContinuousClock.now
        for index in records.indices {
            records[index].lastAttempt = records[index].lastAttempt.map { min($0, now) }
            records[index].lastReminder = records[index].lastReminder.map { min($0, now) }
            let record = records[index]
            let device = record.target.device
            if attemptCooldowns[device] == nil, let date = record.lastAttempt {
                attemptCooldowns[device] = monotonic + .seconds(max(0, 900 + date.timeIntervalSince(now)))
            }
            if reminderCooldowns[device] == nil, let date = record.lastReminder {
                reminderCooldowns[device] = monotonic + .seconds(max(0, 86_400 + date.timeIntervalSince(now)))
            }
        }
        for key in budgets.keys {
            budgets[key]?.normalize(at: now)
            if accountCooldowns[key] == nil, let date = budgets[key]?.retryAfter {
                accountCooldowns[key] = monotonic + .seconds(max(0, date.timeIntervalSince(now)))
            }
        }
        saveRecords()
        saveBudgets()
    }

    @discardableResult
    private func saveBudgets() -> Bool {
        if let data = try? JSONEncoder().encode(budgets) {
            defaults.set(data, forKey: budgetsKey)
            return defaults.synchronize()
        }
        return false
    }

    func startPolling() {
        guard polling == nil, !shuttingDown else { return }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.normalizeTimestamps() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.normalizeTimestamps()
                self?.checkRenewals()
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkRenewals()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private var renewalTime: Date {
        InstallSafety.renewalTime(wall: Date(), startedAt: wallStart,
                                  elapsed: ContinuousClock.now - clockStart)
    }

    private func checkRenewals() {
        guard canAcceptCredentials, !busy, !presented, !shuttingDown, !uncertainInstall else { return }
        let now = renewalTime
        for index in records.indices {
            let record = records[index]
            if record.needsSignIn {
                remind(target: record.target, manual: true)
            }
            guard record.enabled, !record.needsSignIn, record.expires.timeIntervalSince(now) <= 172_800,
                  attemptCooldowns[record.target.device].map({ ContinuousClock.now >= $0 }) != false
            else { continue }
            attemptCooldowns[record.target.device] = ContinuousClock.now + .seconds(900)
            records[index].lastAttempt = now
            saveRecords()
            guard let account = try? credentials.load(for: record.target) else {
                remind(target: record.target)
                continue
            }
            guard let expiry = UInt64(exactly: record.expires.timeIntervalSince1970) else { continue }
            guard let key = account.accountKey else {
                remind(target: record.target, manual: true)
                continue
            }
            var budget = budgets[key] ?? InstallRetryBudget()
            if budget.manualOnly {
                remind(target: record.target, manual: true)
                continue
            }
            guard accountCooldowns[key].map({ ContinuousClock.now >= $0 }) != false else { continue }
            if budget.exhausted(expired: record.expires <= now) {
                budget.lock()
                budgets[key] = budget
                saveBudgets()
                remind(target: record.target, manual: true)
                continue
            }
            launch(account: account, target: record.target, automatic: true, remember: true, pair: false,
                   address: record.address, previousExpiry: expiry)
            return
        }
    }

    private func launch(account: InstallCredentials, target: InstallTarget?, automatic: Bool,
                        remember: Bool, pair: Bool, address: String?, previousExpiry: UInt64? = nil) {
        busy = true
        let accountKey = account.accountKey ?? InstallSafety.accountKey(account.email)
        let expired = previousExpiry.map { Double($0) <= renewalTime.timeIntervalSince1970 } ?? false
        if !automatic {
            var budget = budgets[accountKey] ?? InstallRetryBudget()
            budget.lock()
            budgets[accountKey] = budget
            guard saveBudgets() else {
                busy = false
                status = Self.message("local_storage")
                return
            }
        }
        if automatic {
            selectedTarget = target
            self.address = address ?? ""
            savedAddress = self.address
            email = account.email
            renewing = true
            self.remember = true
        }
        status = "Looking for your iPhone…"
        progress = 0
        prompt = nil
        let probe = InstallProbe()
        self.probe = probe
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
        var initialCredentials: InstallCredentials? = account
        let savedCredentials = !automatic && remember ? account : nil
        let reconcile = !automatic && confirmedDeviceRestart
        task = Task {
            var failure = "unexpected_exit"
            var completed = false
            var sawTerminal = false
            var reserved = false
            var completedAccount: String?
            do {
                let output = probe.events
                guard !cancelling else { throw InstallProtocolError.invalidFrame }
                failure = "installer_integrity"
                try probe.start()
                failure = "unexpected_exit"
                do {
                    guard let start = initialCredentials else { throw InstallProtocolError.invalidFrame }
                    initialCredentials = nil
                    try probe.send(InstallAnswer(type: "start", email: start.email,
                                                 password: start.password, stagePairing: pair,
                                                 automatic: automatic, reconcile: reconcile, target: target, address: address,
                                                 previousExpiry: previousExpiry,
                                                 accountKey: start.accountKey))
                }
                var parser = InstallEventStream()
                consume: for await bytes in output {
                    parser.receive(bytes)
                    while let event = try parser.next() {
                        switch event {
                        case .progress(let step, let percent):
                            if step == "reconciled" || (step == "sign_in" && reconcile) {
                                setUncertain(false)
                            }
                            if step == "sign_in" {
                                if cancelling { break consume }
                                if automatic {
                                    var budget = budgets[accountKey] ?? InstallRetryBudget()
                                    guard budget.reserve(at: Date(), expired: expired) else {
                                        throw InstallProtocolError.invalidFrame
                                    }
                                    budgets[accountKey] = budget
                                    accountCooldowns[accountKey] = ContinuousClock.now
                                        + .seconds(budget.attempts == 1 ? 900 : 3_600)
                                    reserved = true
                                    guard saveBudgets() else {
                                        failure = "local_storage"
                                        throw InstallProtocolError.invalidFrame
                                    }
                                }
                                try probe.send(InstallAnswer(type: "auth_ack"))
                            }
                            if step == "install" {
                                if cancelling { break consume }
                                guard setUncertain(true) else {
                                    failure = "local_storage"
                                    throw InstallProtocolError.invalidFrame
                                }
                                try probe.send(InstallAnswer(type: "install_ack"))
                            }
                            if !cancelling {
                                status = Self.step(step)
                                progress = percent
                            }
                        case .needVerification(let canSubmit, let sms, let retry, let numbers):
                            guard !automatic else { throw InstallProtocolError.invalidFrame }
                            if cancelling { break consume }
                            prompt = .verification(canSubmit: canSubmit, sms: sms, retry: retry, numbers: numbers)
                        case .needDeviceChoice(let options):
                            guard !automatic, !options.isEmpty else { throw InstallProtocolError.invalidFrame }
                            if cancelling { break consume }
                            prompt = .choice(title: "Choose an iPhone", options: options)
                        case .needTeamChoice(let options):
                            guard !automatic, !options.isEmpty else { throw InstallProtocolError.invalidFrame }
                            if cancelling { break consume }
                            prompt = .choice(title: "Choose a Personal Team", options: options)
                        case .done(let installed, let expires, let pairing, let verifiedAccount):
                            guard target == nil || installed == target, let verifiedAccount,
                                  !automatic || verifiedAccount == accountKey
                            else { throw InstallProtocolError.invalidFrame }
                            let toSave = savedCredentials.map {
                                InstallCredentials(email: $0.email, password: $0.password, accountKey: verifiedAccount)
                            }
                            completedAccount = verifiedAccount
                            recordInstall(target: installed, account: toSave, expires: expires,
                                          remember: remember, automatic: automatic, pairing: pairing, address: address)
                            setUncertain(false)
                            completed = true
                            sawTerminal = true
                            break consume
                        case .error(let code):
                            failure = code
                            if code == "reconciliation_required" { setUncertain(true) }
                            sawTerminal = true
                            break consume
                        }
                    }
                }
                if !sawTerminal { try parser.finish() }
            } catch {
                if !FileManager.default.isExecutableFile(atPath: Bundle.main.bundlePath + "/Contents/Helpers/parrot-install-probe") {
                    failure = "installer_missing"
                }
            }
            initialCredentials = nil
            if !completed { probe.requestCancellation() }
            await probe.close(cancel: !completed)
            deadlineTask?.cancel()
            deadlineTask = nil
            let wasCancelled = cancelling
            cancelling = false
            self.probe = nil
            task = nil
            prompt = nil
            busy = false
            if completed && automatic && reserved {
                budgets[accountKey]?.finish(code: "done", expired: expired)
                saveBudgets()
            }
            if let completedAccount, !automatic {
                budgets.removeValue(forKey: accountKey)
                budgets[completedAccount] = InstallRetryBudget()
                accountCooldowns[completedAccount] = nil
                if let target = selectedTarget { manualNotifications.remove(target.device) }
                saveBudgets()
            }
            if !completed {
                status = wasCancelled ? "Installation cancelled." : Self.message(failure)
                if automatic, let target {
                    if reserved { budgets[accountKey]?.finish(code: failure, expired: expired) }
                    saveBudgets()
                    if ["installer_integrity", "installer_missing"].contains(failure),
                       let index = records.firstIndex(where: { $0.target == target }) {
                        records[index].needsSignIn = true
                        saveRecords()
                    }
                    remind(target: target, manual: budgets[accountKey]?.manualOnly == true
                           || ["installer_integrity", "installer_missing"].contains(failure))
                }
            }
            if let device = pendingTargetDevice {
                pendingTargetDevice = nil
                show(targetDevice: device)
            }
        }
    }

    func recordInstall(target: InstallTarget, account: InstallCredentials?, expires: Date,
                       remember: Bool, automatic: Bool, pairing: String, address: String?) {
        var keychainFailure = false
        if !automatic {
            do {
                if let account { try credentials.update(account, for: target, remember: true) }
                else { try credentials.remove(for: target) }
                deletionError = false
            } catch {
                keychainFailure = true
                deletionError = !remember
            }
        }
        records.removeAll { $0.target.device == target.device }
        records.append(InstallRenewal(target: target, expires: expires, enabled: remember && !keychainFailure,
                                      address: address))
        saveRecords()
        clearRenewalNotifications(target.device)
        selectedTarget = target
        renewing = true
        progress = 100
        status = switch pairing {
        case "ready": "Parrot is installed. Open it on your iPhone to finish pairing."
        case "usb_required": "Parrot is installed. Use USB to transfer the pairing file, or import a pairing file in Parrot on your iPhone."
        case "failed": "Parrot is installed. Pairing didn’t finish. Open Parrot on your iPhone to import a pairing file."
        default: "Parrot is installed through \(expires.formatted(date: .abbreviated, time: .shortened))."
        }
        if keychainFailure {
            status += remember
                ? " Keychain couldn’t save your credentials. Automatic renewal is off."
                : " Keychain couldn’t remove your previously saved credentials. Automatic renewal is off."
        }
    }

    private func disableRenewal(for target: InstallTarget) {
        guard let index = records.firstIndex(where: { $0.target == target }) else { return }
        let record = records[index]
        records[index] = InstallRenewal(target: target, expires: record.expires, enabled: false, address: record.address)
        saveRecords()
        clearRenewalNotifications(target.device)
        do {
            try credentials.remove(for: target)
            deletionError = false
        } catch {
            deletionError = true
        }
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: recordsKey)
        }
    }

    private func remind(target: InstallTarget, manual: Bool = false) {
        let now = renewalTime
        guard let index = records.firstIndex(where: { $0.target == target }),
              records[index].enabled,
              records[index].expires.timeIntervalSince(now) <= 172_800,
              manual || reminderCooldowns[target.device].map({ ContinuousClock.now >= $0 }) != false
        else { return }
        if manual && manualNotifications.contains(target.device) { return }
        if manual { manualNotifications.insert(target.device) }
        reminderCooldowns[target.device] = ContinuousClock.now + .seconds(86_400)
        let days = records[index].daysRemaining(at: now)
        let deadline = days == 1 ? "1 day" : "\(days) days"
        records[index].lastReminder = now
        saveRecords()
        let content = UNMutableNotificationContent()
        content.title = "Renew Parrot"
        content.body = manual ? "Automatic renewal paused. Open Parrot and sign in to renew." : days == 0
            ? "Parrot on your iPhone has expired — plug in your iPhone and click Renew."
            : "Parrot on your iPhone expires in \(deadline) — plug in your iPhone and click Renew."
        content.categoryIdentifier = "PARROT_RENEWAL"
        content.userInfo = ["device": target.device]
        let request = UNNotificationRequest(identifier: target.device, content: content, trigger: nil)
        Task {
            do { try await UNUserNotificationCenter.current().add(request) }
            catch {
                if let index = records.firstIndex(where: { $0.target == target && $0.lastReminder == now }) {
                    manualNotifications.remove(target.device)
                    reminderCooldowns[target.device] = nil
                    records[index].lastReminder = nil
                    saveRecords()
                }
            }
        }
    }

    private static func step(_ value: String) -> String {
        switch value {
        case "device": "Checking your iPhone connection…"
        case "sign_in": "Signing in to Apple…"
        case "profile": "Preparing your Apple development profile…"
        case "sign": "Signing Parrot…"
        case "install": "Installing Parrot on your iPhone…"
        case "pair": "Transferring the pairing file…"
        default: "Working…"
        }
    }

    private static func message(_ code: String) -> String {
        switch code {
        case "reconciliation_required": "Reconnect the same iPhone to check the previous installation."
        case "installer_integrity": "Parrot couldn’t verify the iPhone installer. Reinstall Parrot on this Mac."
        case "installer_missing": "This build is missing the iPhone installer or its bundled app."
        case "no_device": "Connect your iPhone by USB, or make sure it’s unlocked and on the same Wi-Fi as this Mac."
        case "invalid_address": "Enter an IP address or hostname without a port."
        case "address_unreachable", "address_reset": InstallAddress.connectionErrorMessage(for: code)
        case "pair_record_missing": "Pair this iPhone with this Mac over USB first. Unlock the iPhone, open it in Finder and tap Trust if asked."
        case "device_identity_unavailable": "Your iPhone didn’t share its device ID. Install once while connected by USB or on the same Wi-Fi, then save its address for renewal."
        case "device_locked": "Unlock your iPhone and tap Trust if prompted, then try again."
        case "apple_rejected_credentials": "Apple couldn’t sign you in. Check your Apple ID and password."
        case "apple_refused_request": "Apple refused the sign-in request. Try again later."
        case "account_agreement_needed": "Review pending agreements in your Apple Developer account."
        case "account_mismatch": "Use the Apple ID you originally installed Parrot with."
        case "no_personal_team": "Apple didn’t return an active Personal Team for this account."
        case "verification_required", "two_factor_failed": "Apple needs verification. Sign in again with a new code."
        case "anisette_unavailable": "Parrot couldn’t prepare Apple sign-in data on this Mac."
        case "network": "Parrot couldn’t reach Apple. Check your internet connection and try again."
        case "certificate_limit": "Your Personal Team has reached its development certificate limit."
        case "app_id_limit": "Your Personal Team has reached its App ID limit."
        case "portal_unconfirmed": "Apple hasn’t confirmed the provisioning change. Wait a moment and try again."
        case "profile_not_extended": "Apple hasn’t issued a profile with a later expiry yet."
        case "provisioning_failed": "Parrot couldn’t prepare a development profile for this iPhone."
        case "local_storage": "Parrot couldn’t open installer storage. Close other Parrot installers and try again."
        case "signing_keychain": "Parrot couldn’t access its signing identity in Keychain."
        case "signing_failed": "Parrot couldn’t verify or sign the bundled iPhone app."
        case "install_failed": "Your iPhone didn’t confirm the install. Check that it’s unlocked and Developer Mode is on."
        default: "The iPhone installer stopped before it could finish. Try again."
        }
    }
}
