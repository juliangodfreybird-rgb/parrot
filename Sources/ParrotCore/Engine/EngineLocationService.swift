import Foundation

enum RouteWriteSettlement: Equatable, Sendable {
    case settled(AcknowledgedRouteFix?)
    case locationUncertain

    var fence: LocationWriteFence {
        // A caller using only the public fence result cannot publish a recovered fix.
        self == .settled(nil) ? .settled : .locationUncertain
    }
}

protocol RouteWriteReconciling: LocationService {
    func reconcileLocationWrites(udid: String, binding: RouteLocationBinding) async -> RouteWriteSettlement
}

protocol RevocableRouteBinding: LocationService {
    /// Returns nil if the frame was revoked before its first byte was written.
    func bindRouteLocation(
        udid: String, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> RouteLocationBinding?
}

protocol RevocableRouteWriting: LocationService {
    /// Returns nil if the frame was revoked before its first byte was written.
    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID?
}

#if os(macOS)
public final class EngineLocationService: RouteWriteReconciling, RevocableRouteBinding, RevocableRouteWriting {
    private let client: EngineClient

    public init(engineDirectory: URL? = nil, packagedEngine: URL? = nil) {
        client = EngineClient(engineDirectory: engineDirectory, packagedEngine: packagedEngine)
    }

    init(client: EngineClient) {
        self.client = client
    }

    public var events: AsyncStream<EngineEvent> { client.events }

    public func devices() async throws(ParrotError) -> [PhoneSummary] {
        guard await client.canDiscoverDevices else { return [] }
        let response: Devices = try await request(.devices)
        return response.devices.map { PhoneSummary(udid: $0.udid, name: $0.name, iosVersion: $0.iosVersion) }
    }

    public func resetForConnectionServiceChange() async {
        await client.resetForConnectionServiceChange()
    }

    public func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness {
        let response: DeviceStatus = try await request(.status, udid: udid)
        return DeviceReadiness(
            phone: PhoneSummary(udid: response.udid, name: response.name, iosVersion: response.iosVersion),
            paired: response.paired,
            developerModeEnabled: response.developerModeEnabled,
            developerToolsMounted: response.ddiMounted,
            tunnelAvailable: response.tunnelAvailable
        )
    }

    public func prepareDeveloperTools(
        udid: String, progress: @escaping @Sendable (Double?) -> Void
    ) async throws(ParrotError) {
        let response: MountResult = try await request(.mount, udid: udid, progress: progress)
        guard response.ddiMounted else {
            throw ParrotLog.recorded(.engine, code: "ddi_mount_failed", message: "The developer tools did not mount. Unlock your iPhone and try again.")
        }
    }

    public func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        let _: EmptyResult = try await request(.revealDeveloperMode, udid: udid)
    }

    public func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        do {
            return try await sendLocation(.setLocation, coordinate, udid: udid)
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.setLocation", error)
            throw Self.parrotError(error)
        }
    }

    public func bindRouteLocation(udid: String) async throws(ParrotError) -> RouteLocationBinding {
        do {
            return try await requestRouteBinding(udid: udid)
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.bindRouteLocation", error)
            throw Self.parrotError(error)
        }
    }

    func bindRouteLocation(
        udid: String, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> RouteLocationBinding? {
        do {
            return try await requestRouteBinding(udid: udid, deliveryToken: deliveryToken, onSubmit: onSubmit)
        } catch is RouteWriteNotSent {
            ParrotLog.failure(.engine, "EngineLocationService.bindRouteLocation", RouteWriteNotSent())
            return nil
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.bindRouteLocation", error)
            throw Self.parrotError(error)
        }
    }

    private func requestRouteBinding(
        udid: String, deliveryToken: RouteDeliveryToken? = nil,
        onSubmit: (@Sendable (LocationSessionID) -> Void)? = nil
    ) async throws -> RouteLocationBinding {
        let (result, session): (RouteBindingResult, LocationSessionID) = try await client.requestWithSession(
            .bindRouteLocation, udid: udid, deadline: .now + .seconds(3),
            deliveryToken: deliveryToken, onSubmit: onSubmit
        )
        return RouteLocationBinding(session: session, usbDeviceID: result.usbDeviceID)
    }

    public func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID {
        do {
            return try await sendLocation(.setRouteLocation, coordinate, udid: udid, continuing: previousSession,
                                          binding: binding, onSubmit: onSubmit)
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.setRouteLocation", error)
            throw Self.parrotError(error)
        }
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?, deliveryToken: RouteDeliveryToken,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID? {
        do {
            return try await sendLocation(.setRouteLocation, coordinate, udid: udid, continuing: previousSession,
                                          binding: binding, deliveryToken: deliveryToken, onSubmit: onSubmit)
        } catch is RouteWriteNotSent {
            ParrotLog.failure(.engine, "EngineLocationService.setRouteLocation", RouteWriteNotSent())
            return nil
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.setRouteLocation", error)
            throw Self.parrotError(error)
        }
    }

    private func sendLocation(
        _ command: EngineCommand, _ coordinate: Coordinate, udid: String,
        continuing previousSession: LocationSessionID? = nil,
        binding: RouteLocationBinding? = nil,
        deliveryToken: RouteDeliveryToken? = nil,
        onSubmit: (@Sendable (LocationSessionID) -> Void)? = nil
    ) async throws -> LocationSessionID {
        guard coordinate.isValid else {
            throw ParrotLog.recorded(.engine,
                code: "invalid_coordinates",
                message: "Enter a latitude from -90 to 90 and a longitude from -180 to 180."
            )
        }
        let (_, session): (EmptyResult, LocationSessionID) = try await client.requestWithSession(
            command, udid: udid, lat: coordinate.latitude, lon: coordinate.longitude,
            deadline: .now + .seconds(30), continuing: previousSession, binding: binding,
            deliveryToken: deliveryToken, onSubmit: onSubmit
        )
        return session
    }

    public func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence {
        await reconcileLocationWrites(udid: udid, binding: binding).fence
    }

    func reconcileLocationWrites(udid: String, binding: RouteLocationBinding) async -> RouteWriteSettlement {
        await client.reconcileLocationWrites(udid: udid, binding: binding)
    }

    public func clearLocation(udid: String) async throws(ParrotError) {
        let _: EmptyResult = try await request(.clearLocation, udid: udid)
    }

    public func shutdown(
        restoring udid: String? = nil, deadline: ContinuousClock.Instant = .now + .seconds(8)
    ) async -> Bool {
        await client.shutdown(restoring: udid, deadline: deadline)
    }

    private func request<Payload: Codable & Sendable>(
        _ command: EngineCommand,
        udid: String? = nil,
        lat: Double? = nil,
        lon: Double? = nil,
        progress: (@Sendable (Double?) -> Void)? = nil
    ) async throws(ParrotError) -> Payload {
        do {
            return try await client.request(command, udid: udid, lat: lat, lon: lon, progress: progress)
        } catch {
            ParrotLog.failure(.engine, "EngineLocationService.request", error)
            throw Self.parrotError(error)
        }
    }

    private static func parrotError(_ error: any Error) -> ParrotError {
        switch error {
        case let error as EngineFailure:
            return ParrotError(code: error.code, message: error.message)
        case let error as EngineClientError:
            let code: String
            switch error {
            case .timeout, .busy: code = "timed_out"
            case .couldNotStart, .stopped, .invalidResponse: code = "engine_crashed"
            }
            return ParrotError(code: code, message: error.localizedDescription)
        case let error as ParrotError:
            return error
        case is CancellationError:
            return ParrotError(code: "cancelled", message: "The request was cancelled.")
        default:
            return ParrotError(code: "engine_crashed", message: "The Parrot helper could not complete the request. Try again.")
        }
    }
}
#endif
