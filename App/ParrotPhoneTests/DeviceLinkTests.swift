import Darwin
import CryptoKit
import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

private let pairing = PairingFile(data: Data([1]), kind: .rppairing, udid: "fixture")
private let first = Coordinate(latitude: 37.33, longitude: -122.03)
private let second = Coordinate(latitude: 40.72, longitude: -74)

private final class FakeDeviceFFI: DeviceFFI, @unchecked Sendable {
    enum Call: Equatable {
        case connect(PairingFile.Kind), developerMode, lookup, mount, open, location(Coordinate), clear, close
    }

    private let lock = NSLock()
    private var history: [Call] = []
    private var mounted: Bool
    private var faults: [DeviceLinkError?]
    private var clearFaults: [DeviceLinkError]
    private var openFaults: [DeviceLinkError?]
    private let connectError: DeviceLinkError?
    private let mountError: DeviceLinkError?
    private let mountBecomesVisible: Bool
    private let modeEnabled: Bool
    private var threads: [Thread] = []

    init(mounted: Bool = true, modeEnabled: Bool = true, connectError: DeviceLinkError? = nil,
         mountError: DeviceLinkError? = nil, faults: [DeviceLinkError?] = [],
         clearFaults: [DeviceLinkError] = [], openFaults: [DeviceLinkError?] = [], mountBecomesVisible: Bool = true) {
        self.mounted = mounted
        self.modeEnabled = modeEnabled
        self.connectError = connectError
        self.mountError = mountError
        self.mountBecomesVisible = mountBecomesVisible
        self.faults = faults
        self.clearFaults = clearFaults
        self.openFaults = openFaults
    }

    var calls: [Call] { lock.withLock { history } }
    var usesOneBackgroundThread: Bool {
        lock.withLock {
            guard let thread = threads.first, !thread.isMainThread else { return false }
            return threads.allSatisfy { $0 === thread }
        }
    }
    var writes: [Coordinate] {
        calls.compactMap { if case .location(let point) = $0 { point } else { nil } }
    }

    func connect(pairing: PairingFile) throws(DeviceLinkError) {
        record(.connect(pairing.kind))
        if let connectError { throw connectError }
    }

    func developerModeEnabled() throws(DeviceLinkError) -> Bool {
        record(.developerMode)
        return modeEnabled
    }

    func developerImageMounted() throws(DeviceLinkError) -> Bool {
        record(.lookup)
        return mounted
    }

    func mountDeveloperImage() throws(DeviceLinkError) {
        record(.mount)
        if let mountError { throw mountError }
        mounted = mountBecomesVisible
    }

    func openLocationSimulation() throws(DeviceLinkError) {
        record(.open)
        if !openFaults.isEmpty, let error = openFaults.removeFirst() { throw error }
    }

    func setLocation(_ coordinate: Coordinate) throws(DeviceLinkError) {
        record(.location(coordinate))
        if !faults.isEmpty, let error = faults.removeFirst() { throw error }
    }

    func clear() throws(DeviceLinkError) {
        record(.clear)
        if !clearFaults.isEmpty { throw clearFaults.removeFirst() }
    }
    func disconnect() { record(.close) }

    private func record(_ call: Call) {
        lock.withLock {
            history.append(call)
            threads.append(Thread.current)
        }
    }
}

@Suite struct DeviceLinkTests {
    @Test func publishesMountAndReadyForEachSubscriber() async throws {
        let ffi = FakeDeviceFFI(mounted: false)
        let link = DeviceLink(ffi: ffi, prepareImage: { _ in })
        var firstSubscriber = await link.statuses().makeAsyncIterator()
        var secondSubscriber = await link.statuses().makeAsyncIterator()

        try await link.connect(pairing: pairing)
        try await link.ensureDeveloperImageMounted()
        await link.disconnect()

        for state: DeviceLinkStatus in [.disconnected, .mountingImage, .ready, .disconnected] {
            #expect(await firstSubscriber.next() == state)
            #expect(await secondSubscriber.next() == state)
        }
        #expect(ffi.calls == [.close, .connect(.rppairing), .developerMode, .lookup, .mount, .lookup, .open, .close])
        #expect(ffi.usesOneBackgroundThread)
    }

    @Test func downloadsBeforeMountAndPublishesProgress() async throws {
        let ffi = FakeDeviceFFI(mounted: false)
        let link = DeviceLink(ffi: ffi) { progress in
            #expect(!ffi.calls.contains(.mount))
            await progress(0.42)
        }
        var subscriber = await link.statuses().makeAsyncIterator()

        try await link.connect(pairing: pairing)
        await link.disconnect()
        for state: DeviceLinkStatus in [.disconnected, .downloadingImage(42), .mountingImage, .ready, .disconnected] {
            #expect(await subscriber.next() == state)
        }
        #expect(ffi.usesOneBackgroundThread)
    }

    @Test func reportsDownloadFailureWithoutMounting() async {
        let ffi = FakeDeviceFFI(mounted: false)
        let link = DeviceLink(ffi: ffi) { _ in throw DDIDownloader.Failure.download }

        await #expect(throws: DDIDownloader.Failure.download) { try await link.connect(pairing: pairing) }
        #expect(await link.status == .error(DDIDownloader.Failure.download.localizedDescription))
        #expect(ffi.calls == [.close, .connect(.rppairing), .developerMode, .lookup, .close])
    }

    @Test func lockdownSkipsMountWhenImageIsPresent() async throws {
        let ffi = FakeDeviceFFI()
        let link = DeviceLink(ffi: ffi) { _ in
            Issue.record("A mounted image should skip download")
        }
        try await link.connect(pairing: PairingFile(data: pairing.data, kind: .lockdown, udid: pairing.udid))
        #expect(await link.status == .ready)
        #expect(ffi.calls == [.close, .connect(.lockdown), .developerMode, .lookup, .open])
    }

    @Test(arguments: [DeviceLinkError.needsVPN, .needsPairing, .needsDeveloperMode, .imageUnavailable])
    func reportsSetupFailures(_ error: DeviceLinkError) async {
        let ffi = FakeDeviceFFI(mounted: false, modeEnabled: error != .needsDeveloperMode,
                                connectError: [.needsVPN, .needsPairing].contains(error) ? error : nil,
                                mountError: error == .imageUnavailable ? error : nil)
        let link = DeviceLink(ffi: ffi, prepareImage: { _ in })
        await #expect(throws: error) { try await link.connect(pairing: pairing) }
        #expect(await link.status == error.status)
        #expect(ffi.calls.last == .close)
        #expect(!ffi.calls.contains(.open))
    }

    @Test func reportsMountFailureWhenImageRemainsUnavailable() async {
        let ffi = FakeDeviceFFI(mounted: false, mountBecomesVisible: false)
        let link = DeviceLink(ffi: ffi, prepareImage: { _ in })

        await #expect(throws: DeviceLinkError.imageUnavailable) { try await link.connect(pairing: pairing) }
        #expect(await link.status == DeviceLinkError.imageUnavailable.status)
        #expect(ffi.calls == [.close, .connect(.rppairing), .developerMode, .lookup, .mount, .lookup, .close])
    }

    @Test func failedMountEvictsCacheWithoutRetryingInTheSameAttempt() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let cache = parent.appending(path: "DDI")
        let image = Data([1])
        let manifest = try PropertyListSerialization.data(
            fromPropertyList: ["BuildIdentities": [
                ["Manifest": ["PersonalizedDMG": ["Digest": Data(SHA384.hash(data: image))]]]
            ]], format: .xml, options: 0
        )
        let downloader = DDIDownloader(directory: cache, stagingDirectory: parent.appending(path: "Staging")) {
            _, destination, _ in
            try (destination.lastPathComponent == DDIDownloader.manifestName ? manifest : image).write(to: destination)
        }
        try await downloader.download { _ in }
        let ffi = FakeDeviceFFI(mounted: false, mountError: .imageUnavailable)
        let link = DeviceLink(ffi: ffi, imageDownloader: downloader)

        await #expect(throws: DeviceLinkError.imageUnavailable) { try await link.connect(pairing: pairing) }
        #expect(ffi.calls.filter { $0 == .mount }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func mapsNativeErrorsWithoutShowingRawDetails() {
        #expect(IDeviceFailure(message: "response: invalidhostid").mapped(otherwise: .connectionLost) == .needsPairing)
        #expect(IDeviceFailure(message: "developermodenotenabled").mapped(otherwise: .connectionLost) == .needsDeveloperMode)
        #expect(IDeviceFailure(message: "broken pipe").mapped(otherwise: .imageUnavailable) == .connectionLost)
        #expect(IDeviceFailure(message: "opaque native diagnostic").mapped(otherwise: .imageUnavailable) == .imageUnavailable)
        #expect(DeviceLinkError.needsVPN.localizedDescription.contains("LocalDevVPN"))
        #expect(DeviceLinkError.imageUnavailable.localizedDescription.contains("Xcode"))
    }

    @Test(arguments: [
        ("response: devicelocked", DeviceLinkError.failure("Unlock this iPhone and try again.")),
        ("response: invalidhostid", DeviceLinkError.needsPairing),
        ("response: developermodenotenabled", DeviceLinkError.needsDeveloperMode),
        ("broken pipe", DeviceLinkError.connectionLost),
        ("opaque lookup diagnostic", nil)
    ] as [(String, DeviceLinkError?)])
    func imageLookupSurfacesRecognizedFailures(message: String, expected: DeviceLinkError?) {
        #expect(IDeviceFailure(message: message).mappedError == expected)
    }

    @Test func rejectsInvalidCoordinatesBeforeTheFFI() async throws {
        let ffi = FakeDeviceFFI()
        let link = DeviceLink(ffi: ffi)
        try await link.connect(pairing: pairing)
        await #expect(throws: DeviceLinkError.invalidCoordinate) {
            try await link.setLocation(Coordinate(latitude: .nan, longitude: 0))
        }
        #expect(ffi.writes.isEmpty)
        #expect(await link.status == .ready)
    }
}

private struct ResendClock: Sendable {
    struct Sleep: Sendable {
        let duration: Duration
        let resume: CheckedContinuation<Void, Never>
    }

    let sleeps: AsyncStream<Sleep>
    private let continuation: AsyncStream<Sleep>.Continuation

    init() { (sleeps, continuation) = AsyncStream<Sleep>.makeStream() }

    func sleep(for duration: Duration) async throws {
        await withCheckedContinuation { continuation.yield(Sleep(duration: duration, resume: $0)) }
        try Task.checkCancellation()
    }
}

@Suite @MainActor struct IDevicePhoneLocationControlTests {
    @Test func resendsLatestPointEveryFourSecondsAndStopsOnRestore() async throws {
        let ffi = FakeDeviceFFI()
        let clock = ResendClock()
        let control = IDevicePhoneLocationControl(link: DeviceLink(ffi: ffi), sleep: clock.sleep)
        var intervals = clock.sleeps.makeAsyncIterator()

        try await control.connect(pairing: pairing)
        try await control.setLocation(first)
        let firstInterval = try #require(await intervals.next())
        #expect(firstInterval.duration == .seconds(4))
        #expect(ffi.writes == [first])

        try await control.setLocation(second)
        firstInterval.resume.resume()
        let secondInterval = try #require(await intervals.next())
        #expect(secondInterval.duration == .seconds(4))
        #expect(ffi.writes == [first, second, second])

        try await control.clear()
        secondInterval.resume.resume()
        try await control.resendTick()
        #expect(ffi.writes == [first, second, second])
        #expect(ffi.calls.filter { $0 == .clear }.count == 1)
    }

    @Test func restoreClearsThroughThePhoneSession() async throws {
        let ffi = FakeDeviceFFI()
        let control = IDevicePhoneLocationControl(link: DeviceLink(ffi: ffi), loadPairing: { pairing },
                                                  automaticallyResends: false)
        let locator = FakeLocator()
        let defaults = makeDefaults()
        let model = PhoneSession(control: control, startSpots: StartSpotStore(locator: locator, defaults: defaults),
                               settings: AppSettings(defaults: defaults))

        #expect(await control.testConnection() == .ready)
        let deadline = ContinuousClock.now + .seconds(1)
        while control.status != .ready, ContinuousClock.now < deadline { await Task.yield() }
        try #require(control.status == .ready)
        await model.teleport(to: second, name: nil)
        #expect(model.isFaking)
        await model.restore()
        #expect(!model.isFaking)
        #expect(ffi.calls.suffix(2) == [.location(second), .clear])
    }

    @Test func locationCommandRetryPolicy() {
        #expect(DeviceLinkError.connectionLost.shouldRetryLocationCommand(hasPairing: true, alreadyRetried: false))
        #expect(DeviceLinkError.disconnected.shouldRetryLocationCommand(hasPairing: true, alreadyRetried: false))
        #expect(!DeviceLinkError.connectionLost.shouldRetryLocationCommand(hasPairing: false, alreadyRetried: false))
        #expect(!DeviceLinkError.connectionLost.shouldRetryLocationCommand(hasPairing: true, alreadyRetried: true))
        #expect(!DeviceLinkError.needsVPN.shouldRetryLocationCommand(hasPairing: true, alreadyRetried: false))
    }

    @Test(arguments: [
        (ECONNREFUSED, false, "You're not on Wi-Fi. Turn on Airplane Mode for a moment, keep LocalDevVPN on, then connect again."),
        (ECONNREFUSED, true, "LocalDevVPN isn't connected. If another VPN is on, turn it off, then turn on LocalDevVPN."),
        (ETIMEDOUT, false, "Turn on LocalDevVPN and try connecting again."),
        (ETIMEDOUT, true, "Turn on LocalDevVPN and try connecting again."),
    ])
    func vpnProbeFailureMessages(code: Int32, onWiFi: Bool, message: String) {
        let error = DeviceLinkError.vpnProbeFailure(errno: code, onWiFi: onWiFi)
        #expect(error.localizedDescription == message)
        #expect(error.status.message == message)
    }

    @Test func reconnectsAndRetriesTheLocationCommandOnce() async throws {
        let ffi = FakeDeviceFFI(faults: [nil, .connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)

        try await control.connect(pairing: pairing)
        var statuses = await link.statuses().makeAsyncIterator()
        #expect(await statuses.next() == .ready)
        try await control.setLocation(first)
        try await control.resendTick(at: second)
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(ffi.writes == [first, first, first])
        #expect(await link.status == .ready)
        await control.disconnect()
        #expect(await statuses.next() == .disconnected)
    }

    @Test(arguments: [DeviceLinkError.connectionLost, .disconnected])
    func routeWriteRebuildsTunnelAndRetries(_ error: DeviceLinkError) async throws {
        let ffi = FakeDeviceFFI(faults: [error])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)
        try await control.connect(pairing: pairing)
        let deadline = ContinuousClock.now + .seconds(1)
        while control.status != .ready, ContinuousClock.now < deadline { await Task.yield() }
        try #require(control.status == .ready)
        let service = PhoneLocationService(control: control)
        let phone = PhoneLocationService.udid
        let binding = try await service.bindRouteLocation(udid: phone)

        _ = try await service.setRouteLocation(first, udid: phone, binding: binding,
                                               continuing: nil, onSubmit: { _ in })

        #expect(await service.fenceLocationWrites(udid: phone, binding: binding) == .settled)
        #expect(ffi.calls.suffix(7) == [.location(first), .close, .connect(.rppairing),
                                        .developerMode, .lookup, .open, .location(first)])
        #expect(await link.status == .ready)
    }

    @Test func setupTestReconnectsAfterAnUnconfirmedRouteWrite() async throws {
        let ffi = FakeDeviceFFI(faults: [.connectionLost, .connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, loadPairing: { pairing }, automaticallyResends: false)
        try await control.connect(pairing: pairing)

        await #expect(throws: DeviceLinkError.connectionLost) { try await control.setRouteLocation(first) }
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(await control.testConnection() == .ready)
        #expect(ffi.calls.suffix(5) == [.close, .connect(.rppairing), .developerMode, .lookup, .open])
        #expect(ffi.writes == [first, first])

        try await control.clear()
        #expect(ffi.calls.last == .clear)
    }

    @Test func setupTestSurvivesDismissalAndSharesTheInFlightAttempt() async {
        let ffi = FakeDeviceFFI(mounted: false)
        let (preparations, started) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        let link = DeviceLink(ffi: ffi) { _ in
            started.yield(())
            for await _ in releases { break }
        }
        let control = IDevicePhoneLocationControl(link: link, loadPairing: { pairing }, automaticallyResends: false)
        var preparation = preparations.makeAsyncIterator()
        let firstTest = Task { await control.testConnection() }
        _ = await preparation.next()
        #expect(control.isTestingConnection)
        firstTest.cancel()

        let (joins, joined) = AsyncStream<Void>.makeStream()
        var join = joins.makeAsyncIterator()
        let secondTest = Task {
            joined.yield(())
            return await control.testConnection()
        }
        _ = await join.next()
        release.finish()

        #expect(await firstTest.value == .ready)
        #expect(await secondTest.value == .ready)
        #expect(!control.isTestingConnection)
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 1)
        #expect(ffi.calls.filter { $0 == .open }.count == 1)
    }

    @Test func foregroundCheckProbesHealthyIdleTunnelAndRecoversDeadOne() async throws {
        let ffi = FakeDeviceFFI(openFaults: [nil, nil, .connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)
        try await control.connect(pairing: pairing)

        await control.refreshLocationConnectionAfterBackground()
        #expect(ffi.calls.suffix(2) == [.open, .open])
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 1)

        await control.refreshLocationConnectionAfterBackground()
        #expect(ffi.calls.suffix(6) == [.open, .close, .connect(.rppairing), .developerMode, .lookup, .open])
        #expect(ffi.writes.isEmpty)
        #expect(await link.status == .ready)
    }

    @Test func foregroundCheckRetriesConfirmedHeldPointOnARebuiltTunnel() async throws {
        let ffi = FakeDeviceFFI(faults: [nil, .connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)
        try await control.connect(pairing: pairing)
        try await control.setLocation(first)

        await control.refreshLocationConnectionAfterBackground()

        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(ffi.writes == [first, first, first])
        #expect(await link.status == .ready)
    }

    @Test func restoresAfterADropWithoutReapplyingTheFakeLocation() async throws {
        let ffi = FakeDeviceFFI(clearFaults: [.connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)
        try await control.connect(pairing: pairing)
        try await control.setLocation(first)
        try await control.clear()
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(ffi.calls.filter { $0 == .clear }.count == 2)
        #expect(ffi.writes == [first])
        #expect(await link.status == .ready)
    }

    @Test func failedRetryStopsWithoutAnAdditionalReconnect() async throws {
        let ffi = FakeDeviceFFI(faults: [.connectionLost, .connectionLost])
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link, automaticallyResends: false)
        try await control.connect(pairing: pairing)
        await #expect(throws: DeviceLinkError.connectionLost) { try await control.setLocation(first) }
        await #expect(throws: DeviceLinkError.disconnected) { try await control.resendTick() }
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(ffi.writes == [first, first])
        #expect(await link.status == DeviceLinkError.connectionLost.status)
    }

    @Test func failedRestoreThrowsAndNeverResendsTheOldPoint() async throws {
        let ffi = FakeDeviceFFI(clearFaults: [.connectionLost, .connectionLost])
        let control = IDevicePhoneLocationControl(link: DeviceLink(ffi: ffi), automaticallyResends: false)
        try await control.connect(pairing: pairing)
        try await control.setLocation(first)

        await #expect(throws: DeviceLinkError.connectionLost) { try await control.clear() }
        await #expect(throws: DeviceLinkError.disconnected) { try await control.resendTick(at: first) }
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 2)
        #expect(ffi.calls.filter { $0 == .clear }.count == 2)
        #expect(ffi.writes == [first])

        try await control.clear()
        #expect(ffi.calls.filter { $0 == .connect(.rppairing) }.count == 3)
        #expect(ffi.calls.filter { $0 == .clear }.count == 3)
        #expect(ffi.writes == [first])
    }

    @Test func testingTheConnectionDoesNotReplaceAnActivePairing() async throws {
        @MainActor final class PairingSource { var file = pairing }
        let ffi = FakeDeviceFFI()
        let stored = PairingSource()
        let control = IDevicePhoneLocationControl(link: DeviceLink(ffi: ffi), loadPairing: { stored.file },
                                                  automaticallyResends: false)
        #expect(await control.testConnection() == .ready)
        try await control.setLocation(first)
        #expect(await control.reloadPairing() == false)

        stored.file = PairingFile(data: Data([2]), kind: .lockdown, udid: "replacement")
        #expect(await control.testConnection() == .ready)
        #expect(!ffi.calls.contains(.connect(.lockdown)))
        #expect(ffi.writes == [first, first])
        #expect(await control.reloadPairing())
        #expect(ffi.calls.contains(.connect(.lockdown)))
        await #expect(throws: DeviceLinkError.disconnected) { try await control.resendTick(at: first) }
        #expect(ffi.writes == [first, first])
    }

    @Test func testConnectionReadsPairingAndReportsItMissing() async {
        let ffi = FakeDeviceFFI()
        let link = DeviceLink(ffi: ffi)
        let control = IDevicePhoneLocationControl(link: link)
        #expect(await control.testConnection() == .notConnected)
        #expect(await link.status == .needsPairing)
        #expect(!ffi.calls.contains(.connect(.rppairing)))
    }
}
