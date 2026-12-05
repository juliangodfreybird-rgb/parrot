import Foundation
import ParrotCore
import Testing
@testable import ParrotAppModel

@MainActor
@Suite final class AppModelTests {
    private let first = PhoneSummary(udid: "first", name: "First iPhone", iosVersion: "18.6")
    private let second = PhoneSummary(udid: "second", name: "Second iPhone", iosVersion: "18.6")
    private let pin = MapPin(coordinate: Coordinate(latitude: 1, longitude: 2), name: "Test pin")
    private let placesFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".build")
        .appendingPathComponent(UUID().uuidString)

    deinit { try? FileManager.default.removeItem(at: placesFile) }

    @Test func timedOutFirstSetRetainsTheCleanupPhoneAfterDisconnectAndSelectionChange() async throws {
        let (model, service, _) = try await makeModel()
        await service.queueSet(.failure(ParrotError(code: "timed_out", message: "Timed out.")))
        await model.teleport(to: pin.coordinate)
        #expect(model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)))
        #expect(model.restoreUnavailable == nil)

        await service.setPhones([second])
        await model.checkAgain()
        #expect(model.selectedPhone == second)
        #expect(model.teleportUnavailable == "Restore the real location on First iPhone before using another iPhone.")

        await service.failNextClear()
        await model.restoreRealLocation()
        #expect(model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)))
        #expect(model.restoreUnavailable == nil)

        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid, first.udid])
        #expect(model.spoofState == .idle)
    }

    @Test func previousGenerationAndSetLossDoNotInvalidateTheReplacement() async throws {
        let (model, service, _) = try await makeModel()
        let old = LocationSessionID(generation: UUID(), requestID: 1)
        let current = LocationSessionID(generation: UUID(), requestID: 2)
        await service.queueSet(.success(current), emitting: [
            .engineStopped(generation: old.generation),
            .sessionLost(udid: first.udid, session: old, reason: "Previous channel closed."),
            .sessionLost(udid: first.udid, session: LocationSessionID(generation: current.generation, requestID: 1),
                         reason: "Previous set lost its channel."),
        ])
        await model.teleport(to: pin.coordinate)
        #expect(model.spoofState == .holding(HeldLocation(pin: pin, phone: first), current))
        #expect(model.restoreUnavailable == nil)

        await service.emit(.engineStopped(generation: current.generation))
        try await waitUntil { model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)) }
        #expect(model.restoreUnavailable == nil)
    }

    @Test func sessionLossForTheCompletedSetKeepsRestoreAvailable() async throws {
        let (model, service, _) = try await makeModel()
        let session = LocationSessionID(generation: UUID(), requestID: 1)
        await service.queueSet(.success(session), emitting: [
            .sessionLost(udid: first.udid, session: session, reason: "USB disconnected."),
        ])
        await model.teleport(to: pin.coordinate)
        try await waitUntil { model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)) }
        #expect(model.restoreUnavailable == nil)
    }

    @Test func quittingPassesTheUnconfirmedTargetAndReportsFailedCleanup() async throws {
        let (model, service, _) = try await makeModel()
        await service.queueSet(.failure(ParrotError(code: "engine_crashed", message: "Helper stopped.")))
        await model.teleport(to: pin.coordinate)
        await service.failShutdown()
        let deadline = ContinuousClock.now + .seconds(8)
        #expect(await !model.shutdown(deadline: deadline))
        #expect(await service.shutdownTarget == first.udid)
        #expect(await service.shutdownDeadline == deadline)
        #expect(model.spoofState == .restoring(HeldLocation(pin: pin, phone: first)))
    }

    @Test func missingDeviceTunnelRechecksHealthAndReconnectStartsTheTunnel() async throws {
        let (model, service, tunnel) = try await makeModel()
        await service.setTunnelAvailable(false)
        await model.checkAgain()
        #expect(model.connectionNeedsReconnect)
        #expect(await tunnel.healthChecks == 1)
        await service.setTunnelAvailable(true)
        await model.startConnection()
        #expect(await tunnel.starts == 1)
        #expect(!model.connectionNeedsReconnect)
        #expect(model.readiness?.isReady == true)
    }

    private func makeModel() async throws -> (AppModel, TestLocationService, TestTunnelProvider) {
        let service = TestLocationService(phones: [first])
        let tunnel = TestTunnelProvider()
        let model = AppModel(locationService: service, tunnel: tunnel, places: PlacesStore(file: placesFile))
        model.startListening()
        try await waitUntil { model.connectionReady }
        await model.checkAgain()
        model.selectedPin = pin
        try #require(model.teleportUnavailable == nil)
        return (model, service, tunnel)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}

private actor TestLocationService: LocationService {
    nonisolated let events: AsyncStream<EngineEvent>
    private let feed: AsyncStream<EngineEvent>.Continuation
    private var phones: [PhoneSummary]
    private var tunnelAvailable = true
    private var setOutcome: Result<LocationSessionID, ParrotError>?
    private var setEvents: [EngineEvent] = []
    private var clearFails = false
    private var shutdownSucceeds = true
    private(set) var clearTargets: [String] = []
    private(set) var shutdownTarget: String?
    private(set) var shutdownDeadline: ContinuousClock.Instant?

    init(phones: [PhoneSummary]) {
        self.phones = phones
        (events, feed) = AsyncStream.makeStream()
    }

    func devices() -> [PhoneSummary] { phones }
    func setPhones(_ phones: [PhoneSummary]) { self.phones = phones }
    func setTunnelAvailable(_ available: Bool) { tunnelAvailable = available }

    func readiness(udid: String) throws(ParrotError) -> DeviceReadiness {
        guard let phone = phones.first(where: { $0.udid == udid }) else {
            throw ParrotError(code: "device_disconnected", message: "Phone disconnected.")
        }
        return DeviceReadiness(phone: phone, paired: true, developerModeEnabled: true,
                               developerToolsMounted: true, tunnelAvailable: tunnelAvailable)
    }

    func prepareDeveloperTools(udid: String, progress: @escaping @Sendable (Double?) -> Void) {}
    func revealDeveloperModeOption(udid: String) {}

    func queueSet(_ outcome: Result<LocationSessionID, ParrotError>, emitting events: [EngineEvent] = []) {
        setOutcome = outcome
        setEvents = events
    }

    func emit(_ event: EngineEvent) { feed.yield(event) }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        for event in setEvents { emit(event) }
        await Task.yield()
        guard let setOutcome else { throw ParrotError(code: "test", message: "Missing set result.") }
        return try setOutcome.get()
    }

    func failNextClear() { clearFails = true }
    func clearLocation(udid: String) throws(ParrotError) {
        clearTargets.append(udid)
        if clearFails {
            clearFails = false
            throw ParrotError(code: "device_disconnected", message: "Phone disconnected.")
        }
    }

    func failShutdown() { shutdownSucceeds = false }
    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) -> Bool {
        shutdownTarget = udid
        shutdownDeadline = deadline
        feed.finish()
        return shutdownSucceeds
    }
}

private actor TestTunnelProvider: TunnelProvider {
    let status: TunnelStatus = .running
    nonisolated let statusUpdates = AsyncStream<TunnelStatus> { _ in }
    private(set) var healthChecks = 0
    private(set) var starts = 0

    func start() { starts += 1 }
    func recheckHealth() { healthChecks += 1 }
    func stop() {}
    nonisolated func openApprovalSettings() {}
}
