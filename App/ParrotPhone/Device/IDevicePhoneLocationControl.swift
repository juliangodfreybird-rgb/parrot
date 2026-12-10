import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class IDevicePhoneLocationControl: PhoneLocationControl {
    private(set) var linkStatus: DeviceLinkStatus = .disconnected
    var status: PhoneConnectionStatus { linkStatus == .ready ? .ready : .notConnected }
    var isTestingConnection: Bool { connectionTest != nil }

    var setupMessage: String? {
        switch linkStatus {
        case .ready, .disconnected: nil
        default: linkStatus.message
        }
    }

    var developerModeEnabled: Bool? {
        switch linkStatus {
        case .ready, .mountingImage, .downloadingImage: true
        case .needsDeveloperMode: false
        default: nil
        }
    }

    private let link: DeviceLink
    private let loadPairing: @MainActor () throws -> PairingFile?
    private let automaticallyResends: Bool
    private let sleep: @Sendable (Duration) async throws -> Void

    private var connectionTest: Task<PhoneConnectionStatus, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var resendTask: Task<Void, Never>?
    @ObservationIgnored private var pairing: PairingFile?
    @ObservationIgnored private var current: Coordinate?
    @ObservationIgnored private var needsRestore = false
    @ObservationIgnored private var operationInProgress = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    init(
        link: DeviceLink,
        loadPairing: @escaping @MainActor () throws -> PairingFile? = { nil },
        automaticallyResends: Bool = true,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    ) {
        self.link = link
        self.loadPairing = loadPairing
        self.automaticallyResends = automaticallyResends
        self.sleep = sleep
        statusTask = Task { [weak self] in
            for await status in await link.statuses() {
                self?.linkStatus = status
            }
        }
    }

    deinit {
        statusTask?.cancel()
        resendTask?.cancel()
    }

    /// Returns true when changing the pairing closed an active simulation.
    func reloadPairing() async -> Bool {
        await withOperation { await refreshPairing() }
    }

    func testConnection() async -> PhoneConnectionStatus {
        if let connectionTest { return await connectionTest.value }
        // The app owns this test so dismissing Setup cannot cancel a tunnel rebuild.
        let test = Task<PhoneConnectionStatus, Never> {
            defer { connectionTest = nil }
            return await withOperation {
                if needsRestore, let pairing {
                    await checkLocationConnection(pairing, reason: "Setup")
                } else {
                    _ = await refreshPairing(testingConnection: true)
                }
                return await link.status == .ready ? .ready : .notConnected
            }
        }
        connectionTest = test
        return await test.value
    }

    func deleteDeveloperImage() async throws {
        try await withOperation { try await DDIDownloader.shared.delete() }
    }

    private func refreshPairing(testingConnection: Bool = false) async -> Bool {
        guard !Task.isCancelled else { return false }
        let file: PairingFile?
        do {
            file = try loadPairing()
        } catch {
            let code = (error as? PairingKeychainFailure).map { String($0.status) } ?? ParrotLog.errorCode(error)
            ParrotLog.write(.pairing, "Could not load pairing record (\(code))", level: .error)
            // Keep an active connection intact if protected storage is temporarily unavailable.
            if !needsRestore {
                resetSimulation()
                await link.pairingUnavailable(.failure(error.localizedDescription))
            }
            return false
        }

        if let file, file == pairing {
            if needsRestore { return false }
            if await link.status == .ready {
                if testingConnection { await checkLocationConnection(file, reason: "Setup") }
                return false
            }
        }
        let endedSimulation = needsRestore
        if endedSimulation {
            resetSimulation()
            await link.disconnect()
        }
        if let file {
            // DeviceLink publishes connection failures for Setup.
            await ParrotLog.optionalAsync(.connection, "IDevicePhoneLocationControl.refreshPairing", operation: { try await open(file) })
        } else {
            resetSimulation()
            await link.pairingUnavailable()
        }
        return endedSimulation
    }

    func connect(pairing: PairingFile) async throws {
        try await withOperation { try await open(pairing) }
    }

    private func open(_ file: PairingFile) async throws {
        try Task.checkCancellation()
        do {
            try await link.connect(pairing: file)
            resetSimulation()
            pairing = file
        } catch is CancellationError {
            ParrotLog.failure(.connection, "IDevicePhoneLocationControl.open", CancellationError())
            throw CancellationError()
        } catch {
            ParrotLog.failure(.connection, "IDevicePhoneLocationControl.open", error)
            resetSimulation()
            throw error
        }
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        try await withOperation {
            try Task.checkCancellation()
            guard coordinate.isValid else { throw DeviceLinkError.invalidCoordinate }
            needsRestore = true
            try await sendLocation(coordinate)
            startResending()
        }
    }

    func resendTick(at _: Coordinate) async throws {
        try await resend(requireSimulation: true)
    }

    func resendTick() async throws {
        try await resend(requireSimulation: false)
    }

    private func resend(requireSimulation: Bool) async throws {
        try await withOperation {
            try Task.checkCancellation()
            guard let current else {
                if requireSimulation { throw DeviceLinkError.disconnected }
                if await link.status != .ready { throw DeviceLinkError.disconnected }
                return
            }
            try await sendLocation(current)
        }
    }

    private func sendLocation(_ coordinate: Coordinate) async throws {
        do {
            try await link.setLocation(coordinate, reconnectWith: pairing)
            current = coordinate
        } catch is CancellationError {
            ParrotLog.failure(.connection, "IDevicePhoneLocationControl.sendLocation", CancellationError())
            throw CancellationError()
        } catch DeviceLinkError.invalidCoordinate {
            ParrotLog.failure(.connection, "IDevicePhoneLocationControl.sendLocation", DeviceLinkError.invalidCoordinate)
            throw DeviceLinkError.invalidCoordinate
        } catch {
            ParrotLog.failure(.connection, "IDevicePhoneLocationControl.sendLocation", error)
            current = nil
            stopResending()
            throw error
        }
    }

    func clear() async throws {
        stopResending()
        try await withOperation {
            stopResending()
            current = nil
            guard needsRestore else { return }
            try await link.clear(reconnectWith: pairing)
            needsRestore = false
        }
    }

    func disconnect() async {
        await withOperation {
            resetSimulation()
            await link.disconnect()
        }
    }

    func refreshLocationConnectionAfterBackground() async {
        await withOperation {
            guard !Task.isCancelled, let pairing else { return }
            await checkLocationConnection(pairing, reason: "Foreground")
        }
    }

    private func checkLocationConnection(_ pairing: PairingFile, reason: String) async {
        ParrotLog.write(.connection, "\(reason) location connection check started")
        do {
            try await link.checkLocationConnection(pairing: pairing, holding: current)
            ParrotLog.write(.connection, "\(reason) location connection check succeeded")
        } catch {
            ParrotLog.failure(.connection, "\(reason) location connection check", error)
            if !(error is CancellationError) {
                current = nil
                stopResending()
            }
        }
    }

    private func startResending() {
        guard automaticallyResends, resendTask == nil else { return }
        resendTask = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do {
                    try await sleep(.seconds(4))
                    try Task.checkCancellation()
                    try await self?.resendTick()
                } catch {
                    if !Task.isCancelled {
                        ParrotLog.write(.keepalive, "Automatic resend failed: \(ParrotLog.errorCode(error))", level: .error)
                        self?.stopResending()
                    }
                    return
                }
            }
        }
    }

    private func stopResending() {
        resendTask?.cancel()
        resendTask = nil
    }

    private func resetSimulation() {
        stopResending()
        current = nil
        needsRestore = false
        pairing = nil
    }

    private func withOperation<Result>(_ operation: () async throws -> Result) async rethrows -> Result {
        if operationInProgress {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            operationInProgress = true
        }
        defer {
            if waiters.isEmpty {
                operationInProgress = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}
