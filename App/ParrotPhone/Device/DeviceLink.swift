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
        case .needsPairing: "Import a valid pairing file for this iPhone in Setup."
        case .needsDeveloperMode: "Turn on Developer Mode in Settings > Privacy & Security, restart this iPhone, then reconnect."
        case .imageUnavailable: "Parrot couldn’t mount the developer disk image. Prepare this iPhone for development in Xcode on your Mac, then reconnect."
        case .invalidCoordinate: "Choose a valid latitude and longitude."
        case .connectionLost: "The connection to this iPhone was lost. Check LocalDevVPN and reconnect in Setup."
        case .failure(let message): message
        }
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
        try Task.checkCancellation()
        guard !preparing else { throw DDIDownloader.Failure.busy }
        preparing = true
        defer { preparing = false }
        ParrotLog.write(.connection, "Connecting with \(pairing.kind) pairing")
        closeTunnel()
        publish(.disconnected)
        do throws(DeviceLinkError) {
            try ffi.connect(pairing: pairing)
            tunnelOpen = true
        } catch {
            failConnection(error)
            throw error
        }
        try await prepareLocationSimulation()
    }

    func ensureDeveloperImageMounted() async throws {
        guard tunnelOpen else {
            ParrotLog.write(.ddi, "Cannot prepare DDI: developer tunnel is disconnected", level: .error)
            throw DeviceLinkError.disconnected
        }
        guard !preparing else { throw DDIDownloader.Failure.busy }
        preparing = true
        defer { preparing = false }
        try await prepareLocationSimulation()
    }

    private func prepareLocationSimulation() async throws {
        guard status != .ready else { return }
        do {
            guard try ffi.developerModeEnabled() else { throw DeviceLinkError.needsDeveloperMode }
            if try !ffi.developerImageMounted() {
                try await prepareImage { fraction in await self.publishDownloadProgress(fraction) }
                let revision = await imageDownloader?.cacheRevision
                try Task.checkCancellation()
                guard tunnelOpen else { throw CancellationError() }
                publish(.mountingImage)
                do {
                    try ffi.mountDeveloperImage()
                    guard try ffi.developerImageMounted() else { throw DeviceLinkError.imageUnavailable }
                } catch {
                    if let revision { await imageDownloader?.invalidateCache(afterMountUsing: revision) }
                    throw error
                }
            }
            try ffi.openLocationSimulation()
            publish(.ready)
        } catch {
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

    func setLocation(_ coordinate: Coordinate) throws {
        try Task.checkCancellation()
        guard (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else {
            ParrotLog.write(.location, "Set location rejected: invalid coordinate", level: .error)
            throw DeviceLinkError.invalidCoordinate
        }
        try performLocationCommand("Set location") { () throws(DeviceLinkError) in try ffi.setLocation(coordinate) }
    }

    func clear() throws {
        try performLocationCommand("Clear location") { () throws(DeviceLinkError) in try ffi.clear() }
    }

    private func performLocationCommand(_ step: String, _ command: () throws(DeviceLinkError) -> Void) throws(DeviceLinkError) {
        guard status == .ready else {
            ParrotLog.write(.location, "\(step) rejected: device disconnected", level: .error)
            throw .disconnected
        }
        do {
            try command()
        } catch {
            ParrotLog.write(.location, "\(step) failed: \(error.localizedDescription)", level: .error)
            closeTunnel()
            publish(error.status)
            throw error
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
