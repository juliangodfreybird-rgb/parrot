#if !targetEnvironment(simulator)
import Foundation
import IDevice
import ParrotCore

/// Opaque C handles are accessed only from the owning DeviceLink's worker thread.
final class IDeviceFFI: DeviceFFI, @unchecked Sendable {
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var imageMounter: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var simulation: OpaquePointer?
    private var pairingForMount: PairingFile?

    init() {
        LoopbackEndpoint.startWiFiMonitoring()
    }

    func connect(pairing: PairingFile) throws(DeviceLinkError) {
        guard !pairing.data.isEmpty else { throw .needsPairing }
        idevice_set_global_timeout(8)
        switch pairing.kind {
        case .rppairing: try connectRemotePairing(pairing)
        case .lockdown: try connectLockdown(pairing)
        }
        guard adapter != nil, handshake != nil else { throw .connectionLost }
        pairingForMount = pairing
    }

    private func connectRemotePairing(_ pairing: PairingFile) throws(DeviceLinkError) {
        var record: OpaquePointer?
        let parse = pairing.data.withUnsafeBytes { bytes in
            rp_pairing_file_from_bytes(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count), &record)
        }
        defer { if let record { rp_pairing_file_free(record) } }
        try check(parse, step: "Parse pairing record", category: .pairing, otherwise: .needsPairing)
        guard let record else { throw .needsPairing }

        let port = try RemotePairingDiscovery(deviceID: pairing.udid).port()
        try LoopbackEndpoint.checkConnection(port: port)
        ParrotLog.write(.connection, "Creating rppairing tunnel and RSD handshake")
        let result = LoopbackEndpoint.withAddress(port: port) { address, length in
            tunnel_create_rppairing(address, length, "Parrot", record, nil, nil, &adapter, &handshake)
        }
        try check(result, step: "Create rppairing tunnel and RSD handshake", includeMessage: true,
                  otherwise: .failure("Parrot couldn’t open a secure connection to this iPhone. Check LocalDevVPN and the pairing file, then try again."))
    }

    private func connectLockdown(_ pairing: PairingFile) throws(DeviceLinkError) {
        var record: OpaquePointer?
        let parse = pairing.data.withUnsafeBytes { bytes in
            idevice_pairing_file_from_bytes(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count), &record)
        }
        defer { if let record { idevice_pairing_file_free(record) } }
        try check(parse, step: "Parse pairing record", category: .pairing, otherwise: .needsPairing)
        guard let parsedRecord = record else { throw .needsPairing }
        try LoopbackEndpoint.checkConnection(port: UInt16(LOCKDOWN_PORT))

        // In idevice 0.1.68, the provider consumes the pairing record only on success.
        var provider: OpaquePointer?
        let result = LoopbackEndpoint.withAddress(port: UInt16(LOCKDOWN_PORT)) { address, _ in
            idevice_tcp_provider_new(address, parsedRecord, "Parrot", &provider)
        }
        if result == nil { record = nil }
        defer { if let provider { idevice_provider_free(provider) } }
        try check(result, step: "Create lockdown provider", category: .pairing, otherwise: .needsPairing)
        guard let provider else { throw .needsPairing }
        ParrotLog.write(.connection, "Creating lockdown tunnel and RSD handshake")
        try check(tunnel_create_usb(provider, &adapter, &handshake),
                  step: "Create lockdown tunnel and RSD handshake", category: .connection, includeMessage: true,
                  otherwise: .failure("Parrot couldn’t open the iPhone’s developer tunnel. Check the pairing file and try again."))
    }

    func developerModeEnabled() throws(DeviceLinkError) -> Bool {
        try check(image_mounter_connect_rsd(adapter, handshake, &imageMounter),
                  step: "Connect to image mounter over RSD", category: .ddi,
                  otherwise: .failure("Parrot couldn’t reach the iPhone’s developer image service. Check Developer Mode and try again."))
        var enabled: Int32 = 0
        try check(image_mounter_query_developer_mode_status(imageMounter, &enabled),
                  step: "Query Developer Mode", category: .connection,
                  otherwise: .failure("Parrot couldn’t check Developer Mode on this iPhone."))
        ParrotLog.write(.connection, "Developer Mode enabled: \(enabled != 0)")
        return enabled != 0
    }

    func developerImageMounted() throws(DeviceLinkError) -> Bool {
        ParrotLog.write(.ddi, "Looking up personalized developer disk image")
        var signature: UnsafeMutablePointer<UInt8>?
        var length = 0
        let error = takeError(image_mounter_lookup_image(imageMounter, "Personalized", &signature, &length),
                              step: "Lookup personalized image", category: .ddi, includeMessage: true)
        defer { if let signature { idevice_data_free(signature, UInt(length)) } }
        if error == nil, length > 0 {
            ParrotLog.write(.ddi, "Personalized developer disk image is mounted")
            return true
        }

        if let failure = error?.mappedError { throw failure }

        // Xcode can mount the image as a cryptex. In that case the RSD
        // developer service is a second way to recognize an existing mount.
        return try developerServiceAvailable()
    }

    private func developerServiceAvailable() throws(DeviceLinkError) -> Bool {
        var hasInstruments = false
        try check(rsd_service_available(handshake, "com.apple.instruments.dtservicehub", &hasInstruments),
                  step: "Check RSD developer service", category: .ddi,
                  otherwise: .failure("Parrot couldn’t check the developer disk image."))
        ParrotLog.write(.ddi, "RSD developer service available: \(hasInstruments)")
        return hasInstruments
    }

    func mountDeveloperImage() throws(DeviceLinkError) {
        ParrotLog.write(.ddi, "Loading local DDI files for personalized mount")
        let directory = DDIDownloader.directory
        let files = DDIDownloader.cacheFilesLock.withLock {
            (read(DDIDownloader.imageName, in: directory),
             read(DDIDownloader.trustCacheName, in: directory),
             read(DDIDownloader.manifestName, in: directory))
        }
        guard case let (image?, trustCache?, manifest?) = files else { throw .imageUnavailable }

        guard let pairingForMount else { throw .imageUnavailable }
        let chipID = try uniqueChipID()

        ParrotLog.write(.ddi, "Mounting personalized developer disk image")
        let error = image.withUnsafeBytes { imageBytes in
            trustCache.withUnsafeBytes { trustBytes in
                manifest.withUnsafeBytes { manifestBytes in
                    image_mounter_mount_personalized_rsd(
                        imageMounter, adapter, handshake,
                        imageBytes.bindMemory(to: UInt8.self).baseAddress, imageBytes.count,
                        trustBytes.bindMemory(to: UInt8.self).baseAddress, trustBytes.count,
                        manifestBytes.bindMemory(to: UInt8.self).baseAddress, manifestBytes.count,
                        nil, chipID
                    )
                }
            }
        }
        if let failure = takeError(error, step: "Mount personalized developer disk image",
                                   category: .ddi, includeMessage: true) {
            // An existing mount can race with this attempt. Check a fresh RSD snapshot.
            do {
                try refreshDeveloperTunnel(pairing: pairingForMount)
                if try developerServiceAvailable() { return }
            } catch {
                ParrotLog.failure(.connection, "IDeviceFFI.mountDeveloperImage", error)
                // The refresh and service check log their failures. Report the original mount error.
            }
            throw failure.mapped(otherwise: .imageUnavailable)
        }
        ParrotLog.write(.ddi, "Mount personalized developer disk image succeeded")
        try refreshDeveloperTunnel(pairing: pairingForMount)
    }

    private func refreshDeveloperTunnel(pairing: PairingFile) throws(DeviceLinkError) {
        // RSD advertises a snapshot of the services when the tunnel is opened.
        ParrotLog.write(.ddi, "Reopening tunnel to refresh RSD services after mount")
        disconnect()
        try connect(pairing: pairing)
        guard try developerModeEnabled() else { throw .needsDeveloperMode }
    }

    private func uniqueChipID() throws(DeviceLinkError) -> UInt64 {
        var lockdown: OpaquePointer?
        defer { if let lockdown { lockdownd_client_free(lockdown) } }
        try check(lockdownd_connect_rsd(adapter, handshake, &lockdown),
                  step: "Connect to lockdown over RSD for image personalization", category: .ddi, otherwise: .imageUnavailable)
        var value: plist_t?
        defer { if let value { plist_free(value) } }
        try check(lockdownd_get_value(lockdown, "UniqueChipID", nil, &value),
                  step: "Query chip ID for image personalization", category: .ddi, otherwise: .imageUnavailable)
        guard let value else { throw .imageUnavailable }
        var chipID: UInt64 = 0
        plist_get_uint_val(value, &chipID)
        guard chipID != 0 else { throw .imageUnavailable }
        return chipID
    }

    private func read(_ name: String, in directory: URL) -> Data? {
        do {
            let data = try Data(contentsOf: directory.appending(path: name), options: .mappedIfSafe)
            guard !data.isEmpty else {
                ParrotLog.write(.ddi, "DDI file \(name) is empty", level: .error)
                return nil
            }
            ParrotLog.write(.ddi, "Loaded DDI file \(name)")
            return data
        } catch {
            ParrotLog.write(.ddi, "Could not read DDI file \(name): \(ParrotLog.errorCode(error))", level: .error)
            return nil
        }
    }

    func openLocationSimulation() throws(DeviceLinkError) {
        pairingForMount = nil
        if let imageMounter { image_mounter_free(imageMounter) }
        imageMounter = nil
        closeLocationSimulation()
        try check(remote_server_connect_rsd(adapter, handshake, &remoteServer),
                  step: "Connect to location service over RSD", category: .location,
                  otherwise: .failure("Parrot couldn’t open the iPhone’s location service. Reconnect in Setup."))
        try check(location_simulation_new(remoteServer, &simulation),
                  step: "Open location simulation", category: .location,
                  otherwise: .failure("Parrot couldn’t start iPhone location simulation. Reconnect in Setup."))
    }

    func setLocation(_ coordinate: Coordinate) throws(DeviceLinkError) {
        guard let simulation else { throw .connectionLost }
        try check(location_simulation_set(simulation, coordinate.latitude, coordinate.longitude),
                  step: "Set simulated location", category: .location,
                  otherwise: .connectionLost)
    }

    func clear() throws(DeviceLinkError) {
        guard let simulation else { throw .connectionLost }
        try check(location_simulation_clear(simulation),
                  step: "Clear simulated location", category: .location,
                  otherwise: .connectionLost)
    }

    private func closeLocationSimulation() {
        if let simulation { location_simulation_free(simulation) }
        if let remoteServer { remote_server_free(remoteServer) }
        simulation = nil
        remoteServer = nil
    }

    func disconnect() {
        closeLocationSimulation()
        if let imageMounter { image_mounter_free(imageMounter) }
        if let handshake { rsd_handshake_free(handshake) }
        if let adapter {
            _ = takeError(adapter_close(adapter), step: "Close developer tunnel", category: .connection)
            adapter_free(adapter)
        }
        imageMounter = nil
        handshake = nil
        adapter = nil
        pairingForMount = nil
    }

    private func check(
        _ error: UnsafeMutablePointer<IdeviceFfiError>?,
        step: String,
        category: ParrotLog.Category = .connection,
        includeMessage: Bool = false,
        otherwise fallback: DeviceLinkError,
    ) throws(DeviceLinkError) {
        if let error = takeError(error, step: step, category: category, includeMessage: includeMessage) {
            throw error.mapped(otherwise: fallback)
        }
        ParrotLog.write(category, "\(step) succeeded")
    }

    private func takeError(
        _ error: UnsafeMutablePointer<IdeviceFfiError>?,
        step: String,
        category: ParrotLog.Category,
        includeMessage: Bool = false
    ) -> IDeviceFailure? {
        guard let error else { return nil }
        defer { idevice_error_free(error) }
        let message = error.pointee.message.map { String(cString: $0) } ?? ""
        let code = "\(step) failed, idevice code \(error.pointee.code), subcode \(error.pointee.sub_code)"
        // Pairing parsers and other payload-reading operations report codes only.
        let detail = includeMessage ? ParrotLog.safeMessage(message) : nil
        ParrotLog.write(category, [code, detail].compactMap { $0 }.joined(separator: ": "), level: .error)
        return IDeviceFailure(message: message.lowercased())
    }
}

#endif

struct IDeviceFailure {
    let message: String

    func mentions(_ fragments: [String]) -> Bool {
        fragments.contains { message.contains($0) }
    }

    func mapped(otherwise fallback: DeviceLinkError) -> DeviceLinkError {
        mappedError ?? fallback
    }

    var mappedError: DeviceLinkError? {
        if mentions(["developermodenotenabled", "developer mode is disabled", "developer mode is not enabled"]) {
            return .needsDeveloperMode
        }
        if mentions(["invalidhostid", "invalid host", "userdeniedpairing",
                     "pair-verify", "pairing data contained error", "pairingdialogresponsepending"]) {
            return .needsPairing
        }
        if mentions(["devicelocked", "passwordprotected", "device is locked"]) {
            return .failure("Unlock this iPhone and try again.")
        }
        if mentions(["closed", "broken pipe", "connection reset", "not connected", "noestablishedconnection",
                     "connection refused", "timed out", "timeout", "eof", "connection aborted", "channel canceled"]) {
            return .connectionLost
        }
        return nil
    }
}
