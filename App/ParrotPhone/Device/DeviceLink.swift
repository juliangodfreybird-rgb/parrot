import Foundation
import ParrotCore

enum DeviceLinkStatus: Equatable, Sendable {
    case disconnected
    case needsVPN
    case needsPairing
    case needsDeveloperMode
    case mountingImage
    case ready
    case error(String)

    var message: String {
        switch self {
        case .disconnected: DeviceLinkError.disconnected.localizedDescription
        case .needsVPN: DeviceLinkError.needsVPN.localizedDescription
        case .needsPairing: DeviceLinkError.needsPairing.localizedDescription
        case .needsDeveloperMode: DeviceLinkError.needsDeveloperMode.localizedDescription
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
    private var listeners: [UUID: AsyncStream<DeviceLinkStatus>.Continuation] = [:]
    private var tunnelOpen = false
    private(set) var status: DeviceLinkStatus = .disconnected

    init(ffi: any DeviceFFI) {
        self.ffi = ffi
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
        closeTunnel()
        publish(.disconnected)
        do throws(DeviceLinkError) {
            try ffi.connect(pairing: pairing)
            tunnelOpen = true
            try prepareLocationSimulation()
        } catch {
            closeTunnel()
            publish(error.status)
            throw error
        }
    }

    func ensureDeveloperImageMounted() async throws {
        guard tunnelOpen else { throw DeviceLinkError.disconnected }
        do throws(DeviceLinkError) {
            try prepareLocationSimulation()
        } catch {
            closeTunnel()
            publish(error.status)
            throw error
        }
    }

    private func prepareLocationSimulation() throws(DeviceLinkError) {
        guard status != .ready else { return }
        guard try ffi.developerModeEnabled() else { throw .needsDeveloperMode }
        if try !ffi.developerImageMounted() {
            publish(.mountingImage)
            try ffi.mountDeveloperImage()
            guard try ffi.developerImageMounted() else { throw .imageUnavailable }
        }
        try ffi.openLocationSimulation()
        publish(.ready)
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        guard (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else { throw DeviceLinkError.invalidCoordinate }
        try performLocationCommand { () throws(DeviceLinkError) in try ffi.setLocation(coordinate) }
    }

    func clear() async throws {
        try performLocationCommand { () throws(DeviceLinkError) in try ffi.clear() }
    }

    private func performLocationCommand(_ command: () throws(DeviceLinkError) -> Void) throws(DeviceLinkError) {
        guard status == .ready else { throw .disconnected }
        do {
            try command()
        } catch {
            switch error {
            case .connectionLost, .needsPairing, .needsVPN, .needsDeveloperMode:
                closeTunnel()
                publish(error.status)
            default:
                break
            }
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
        status = next
        for listener in listeners.values { listener.yield(next) }
    }
}
