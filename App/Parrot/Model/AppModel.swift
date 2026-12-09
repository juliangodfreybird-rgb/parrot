import Foundation
import ParrotCore

struct HeldLocation: Equatable {
    let pin: MapPin
    let phone: PhoneSummary
}

struct PhoneLocationMarker: Equatable {
    let pin: MapPin
    let isConfirmed: Bool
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
    let library: LibraryModel
    let route: RouteModel
    let ambient: AmbientModel
    static let restoreUnconfirmed = ParrotError(code: "restore_unconfirmed", message:
        "Parrot sent the restore, but couldn’t confirm your iPhone received it. If your location still looks wrong, press Restore again or unplug and replug your iPhone.")

    private enum RouteUncertainty {
        case needsClear(ParrotError)
        case clearSent
    }

    private var routeHeld: (location: HeldLocation, session: LocationSessionID)?
    private var routeRestoreLocation: HeldLocation?
    private var routeUncertainty: RouteUncertainty?
    private var lastAcknowledgedLocation: HeldLocation?
    private var startingPhoneRoute = false

    var locationUncertainty: ParrotError? {
        switch routeUncertainty {
        case .needsClear(let error): error
        case .clearSent: Self.restoreUnconfirmed
        case nil: nil
        }
    }

    private(set) var tunnelStatus: TunnelStatus = .notInstalled
    private(set) var phones: [PhoneSummary] = []
    private(set) var selectedPhoneID: String?
    private(set) var readiness: DeviceReadiness?
    private(set) var spoofState: SpoofState = .idle
    var selectedPin: MapPin?
    var lastError: ParrotError?

    enum ConnectionAction {
        case install, repair, uninstall

        var progress: String {
            switch self {
            case .install: "Setting up the iPhone connection…"
            case .repair: "Repairing the iPhone connection…"
            case .uninstall: "Removing the connection service…"
            }
        }
    }

    private(set) var connectionAction: ConnectionAction?
    private(set) var connectionError: ParrotError?
    private(set) var connectionUpdateAvailable = false
    var startingConnection: Bool { connectionAction != nil }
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
         signalEstimator: (any SignalEstimator)? = nil, routeDefaults: UserDefaults = .standard,
         ambientDefaults: UserDefaults? = nil, routeConsent: RoutePlanningConsent? = nil,
         library: LibraryModel? = nil, townCache: TownCache? = nil) {
        self.locationService = locationService
        self.tunnel = tunnel
        self.places = places
        self.library = library ?? LibraryModel(gpx: GPX())
        route = RouteModel(planner: routePlanner, player: routePlayer,
                           signalEstimator: signalEstimator, defaults: routeDefaults, consent: routeConsent)
        ambient = AmbientModel(defaults: ambientDefaults ?? routeDefaults, townCache: townCache)
        lastError = places.loadError
        let library = self.library
        library.canLoad = { [weak self] in self?.canLoadSaved ?? false }
        route.loadAllowed = { [weak self] in self?.showsPhoneRouteRecovery == false }
        route.onLoadMessage = { library.reportLoad($0) }
        ambient.loadAllowed = { [weak self] in self?.canLoadSaved ?? false }
        ambient.onLoadMessage = { library.reportLoad($0) }
    }

    /// Loading a saved route, Wander or House replaces the setup, so it must be safe to edit.
    var canLoadSaved: Bool { route.canLoadSaved && !showsPhoneRouteRecovery }

    var selectedPhone: PhoneSummary? { phones.first { $0.id == selectedPhoneID } }
    var connectionReady: Bool { tunnelStatus.isReady && !startingConnection }

    var connectionNeedsReconnect: Bool {
        connectionReady && readiness?.paired == true && readiness?.tunnelAvailable == false
    }

    var canChangeConnection: Bool {
        !startingConnection && !quitting && heldLocation == nil && !spoofState.isBusy
            && !startingPhoneRoute && !route.commandInProgress && !preparingTools && !revealingDeveloperMode
    }

    var heldLocation: HeldLocation? { spoofState.held ?? routeHeld?.location ?? routeRestoreLocation }
    var confirmedLocation: HeldLocation? {
        if let location = spoofState.confirmedLocation { return location }
        guard spoofState == .idle, let routeHeld, routeUncertainty == nil,
              !route.phoneFixIsUncertain, !wasLost(routeHeld.session) else { return nil }
        return routeHeld.location
    }

    var phoneLocationMarker: PhoneLocationMarker? {
        guard let location = lastAcknowledgedLocation else { return nil }
        return PhoneLocationMarker(pin: location.pin, isConfirmed: confirmedLocation == location)
    }

    private var phoneActionUnavailable: String? {
        if quitting || startingConnection || spoofState.isBusy || startingPhoneRoute || route.commandInProgress {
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

    var showsPhoneRouteRecovery: Bool {
        guard routeRestoreLocation != nil else { return false }
        if case .phone? = route.target { return true }
        return route.failedPhoneRoute || locationUncertainty != nil || routeHeld.map { wasLost($0.session) } == true
    }

    var showsRouteStop: Bool { route.isActive || showsPhoneRouteRecovery }

    var canStopRoute: Bool {
        showsRouteStop && !quitting && !spoofState.isBusy && !startingPhoneRoute && !route.commandInProgress
    }

    var restoreUnavailable: String? {
        if quitting || spoofState.isBusy || startingPhoneRoute || route.commandInProgress {
            return "Wait for Parrot to finish changing your location."
        }
        if heldLocation == nil { return "Your iPhone is already using its real location." }
        return nil
    }

    func startListening() {
        guard engineTask == nil, !quitting else { return }
        route.startListening(onPhoneWriteUncertain: { [weak self] error in
            guard let self, routeRestoreLocation != nil else { return }
            routeUncertainty = .needsClear(error)
        }) { [weak self] fix in
            guard let self, let phone = routeRestoreLocation?.phone, phone.id == fix.udid else { return }
            let location = HeldLocation(pin: MapPin(coordinate: fix.coordinate, name: "Route position"), phone: phone)
            routeHeld = (location, fix.session)
            lastAcknowledgedLocation = location
            if case .clearSent = routeUncertainty, !wasLost(fix.session) { routeUncertainty = nil }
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
            }
        }
    }

    func pollWhileRunning() async {
        startListening()
        while !Task.isCancelled && !quitting {
            await refreshConnectionStatus()
            await checkAgain()
            await ParrotLog.optionalAsync(.connection, "AppModel.pollWhileRunning", operation: { try await Task.sleep(for: .seconds(2)) })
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
        guard !checkingPhones, !startingConnection, !quitting else { return }
        checkingPhones = true
        defer { checkingPhones = false }
        do {
            let connected = try await locationService.devices()
            guard !Task.isCancelled, !startingConnection, !quitting else { return }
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
            ParrotLog.failure(.connection, "AppModel.checkAgain", error)
            if !Task.isCancelled, !startingConnection, !quitting { reportPhoneCheckError(error) }
        }
    }

    private func refreshReadiness(for id: String) async {
        guard id == selectedPhoneID, !startingConnection, !quitting else { return }
        let request = UUID()
        readinessRequest = request
        do {
            let result = try await locationService.readiness(udid: id)
            guard !Task.isCancelled, !startingConnection, !quitting, readinessRequest == request else { return }
            readiness = result
            lastPhoneCheckError = nil
            if !result.tunnelAvailable && connectionReady {
                await tunnel.recheckHealth()
            }
        } catch {
            ParrotLog.failure(.connection, "AppModel.refreshReadiness", error)
            guard !Task.isCancelled, !startingConnection, !quitting, readinessRequest == request else { return }
            readiness = nil
            reportPhoneCheckError(error)
        }
    }

    private func reportPhoneCheckError(_ error: ParrotError) {
        guard lastPhoneCheckError != error else { return }
        lastPhoneCheckError = error
        lastError = error
    }

    func refreshConnectionStatus() async {
        guard !startingConnection, !quitting else { return }
        startListening()
        await tunnel.recheckHealth()
        let status = await tunnel.status
        let updateAvailable = await tunnel.updateAvailable
        guard !startingConnection, !quitting else { return }
        tunnelStatus = status
        connectionUpdateAvailable = updateAvailable
    }

    func reconnectPhone() async {
        await refreshConnectionStatus()
        await checkAgain()
    }

    func changeConnection(_ action: ConnectionAction) async {
        guard canChangeConnection else { return }
        startListening()
        connectionAction = action
        connectionError = nil
        readinessRequest = UUID()
        readiness = nil
        await locationService.resetForConnectionServiceChange()
        do {
            switch action {
            case .install, .repair: try await tunnel.start()
            case .uninstall: try await tunnel.uninstall()
            }
        } catch {
            ParrotLog.failure(.connection, "AppModel.changeConnection", error)
            connectionError = error
        }
        tunnelStatus = await tunnel.status
        connectionUpdateAvailable = await tunnel.updateAvailable
        connectionAction = nil
        await checkAgain()
    }

    func revealDeveloperMode() async {
        guard let id = selectedPhoneID, readiness?.paired == true,
              !revealingDeveloperMode, !startingConnection, !quitting else { return }
        revealingDeveloperMode = true
        defer { revealingDeveloperMode = false }
        do {
            try await locationService.revealDeveloperModeOption(udid: id)
            await refreshReadiness(for: id)
        } catch {
            ParrotLog.failure(.connection, "AppModel.revealDeveloperMode", error)
            lastError = error
        }
    }

    func prepareDeveloperTools() async {
        guard let id = selectedPhoneID, readiness?.paired == true,
              readiness?.developerModeEnabled != false, !preparingTools, !startingConnection, !quitting else { return }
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
        } catch {
            ParrotLog.failure(.connection, "AppModel.prepareDeveloperTools", error)
            lastError = error
        }
    }

    func teleport(to coordinate: Coordinate) async {
        ParrotLog.write(.location, "Mac teleport requested")
        guard teleportUnavailable == nil, let phone = selectedPhone,
              coordinate.isValid, !quitting else {
            ParrotLog.write(.location, "Mac teleport unavailable or invalid coordinate", level: .warning)
            return
        }
        let pin = selectedPin.flatMap { $0.coordinate == coordinate ? $0 : nil }
            ?? MapPin(coordinate: coordinate, name: "Dropped pin")
        let location = HeldLocation(pin: pin, phone: phone)
        let previous = spoofState
        spoofState = .moving(location)
        await route.stop()
        guard !quitting else { return }
        do {
            try await sendPendingRouteClear(to: phone.id)
        } catch {
            ParrotLog.failure(.connection, "AppModel.teleport", error)
            if !quitting {
                spoofState = previous
                lastError = error
            }
            return
        }
        guard !quitting else { return }
        routeHeld = nil
        routeRestoreLocation = nil
        defer {
            lostSessions.removeAll()
            stoppedGenerations.removeAll()
        }
        do {
            let session = try await locationService.setLocation(coordinate, udid: phone.id)
            guard !quitting else { return }
            lastAcknowledgedLocation = location
            if wasLost(session) {
                spoofState = .possiblySimulating(location)
                return
            }
            spoofState = .holding(location, session)
            ParrotLog.write(.location, "Mac teleport succeeded")
            routeUncertainty = nil
        } catch {
            ParrotLog.failure(.connection, "AppModel.teleport", error)
            guard !quitting else { return }
            spoofState = .possiblySimulating(location)
            lastError = error
            return
        }
        do {
            try places.recordTeleport(name: pin.name, coordinate: coordinate)
        } catch {
            ParrotLog.failure(.connection, "AppModel.teleport", error)
            lastError = error
        }
    }

    func restoreRealLocation() async {
        ParrotLog.write(.location, "Mac restore requested")
        guard restoreUnavailable == nil, let held = heldLocation else { return }
        spoofState = .restoring(held)
        await route.stop()
        guard !quitting else { return }
        do {
            if case .needsClear = routeUncertainty {
                try await sendPendingRouteClear(to: held.phone.id)
                guard !quitting else { return }
                spoofState = .possiblySimulating(routeHeld?.location ?? held)
            } else {
                try await locationService.clearLocation(udid: held.phone.id)
                guard !quitting else { return }
                routeHeld = nil
                routeRestoreLocation = nil
                routeUncertainty = nil
                lastAcknowledgedLocation = nil
                lostSessions.removeAll()
                stoppedGenerations.removeAll()
                spoofState = .idle
            }
        } catch {
            ParrotLog.failure(.connection, "AppModel.restoreRealLocation", error)
            guard !quitting else { return }
            spoofState = .possiblySimulating(routeHeld?.location ?? held)
            lastError = error
        }
    }

    var phoneRouteUnavailable: String? { phoneActionUnavailable }

    func previewRoute() async {
        guard !quitting, !spoofState.isBusy, !startingPhoneRoute, allowPreview(), route.canBeginRoutePreview else { return }
        startListening()
        await route.start(target: .preview(timeScale: Double(route.previewSpeed.rawValue)))
    }

    func startPhoneRoute() async {
        guard phoneRouteUnavailable == nil, route.canStart, let phone = selectedPhone else { return }
        startingPhoneRoute = true
        defer { startingPhoneRoute = false }
        startListening()
        await route.stop()
        guard !quitting else { return }
        do {
            try await sendPendingRouteClear(to: phone.id)
        } catch {
            ParrotLog.failure(.connection, "AppModel.startPhoneRoute", error)
            if !quitting { lastError = error }
            return
        }
        guard !quitting, selectedPhoneID == phone.id, route.canStart, let first = route.waypoints.first else { return }
        routeRestoreLocation = HeldLocation(pin: first.pin, phone: phone)
        if case let .holding(location, session) = spoofState {
            routeHeld = (location, session)
        }
        spoofState = .idle
        await route.start(target: .phone(udid: phone.id))
    }

    static let restoreBeforePreview = ParrotError(
        code: "restore_before_preview",
        message: "Restore your iPhone's real location first, then try Preview.")

    static let stopBeforePreview = ParrotError(
        code: "stop_before_preview",
        message: "Stop the iPhone session first, then try Preview.")

    private func allowPreview() -> Bool {
        switch spoofState {
        case .holding, .possiblySimulating:
            lastError = Self.restoreBeforePreview
            return false
        default:
            break
        }
        if route.hasPhoneSession {
            lastError = Self.stopBeforePreview
            return false
        }
        if route.failedPhoneRoute || locationUncertainty != nil || showsPhoneRouteRecovery {
            lastError = Self.restoreBeforePreview
            return false
        }
        return true
    }

    func previewAmbient(_ kind: AmbientKind) async {
        guard !quitting, !spoofState.isBusy, !startingPhoneRoute, allowPreview(), route.canBeginAmbient,
              let plan = ambient.plan(for: kind) else { return }
        startListening()
        await route.startAmbient(plan, target: .preview(timeScale: Double(route.previewSpeed.rawValue)))
    }

    func startPhoneAmbient(_ kind: AmbientKind) async {
        guard phoneRouteUnavailable == nil, route.canBeginAmbient, let phone = selectedPhone,
              ambient.plan(for: kind) != nil else { return }
        startingPhoneRoute = true
        defer { startingPhoneRoute = false }
        startListening()
        await route.stop()
        guard !quitting else { return }
        do {
            try await sendPendingRouteClear(to: phone.id)
        } catch {
            ParrotLog.failure(.connection, "AppModel.startPhoneAmbient", error)
            if !quitting { lastError = error }
            return
        }
        // Re-read the plan: the user could have edited while the previous session stopped.
        guard !quitting, selectedPhoneID == phone.id, route.canStartAmbient,
              let plan = ambient.plan(for: kind), let anchor = ambient.anchor(for: kind) else { return }
        routeRestoreLocation = HeldLocation(pin: anchor, phone: phone)
        if case let .holding(location, session) = spoofState {
            routeHeld = (location, session)
        }
        spoofState = .idle
        await route.startAmbient(plan, target: .phone(udid: phone.id))
    }

    func toggleRoutePause() async {
        guard !quitting, !spoofState.isBusy else { return }
        await route.togglePause()
    }

    func stopRoute() async {
        guard canStopRoute else { return }
        await route.stop()
    }

    private func sendPendingRouteClear(to udid: String) async throws(ParrotError) {
        guard case .needsClear = routeUncertainty else { return }
        try await locationService.clearLocation(udid: udid)
        routeUncertainty = .clearSent
    }

    func shutdown(deadline: ContinuousClock.Instant) async -> Bool {
        quitting = true
        let target = heldLocation
        if let target { spoofState = .restoring(target) }
        engineTask?.cancel()
        tunnelTask?.cancel()
        await route.shutdown()
        let uncertain: Bool
        if case .needsClear = routeUncertainty { uncertain = true }
        else { uncertain = false }
        let cleanupSucceeded = await locationService.shutdown(restoring: target?.phone.id, deadline: deadline)
        if uncertain, cleanupSucceeded, target != nil {
            lastError = Self.restoreUnconfirmed
        } else if lastError == Self.restoreUnconfirmed {
            lastError = nil
        }
        return !uncertain && (cleanupSucceeded || target == nil)
    }

    private func wasLost(_ session: LocationSessionID) -> Bool {
        lostSessions.contains(session) || stoppedGenerations.contains(session.generation)
    }

    private func handle(_ event: EngineEvent) async {
        if let phone = routeRestoreLocation?.phone {
            switch event {
            case let .sessionLost(udid, session, _) where phone.id.caseInsensitiveCompare(udid) == .orderedSame:
                lostSessions.insert(session)
            case let .engineStopped(generation):
                stoppedGenerations.insert(generation)
            default:
                break
            }
        }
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
