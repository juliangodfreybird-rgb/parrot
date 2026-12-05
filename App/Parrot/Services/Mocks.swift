import Foundation
import ParrotCore

actor MockTunnelProvider: TunnelProvider {
    private(set) var status: TunnelStatus = .notInstalled
    private(set) var connectedAt: ContinuousClock.Instant?
    nonisolated let statusUpdates: AsyncStream<TunnelStatus>
    private let updates: AsyncStream<TunnelStatus>.Continuation

    init() {
        (statusUpdates, updates) = AsyncStream.makeStream()
    }

    func start() async throws(ParrotError) {
        guard status == .notInstalled else { return }
        publish(.starting)
        try? await Task.sleep(for: .milliseconds(800))
        publish(.awaitingApproval)
    }

    nonisolated func openApprovalSettings() {
        Task { await simulateApproval() }
    }

    private func simulateApproval() async {
        guard status == .awaitingApproval else { return }
        publish(.starting)
        try? await Task.sleep(for: .milliseconds(750))
        connectedAt = .now
        publish(.running)
    }

    func recheckHealth() {}

    func stop() {
        connectedAt = nil
        publish(.notInstalled)
    }

    private func publish(_ value: TunnelStatus) {
        status = value
        updates.yield(value)
    }
}

actor MockLocationService: LocationService {
    nonisolated let events: AsyncStream<EngineEvent>
    private let eventFeed: AsyncStream<EngineEvent>.Continuation
    private let tunnel: MockTunnelProvider
    private let phone = PhoneSummary(udid: "demo-iphone", name: "Demo iPhone", iosVersion: "18.6")
    private var developerModeAvailableAt: ContinuousClock.Instant?
    private var toolsPrepared = false
    private var heldCoordinate: Coordinate?
    private let generation = UUID()
    private var requestID = 0
    private var closed = false

    init(tunnel: MockTunnelProvider) {
        self.tunnel = tunnel
        (events, eventFeed) = AsyncStream.makeStream()
    }

    func devices() async throws(ParrotError) -> [PhoneSummary] {
        guard let connectedAt = await tunnel.connectedAt,
              connectedAt.duration(to: .now) >= .seconds(2) else { return [] }
        return [phone]
    }

    func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness {
        let connectedAt = await tunnel.connectedAt
        let paired = connectedAt.map { $0.duration(to: .now) >= .seconds(5) } ?? false
        let developerMode = developerModeAvailableAt.map { $0 <= .now } ?? false
        guard udid == phone.udid, try await !devices().isEmpty else {
            throw ParrotError(code: "no_device", message: "Connect your iPhone with a cable and unlock it.")
        }
        return DeviceReadiness(phone: phone, paired: paired,
                               developerModeEnabled: paired ? developerMode : nil,
                               developerToolsMounted: developerMode ? toolsPrepared : nil,
                               tunnelAvailable: connectedAt != nil)
    }

    func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        guard try await readiness(udid: udid).paired else {
            throw ParrotError(code: "not_trusted", message: "Tap Trust on your iPhone to continue.")
        }
        try? await Task.sleep(for: .milliseconds(500))
        if developerModeAvailableAt == nil {
            developerModeAvailableAt = .now.advanced(by: .seconds(5))
        }
    }

    func prepareDeveloperTools(udid: String,
                               progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        guard try await readiness(udid: udid).developerModeEnabled == true else {
            throw ParrotError(code: "developer_mode_off", message: "Turn on Developer Mode on your iPhone first.")
        }
        progress(nil)
        try? await Task.sleep(for: .milliseconds(450))
        for step in 1...10 {
            try? await Task.sleep(for: .milliseconds(230))
            progress(Double(step) / 10)
        }
        toolsPrepared = true
    }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        guard try await readiness(udid: udid).isReady else {
            throw ParrotError(code: "not_ready", message: "Finish setting up your iPhone first.")
        }
        try? await Task.sleep(for: .milliseconds(650))
        guard !closed else { throw ParrotError(code: "engine_crashed", message: "The demo helper stopped.") }
        heldCoordinate = coordinate
        requestID += 1
        return LocationSessionID(generation: generation, requestID: requestID)
    }

    func clearLocation(udid: String) async throws(ParrotError) {
        _ = try await readiness(udid: udid)
        try? await Task.sleep(for: .milliseconds(450))
        heldCoordinate = nil
    }

    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) -> Bool {
        closed = true
        heldCoordinate = nil
        eventFeed.finish()
        return true
    }
}
