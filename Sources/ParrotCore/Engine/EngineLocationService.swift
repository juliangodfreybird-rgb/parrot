import Foundation

public final class EngineLocationService: LocationService {
    private let client: EngineClient

    public init(engineDirectory: URL? = nil) {
        client = EngineClient(engineDirectory: engineDirectory)
    }

    public var events: AsyncStream<EngineEvent> { client.events }

    public func devices() async throws(ParrotError) -> [PhoneSummary] {
        let response: Devices = try await request(.devices)
        return response.devices.map { PhoneSummary(udid: $0.udid, name: $0.name, iosVersion: $0.iosVersion) }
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
            throw ParrotError(code: "ddi_mount_failed", message: "The developer tools did not mount. Unlock your iPhone and try again.")
        }
    }

    public func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        let _: EmptyResult = try await request(.revealDeveloperMode, udid: udid)
    }

    public func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) {
        guard coordinate.isValid else {
            throw ParrotError(
                code: "invalid_coordinates",
                message: "Enter a latitude from -90 to 90 and a longitude from -180 to 180."
            )
        }
        let _: EmptyResult = try await request(
            .setLocation, udid: udid, lat: coordinate.latitude, lon: coordinate.longitude
        )
    }

    public func clearLocation(udid: String) async throws(ParrotError) {
        let _: EmptyResult = try await request(.clearLocation, udid: udid)
    }

    public func shutdown() async {
        await client.shutdown()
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
        } catch let error as EngineFailure {
            throw ParrotError(code: error.code, message: error.message)
        } catch let error as EngineClientError {
            let code: String
            switch error {
            case .timeout, .busy: code = "timed_out"
            case .couldNotStart, .stopped, .invalidResponse: code = "engine_crashed"
            }
            throw ParrotError(code: code, message: error.localizedDescription)
        } catch let error as ParrotError {
            throw error
        } catch is CancellationError {
            throw ParrotError(code: "cancelled", message: "The request was cancelled.")
        } catch {
            throw ParrotError(code: "engine_crashed", message: "The Parrot helper could not complete the request. Try again.")
        }
    }
}
