import Foundation
import ParrotCore

struct MapPin: Equatable {
    let coordinate: Coordinate
    let name: String
}

struct HeldLocation: Equatable {
    let pin: MapPin
    let phone: PhoneSummary
}

enum SpoofState: Equatable {
    case idle
    case moving(to: MapPin, phone: PhoneSummary, previous: HeldLocation?)
    case holding(HeldLocation)
    case restoring(HeldLocation)

    var held: HeldLocation? {
        switch self {
        case .idle: nil
        case let .moving(_, _, previous): previous
        case let .holding(location), let .restoring(location): location
        }
    }

    var isBusy: Bool {
        switch self {
        case .moving, .restoring: true
        case .idle, .holding: false
        }
    }

    var activePhone: PhoneSummary? {
        if case let .moving(_, phone, _) = self { return phone }
        return held?.phone
    }
}

@Observable @MainActor
final class AppModel {
    private let locationService: LocationService
    private let tunnel: TunnelProvider
    let places = PlacesStore()

    private(set) var tunnelStatus: TunnelStatus = .notInstalled
    private(set) var phones: [PhoneSummary] = []
    private(set) var selectedPhoneID: String?
    private(set) var readiness: DeviceReadiness?
    private(set) var spoofState: SpoofState = .idle
    var selectedPin: MapPin?
    var lastError: ParrotError?

    private(set) var startingConnection = false
    private(set) var revealingDeveloperMode = false
    private(set) var preparingTools = false
    private(set) var preparationProgress: Double?

    private var readinessRequest = UUID()
    private var lastPhoneCheckError: ParrotError?
    private var preparationRequest: UUID?
    private var operation: UUID?
    private var engineTask: Task<Void, Never>?
    private var tunnelTask: Task<Void, Never>?
    private var quitting = false

    init(locationService: LocationService, tunnel: TunnelProvider) {
        self.locationService = locationService
        self.tunnel = tunnel
        lastError = places.loadError
    }

    var selectedPhone: PhoneSummary? { phones.first { $0.id == selectedPhoneID } }
    var connectionReady: Bool {
        tunnelStatus == .running || tunnelStatus == .runningWithPasswordFallback
    }

    var teleportUnavailable: String? {
        if spoofState.isBusy { return "Wait for Parrot to finish changing your location." }
        if !connectionReady { return "Open Setup to get the connection helper ready." }
        if selectedPhone == nil { return phones.isEmpty ? "Connect and unlock your iPhone first." : "Choose an iPhone first." }
        if readiness?.isReady != true { return "Finish setting up your iPhone first." }
        if let held = spoofState.held, held.phone.id != selectedPhoneID {
            return "Restore the real location on \(held.phone.name) before using another iPhone."
        }
        if selectedPin == nil { return "Search for a place or click the map to choose where to go." }
        return nil
    }

    var restoreUnavailable: String? {
        if spoofState.isBusy { return "Wait for Parrot to finish changing your location." }
        if spoofState.held == nil { return "Your iPhone is already using its real location." }
        return nil
    }

    func startListening() {
        guard engineTask == nil, !quitting else { return }
        engineTask = Task { [weak self, locationService] in
            for await event in locationService.events {
                self?.handle(event)
            }
        }
        tunnelTask = Task { [weak self, tunnel] in
            self?.tunnelStatus = await tunnel.status
            for await status in tunnel.statusUpdates {
                self?.tunnelStatus = status
                if case let .failed(error) = status { self?.lastError = error }
            }
        }
    }

    func pollWhileOpen() async {
        startListening()
        while !Task.isCancelled && !quitting {
            await refreshPhones()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func selectPhone(_ id: String?) {
        guard id != selectedPhoneID else { return }
        selectedPhoneID = id
        readinessRequest = UUID()
        lastPhoneCheckError = nil
        readiness = nil
    }

    private func refreshPhones() async {
        do {
            let connected = try await locationService.devices()
            guard !Task.isCancelled, !quitting else { return }
            phones = connected
            if connected.count == 1 {
                selectPhone(connected.first?.id)
            } else if !connected.contains(where: { $0.id == selectedPhoneID }) {
                selectPhone(nil)
            }
            if let id = selectedPhoneID {
                await refreshReadiness(for: id)
            } else {
                lastPhoneCheckError = nil
            }
        } catch {
            if !Task.isCancelled, !quitting { reportPhoneCheckError(error) }
        }
    }

    private func refreshReadiness(for id: String) async {
        guard id == selectedPhoneID, !quitting else { return }
        let request = UUID()
        readinessRequest = request
        do {
            let result = try await locationService.readiness(udid: id)
            guard !Task.isCancelled, !quitting, readinessRequest == request else { return }
            readiness = result
            lastPhoneCheckError = nil
        } catch {
            guard !Task.isCancelled, !quitting, readinessRequest == request else { return }
            readiness = nil
            reportPhoneCheckError(error)
        }
    }

    private func reportPhoneCheckError(_ error: ParrotError) {
        guard lastPhoneCheckError != error else { return }
        lastPhoneCheckError = error
        lastError = error
    }

    func startConnection() async {
        guard !startingConnection, !quitting else { return }
        startingConnection = true
        defer { startingConnection = false }
        do { try await tunnel.start() } catch { lastError = error }
    }

    func openApprovalSettings() { tunnel.openApprovalSettings() }

    func revealDeveloperMode() async {
        guard let id = selectedPhoneID, readiness?.paired == true,
              !revealingDeveloperMode, !quitting else { return }
        revealingDeveloperMode = true
        defer { revealingDeveloperMode = false }
        do {
            try await locationService.revealDeveloperModeOption(udid: id)
            await refreshReadiness(for: id)
        } catch { lastError = error }
    }

    func prepareDeveloperTools() async {
        guard let id = selectedPhoneID, readiness?.paired == true,
              readiness?.developerModeEnabled != false, !preparingTools, !quitting else { return }
        let request = UUID()
        preparationRequest = request
        preparingTools = true
        preparationProgress = nil
        defer {
            preparationRequest = nil
            preparingTools = false
            preparationProgress = nil
        }
        do {
            try await locationService.prepareDeveloperTools(udid: id) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.preparationRequest == request, !self.quitting else { return }
                    self.preparationProgress = progress.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
                }
            }
            await refreshReadiness(for: id)
        } catch { lastError = error }
    }

    func teleport(to coordinate: Coordinate) async {
        guard teleportUnavailable == nil, let phone = selectedPhone,
              coordinate.isValid, !quitting else { return }
        let pin = selectedPin.flatMap { $0.coordinate == coordinate ? $0 : nil }
            ?? MapPin(coordinate: coordinate, name: "Dropped pin")
        let previous = spoofState.held
        let token = UUID()
        operation = token
        spoofState = .moving(to: pin, phone: phone, previous: previous)
        do {
            try await locationService.setLocation(coordinate, udid: phone.id)
        } catch {
            guard operation == token else { return }
            operation = nil
            spoofState = previous.map(SpoofState.holding) ?? .idle
            lastError = error
            return
        }
        guard operation == token else { return }
        operation = nil
        spoofState = .holding(HeldLocation(pin: pin, phone: phone))
        do {
            try places.recordTeleport(name: pin.name, coordinate: coordinate)
        } catch { lastError = error }
    }

    func restoreRealLocation() async {
        guard restoreUnavailable == nil, let held = spoofState.held, !quitting else { return }
        let token = UUID()
        operation = token
        spoofState = .restoring(held)
        do {
            try await locationService.clearLocation(udid: held.phone.id)
            guard operation == token else { return }
            spoofState = .idle
        } catch {
            guard operation == token else { return }
            spoofState = .holding(held)
            lastError = error
        }
        operation = nil
    }

    func shutdown() async {
        quitting = true
        operation = nil
        engineTask?.cancel()
        tunnelTask?.cancel()
        await locationService.shutdown()
        if await tunnel.status == .runningWithPasswordFallback { await tunnel.stop() }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .sessionLost(let id, _):
            guard spoofState.activePhone?.id == id else { return }
        case .engineRestarted:
            break
        case .log:
            return
        }
        operation = nil
        spoofState = .idle
        lastError = ParrotError(code: "location_ended",
                                message: "Your iPhone is back at its real location — tap Teleport to set it again.")
    }
}
