import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class IDevicePhoneLocationControl: PhoneLocationControl {
    private(set) var linkStatus: DeviceLinkStatus = .disconnected
    var status: PhoneConnectionStatus { linkStatus == .ready ? .ready : .notConnected }

    var setupMessage: String? {
        switch linkStatus {
        case .ready, .disconnected: nil
        default: linkStatus.message
        }
    }

    var developerModeEnabled: Bool? {
        switch linkStatus {
        case .ready, .mountingImage: true
        case .needsDeveloperMode: false
        default: nil
        }
    }

    private let link: DeviceLink
    private let loadPairing: @MainActor () throws -> PairingFile?
    private let automaticallyResends: Bool
    private let sleep: @Sendable (Duration) async throws -> Void

    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var resendTask: Task<Void, Never>?
    @ObservationIgnored private var pairing: PairingFile?
    @ObservationIgnored private var current: Coordinate?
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

    func reloadPairing() async {
        await withOperation {
            guard !Task.isCancelled else { return }
            do {
                if let file = try loadPairing() {
                    if pairing != file || current == nil { try await open(file) }
                } else {
                    resetSimulation()
                    await link.pairingUnavailable()
                }
            } catch is CancellationError {
                return
            } catch is DeviceLinkError {
                // DeviceLink has already published the reason the connection failed.
                return
            } catch {
                resetSimulation()
                await link.pairingUnavailable(.failure(error.localizedDescription))
            }
        }
    }

    func testConnection() async -> PhoneConnectionStatus {
        await reloadPairing()
        return await link.status == .ready ? .ready : .notConnected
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
            throw CancellationError()
        } catch {
            resetSimulation()
            throw error
        }
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        try await withOperation {
            try Task.checkCancellation()
            try await withReconnect { try await link.setLocation(coordinate) }
            current = coordinate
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
            try await withReconnect { try await link.setLocation(current) }
        }
    }

    func clear() async throws {
        try await withOperation {
            guard current != nil else { return }
            do {
                try await withReconnect { try await link.clear() }
            } catch {
                // Closing the old DVT channel already ended the simulation after a drop.
                guard current == nil else { throw error }
            }
            current = nil
            stopResending()
        }
    }

    func disconnect() async {
        await withOperation {
            resetSimulation()
            await link.disconnect()
        }
    }

    private func withReconnect(_ command: () async throws -> Void) async throws {
        do {
            try await command()
        } catch DeviceLinkError.connectionLost {
            guard let pairing else { throw DeviceLinkError.connectionLost }
            do {
                try await link.connect(pairing: pairing)
                try await command()
            } catch {
                resetSimulation()
                throw error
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
                    if !Task.isCancelled { self?.stopResending() }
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
