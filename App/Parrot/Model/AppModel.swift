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
    case moving(HeldLocation)
    case holding(HeldLocation, LocationSessionID)
    case possiblySimulating(HeldLocation)
    case restoring(HeldLocation)

    var held: HeldLocation? {
        switch self {
        case .idle: nil
        case .moving(let location), .holding(let location, _),
             .possiblySimulating(let location), .restoring(let location): location
        }
    }

    var isBusy: Bool {
        switch self {
        case .moving, .restoring: true
        case .idle, .holding, .possiblySimulating: false
        }
    }

    var confirmedLocation: HeldLocation? {
        if case let .holding(location, _) = self { return location }
        return nil
    }
}

@Observable @MainActor
final class AppModel {
    private let locationService: LocationService
    private let tunnel: TunnelProvider
    let places: PlacesStore
    let route: RouteModel
    private var routeHeldLocation: HeldLocation?
    private var routeRestoreLocation: HeldLocation?

    private(set) var tunnelStatus: TunnelStatus = .notInstalled
    private(set) var phones: [PhoneSummary] = []
    private(set) var selectedPhoneID: String?
    private(set) var readiness: DeviceReadiness?
    private(set) var spoofState: SpoofState = .idle
    var selectedPin: MapPin?
    var lastError: ParrotError?

    private(set) var startingConnection = false
    private(set) var checkingPhones = false
    private(set) var revealingDeveloperMode = false
    private(set) var preparingTools = false
    private(set) var preparationProgress: Double?

    private var readinessRequest = UUID()
    private var lastPhoneCheckError: ParrotError?
    private var preparationRequest: UUID?
    // An event can arrive before the continuation for a successful set resumes.
    private var lostSessions: Set<LocationSessionID> = []
    private var stoppedGenerations: Set<UUID> = []
    private var engineTask: Task<Void, Never>?
    private var tunnelTask: Task<Void, Never>?
    private var quitting = false

    init(locationService: LocationService, tunnel: TunnelProvider, places: PlacesStore = PlacesStore(),
         routePlanner: (any RoutePlanner)? = nil, routePlayer: (any RoutePlaying)? = nil,
         routeDefaults: UserDefaults = .standard) {
        self.locationService = locationService
        self.tunnel = tunnel
        self.places = places
        route = RouteModel(planner: routePlanner, player: routePlayer, defaults: routeDefaults)
        lastError = places.loadError
    }

    var selectedPhone: PhoneSummary? { phones.first { $0.id == selectedPhoneID } }
    var connectionReady: Bool {
        tunnelStatus == .running || tunnelStatus == .runningWithPasswordFallback
    }

    var connectionNeedsReconnect: Bool {
        guard readiness?.tunnelAvailable == false else { return false }
        if case .failed = tunnelStatus { return true }
        return connectionReady
    }

    var heldLocation: HeldLocation? { spoofState.held ?? routeHeldLocation ?? routeRestoreLocation }
    var confirmedLocation: HeldLocation? { spoofState.confirmedLocation ?? routeHeldLocation }

    private var phoneActionUnavailable: String? {
        if quitting || spoofState.isBusy || route.commandInProgress {
            return "Wait for Parrot to finish changing your location."
        }
        if let held = heldLocation, let selectedPhoneID, held.phone.id != selectedPhoneID {
            return "Restore the real location on \(held.phone.name) before using another iPhone."
        }
        if connectionNeedsReconnect { return "Reconnect your iPhone’s developer tunnel." }
        if !connectionReady { return "Open Setup to get the connection helper ready." }
        if selectedPhone == nil { return phones.isEmpty ? "Connect and unlock your iPhone first." : "Choose an iPhone first." }
        if readiness?.isReady != true { return "Finish setting up your iPhone first." }
        return nil
    }

    var teleportUnavailable: String? {
        if let reason = phoneActionUnavailable { return reason }
        if selectedPin == nil { return "Search for a place or click the map to choose where to go." }
        return nil
    }

    var restoreUnavailable: String? {
        if quitting || spoofState.isBusy || route.commandInProgress {
            return "Wait for Parrot to finish changing your location."
        }
        if heldLocation == nil { return "Your iPhone is already using its real location." }
        return nil
    }

    func startListening() {
        guard engineTask == nil, !quitting else { return }
        route.startListening { [weak self] fix in
            guard let self, let phone = routeRestoreLocation?.phone, phone.id == fix.udid else { return }
            routeHeldLocation = HeldLocation(pin: MapPin(coordinate: fix.coordinate, name: "Route position"),
                                             phone: phone)
        }
        engineTask = Task { [weak self, locationService] in
            for await event in locationService.events {
                await self?.handle(event)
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
            await checkAgain()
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

    func checkAgain() async {
        guard !checkingPhones, !quitting else { return }
        checkingPhones = true
        defer { checkingPhones = false }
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
            if !result.tunnelAvailable && connectionReady {
                await tunnel.recheckHealth()
            }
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
        do {
            try await tunnel.start()
            if let id = selectedPhoneID { await refreshReadiness(for: id) }
        } catch { lastError = error }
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
        let location = HeldLocation(pin: pin, phone: phone)
        let previous = spoofState
        spoofState = .moving(location)
        await route.stop()
        guard !quitting else { return }
        if case let .failed(error) = route.playbackState {
            spoofState = previous
            lastError = error
            return
        }
        routeHeldLocation = nil
        routeRestoreLocation = nil
        defer {
            lostSessions.removeAll()
            stoppedGenerations.removeAll()
        }
        do {
            let session = try await locationService.setLocation(coordinate, udid: phone.id)
            guard !quitting else { return }
            if lostSessions.contains(session) || stoppedGenerations.contains(session.generation) {
                spoofState = .possiblySimulating(location)
                return
            }
            spoofState = .holding(location, session)
        } catch {
            guard !quitting else { return }
            spoofState = .possiblySimulating(location)
            lastError = error
            return
        }
        do {
            try places.recordTeleport(name: pin.name, coordinate: coordinate)
        } catch { lastError = error }
    }

    func restoreRealLocation() async {
        guard restoreUnavailable == nil, let held = heldLocation else { return }
        spoofState = .restoring(held)
        await route.stop()
        guard !quitting else { return }
        do {
            try await locationService.clearLocation(udid: held.phone.id)
            guard !quitting else { return }
            routeHeldLocation = nil
            routeRestoreLocation = nil
            spoofState = .idle
        } catch {
            guard !quitting else { return }
            spoofState = .possiblySimulating(routeHeldLocation ?? held)
            lastError = error
        }
    }

    var phoneRouteUnavailable: String? { phoneActionUnavailable }

    func previewRoute() async {
        guard !quitting, !spoofState.isBusy else { return }
        startListening()
        await route.start(target: .preview(timeScale: Double(route.previewSpeed.rawValue)))
    }

    func startPhoneRoute() async {
        guard phoneRouteUnavailable == nil, route.canStart, let phone = selectedPhone,
              let first = route.waypoints.first else { return }
        startListening()
        routeRestoreLocation = HeldLocation(pin: first.pin, phone: phone)
        routeHeldLocation = confirmedLocation
        spoofState = .idle
        await route.start(target: .phone(udid: phone.id))
    }

    func toggleRoutePause() async {
        guard !quitting, !spoofState.isBusy else { return }
        await route.togglePause()
    }

    func stopRoute() async {
        guard !quitting, !spoofState.isBusy, !route.commandInProgress else { return }
        await route.stop()
        if case let .failed(error) = route.playbackState { lastError = error }
    }

    func shutdown(deadline: ContinuousClock.Instant) async -> Bool {
        quitting = true
        let target = heldLocation
        if let target { spoofState = .restoring(target) }
        engineTask?.cancel()
        tunnelTask?.cancel()
        await route.shutdown()
        let stopFallback = await tunnel.status == .runningWithPasswordFallback
        let engineDeadline = stopFallback ? deadline - .milliseconds(400) : deadline
        let restored = await locationService.shutdown(restoring: target?.phone.id, deadline: engineDeadline)
        if stopFallback { await tunnel.stop() }
        return restored || target == nil
    }

    private func handle(_ event: EngineEvent) async {
        switch (spoofState, event) {
        case (.moving(let location), .sessionLost(let id, let session, _))
            where location.phone.id.caseInsensitiveCompare(id) == .orderedSame:
            lostSessions.insert(session)
        case (.moving, .engineStopped(let generation)):
            stoppedGenerations.insert(generation)
        case (.holding(let location, let current), .sessionLost(_, let session, _)) where current == session:
            spoofState = .possiblySimulating(location)
        case (.holding(let location, let current), .engineStopped(let generation)) where current.generation == generation:
            spoofState = .possiblySimulating(location)
        default:
            break
        }
        await route.handleEngineEvent(event)
    }
}
