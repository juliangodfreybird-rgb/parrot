import Darwin
import Foundation
import ParrotCore

enum DeviceLinkStatus: Equatable, Sendable {
    case disconnected
    case needsVPN
    case needsPairing
    case needsDeveloperMode
    case downloadingImage(Int)
    case mountingImage
    case ready
    case error(String)

    var message: String {
        switch self {
        case .disconnected: DeviceLinkError.disconnected.localizedDescription
        case .needsVPN: DeviceLinkError.needsVPN.localizedDescription
        case .needsPairing: DeviceLinkError.needsPairing.localizedDescription
        case .needsDeveloperMode: DeviceLinkError.needsDeveloperMode.localizedDescription
        case .downloadingImage(let percent): "Downloading developer disk image… \(percent)%"
        case .mountingImage: "Mounting the developer disk image…"
        case .ready: "Ready"
        case .error(let message): message
        }
    }
}

enum DeviceLinkError: LocalizedError, Equatable, Sendable {
    case disconnected
    case needsVPN
    case vpnConnectionRefused(onWiFi: Bool)
    case needsPairing
    case needsDeveloperMode
    case imageUnavailable
    case invalidCoordinate
    case connectionLost
    case failure(String)

    var errorDescription: String? {
        switch self {
        case .disconnected: "Connect to this iPhone in Setup first."
        case .needsVPN: "Turn on LocalDevVPN and try connecting again."
        case .vpnConnectionRefused(onWiFi: false): "You're not on Wi-Fi. Turn on Airplane Mode for a moment, keep LocalDevVPN on, then connect again."
        case .vpnConnectionRefused(onWiFi: true): "LocalDevVPN isn't connected. If another VPN is on, turn it off, then turn on LocalDevVPN."
        case .needsPairing: "Import a valid pairing file for this iPhone in Setup."
        case .needsDeveloperMode: "Turn on Developer Mode in Settings > Privacy & Security, restart this iPhone, then reconnect."
        case .imageUnavailable: "Parrot couldn’t mount the developer disk image. Prepare this iPhone for development in Xcode on your Mac, then reconnect."
        case .invalidCoordinate: "Choose a valid latitude and longitude."
        case .connectionLost: "The connection to this iPhone was lost. Check LocalDevVPN and reconnect in Setup."
        case .failure(let message): message
        }
    }

    static func vpnProbeFailure(errno: Int32, onWiFi: Bool) -> Self {
        errno == ECONNREFUSED ? .vpnConnectionRefused(onWiFi: onWiFi) : .needsVPN
    }

    func shouldRetryLocationCommand(hasPairing: Bool, alreadyRetried: Bool) -> Bool {
        (self == .connectionLost || self == .disconnected) && hasPairing && !alreadyRetried
    }

    var status: DeviceLinkStatus {
        switch self {
        case .disconnected: .disconnected
        case .needsVPN: .needsVPN
        case .needsPairing: .needsPairing
        case .needsDeveloperMode: .needsDeveloperMode
        default: .error(localizedDescription)
        }
    }
}

/// Each shim instance belongs to one link. All calls, including cleanup, run on its worker thread.
protocol DeviceFFI: Sendable {
    func connect(pairing: PairingFile) throws(DeviceLinkError)
    func developerModeEnabled() throws(DeviceLinkError) -> Bool
    func developerImageMounted() throws(DeviceLinkError) -> Bool
    func mountDeveloperImage() throws(DeviceLinkError)
    func openLocationSimulation() throws(DeviceLinkError)
    func setLocation(_ coordinate: Coordinate) throws(DeviceLinkError)
    func clear() throws(DeviceLinkError)
    func disconnect()
}

actor DeviceLink {
    private nonisolated let worker = DeviceWorker()
    nonisolated var unownedExecutor: UnownedSerialExecutor { worker.asUnownedSerialExecutor() }

    private let ffi: any DeviceFFI
    private let prepareImage: @Sendable (@escaping DDIDownloader.Progress) async throws -> Void
    private let imageDownloader: DDIDownloader?
    private var preparing = false
    private var listeners: [UUID: AsyncStream<DeviceLinkStatus>.Continuation] = [:]
    private var tunnelOpen = false
    private(set) var status: DeviceLinkStatus = .disconnected

    init(
        ffi: any DeviceFFI,
        imageDownloader: DDIDownloader = .shared,
        prepareImage: (@Sendable (@escaping DDIDownloader.Progress) async throws -> Void)? = nil
    ) {
        self.ffi = ffi
        self.imageDownloader = prepareImage == nil ? imageDownloader : nil
        self.prepareImage = prepareImage ?? { try await imageDownloader.download(progress: $0) }
    }

    deinit {
        let ffi = self.ffi
        worker.submit { ffi.disconnect() }
        for listener in listeners.values { listener.finish() }
    }

    func statuses() -> AsyncStream<DeviceLinkStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DeviceLinkStatus>.makeStream()
        listeners[id] = continuation
        continuation.yield(status)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id) }
        }
        return stream
    }

    private func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    func connect(pairing: PairingFile) async throws {
        try await connect(pairing: pairing, recovering: false)
    }

    private func connect(pairing: PairingFile, recovering: Bool) async throws {
        try Task.checkCancellation()
        guard !preparing else { throw DDIDownloader.Failure.busy }
        preparing = true
        defer { preparing = false }
        ParrotLog.write(.connection, "Connecting with \(pairing.kind) pairing")
        closeTunnel()
        if !recovering { publish(.disconnected) }
        do throws(DeviceLinkError) {
            try ffi.connect(pairing: pairing)
            tunnelOpen = true
        } catch {
            ParrotLog.failure(.connection, "DeviceLink.connect", error)
            failConnection(error)
            throw error
        }
        try await prepareLocationSimulation(quietly: recovering)
    }

    func ensureDeveloperImageMounted() async throws {
        guard tunnelOpen else {
            ParrotLog.write(.ddi, "Cannot prepare DDI: developer tunnel is disconnected", level: .error)
            throw DeviceLinkError.disconnected
        }
        guard !preparing else { throw DDIDownloader.Failure.busy }
        preparing = true
        defer { preparing = false }
        guard status != .ready else { return }
        try await prepareLocationSimulation(quietly: false)
    }

    private func prepareLocationSimulation(quietly: Bool) async throws {
        do {
            guard try ffi.developerModeEnabled() else { throw DeviceLinkError.needsDeveloperMode }
            if try !ffi.developerImageMounted() {
                try await prepareImage { fraction in
                    if !quietly { await self.publishDownloadProgress(fraction) }
                }
                let revision = await imageDownloader?.cacheRevision
                try Task.checkCancellation()
                guard tunnelOpen else { throw CancellationError() }
                if !quietly { publish(.mountingImage) }
                do {
                    try ffi.mountDeveloperImage()
                    guard try ffi.developerImageMounted() else { throw DeviceLinkError.imageUnavailable }
                } catch {
                    ParrotLog.failure(.connection, "DeviceLink.prepareLocationSimulation", error)
                    if let revision { await imageDownloader?.invalidateCache(afterMountUsing: revision) }
                    throw error
                }
            }
            try ffi.openLocationSimulation()
            publish(.ready)
        } catch {
            ParrotLog.failure(.connection, "DeviceLink.prepareLocationSimulation", error)
            if tunnelOpen {
                if error is CancellationError {
                    disconnect()
                } else {
                    failConnection(error as? DeviceLinkError ?? .failure(error.localizedDescription))
                }
            }
            throw error
        }
    }

    private func publishDownloadProgress(_ fraction: Double) {
        guard tunnelOpen else { return }
        publish(.downloadingImage(Int(fraction * 100)))
    }

    private func failConnection(_ error: DeviceLinkError) {
        ParrotLog.write(.connection, error.localizedDescription, level: .error)
        closeTunnel()
        publish(error.status)
    }

    func checkLocationConnection(pairing: PairingFile, holding coordinate: Coordinate?) async throws {
        try Task.checkCancellation()
        guard !preparing else { throw DDIDownloader.Failure.busy }
        if let coordinate {
            // The location protocol has no ping. Re-send only a confirmed, held fix.
            try await setLocation(coordinate, reconnectWith: pairing)
        } else if status == .ready, tunnelOpen {
            do {
                // Open a fresh location channel over RSD without changing the location.
                try ffi.openLocationSimulation()
            } catch {
                ParrotLog.write(.connection, "Location service probe failed; rebuilding developer tunnel", level: .warning)
                try await connect(pairing: pairing, recovering: true)
            }
        } else {
            ParrotLog.write(.connection, "No active developer tunnel; reconnecting", level: .warning)
            try await connect(pairing: pairing, recovering: true)
        }
    }

    func setLocation(_ coordinate: Coordinate, reconnectWith pairing: PairingFile? = nil) async throws {
        try Task.checkCancellation()
        guard (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else {
            ParrotLog.write(.location, "Set location rejected: invalid coordinate", level: .error)
            throw DeviceLinkError.invalidCoordinate
        }
        try await performLocationCommand("Set location", pairing: pairing) { () throws(DeviceLinkError) in
            try self.ffi.setLocation(coordinate)
        }
    }

    func clear(reconnectWith pairing: PairingFile? = nil) async throws {
        try await performLocationCommand("Clear location", pairing: pairing) { () throws(DeviceLinkError) in
            try self.ffi.clear()
        }
    }

    private func performLocationCommand(
        _ step: String, pairing: PairingFile?, _ command: () throws(DeviceLinkError) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard !preparing else { throw DDIDownloader.Failure.busy }
        var alreadyRetried = false
        if status != .ready || !tunnelOpen {
            guard let pairing else {
                ParrotLog.write(.location, "\(step) rejected: device disconnected", level: .error)
                throw DeviceLinkError.disconnected
            }
            ParrotLog.write(.connection, "No active developer tunnel; reconnecting before \(step)", level: .warning)
            alreadyRetried = true
            try await connect(pairing: pairing, recovering: true)
        }
        while true {
            try Task.checkCancellation()
            do {
                try command()
                if alreadyRetried { ParrotLog.write(.location, "\(step) succeeded after reconnecting") }
                return
            } catch {
                if error.shouldRetryLocationCommand(hasPairing: pairing != nil, alreadyRetried: alreadyRetried),
                   let pairing, !Task.isCancelled {
                    ParrotLog.write(.connection, "\(step) lost connection; rebuilding developer tunnel", level: .warning)
                    alreadyRetried = true
                    try await connect(pairing: pairing, recovering: true)
                    ParrotLog.write(.location, "Retrying \(step) after reconnecting")
                    continue
                }
                ParrotLog.write(.location, "\(step) failed: \(error.localizedDescription)", level: .error)
                closeTunnel()
                publish(error.status)
                throw error
            }
        }
    }

    func disconnect() {
        closeTunnel()
        publish(.disconnected)
    }

    func pairingUnavailable(_ error: DeviceLinkError = .needsPairing) {
        closeTunnel()
        publish(error.status)
    }

    private func closeTunnel() {
        ffi.disconnect()
        tunnelOpen = false
    }

    private func publish(_ next: DeviceLinkStatus) {
        guard next != status else { return }
        switch next {
        case .downloadingImage: break
        default: ParrotLog.write(.connection, "Device status: \(next.message)")
        }
        status = next
        for listener in listeners.values { listener.yield(next) }
    }
}
