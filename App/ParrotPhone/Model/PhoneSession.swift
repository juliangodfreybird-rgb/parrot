import Foundation
import Observation
import ParrotCore

/// FIFO access to an async operation on the main actor. Actor isolation alone
/// allows another call to enter while the first one is awaiting the device.
@MainActor
private final class PhoneCommandQueue {
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if occupied {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            occupied = true
        }
    }

    func leave() {
        if waiters.isEmpty {
            occupied = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// Adapts the local developer connection to the shared player's single-phone contract.
@MainActor
final class PhoneLocationService: LocationService {
    nonisolated static let udid = "this-iphone"

    nonisolated let events: AsyncStream<EngineEvent>
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation
    private let control: any PhoneLocationControl
    private let commands = PhoneCommandQueue()
    private let phone = PhoneSummary(udid: udid, name: "This iPhone",
                                     iosVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    private var generation = UUID()
    private var nextRequest = 0
    private var binding: RouteLocationBinding?
    private var lastRouteSession: LocationSessionID?
    private var uncertainBindings = Set<LocationSessionID>()
    private var heldSession: LocationSessionID?
    private var lastCoordinate: Coordinate?
    private var allowsResend = false

    /// Hooks run under the same queue as writes, so even competing starts share
    /// one preflight location reading and only confirmed writes update the UI.
    var willWrite: (@MainActor () async -> Void)?
    var willSubmit: (@MainActor () -> Void)?
    var didWrite: (@MainActor (Coordinate, Bool) -> Void)?
    var didFailWrite: (@MainActor () -> Void)?

    init(control: any PhoneLocationControl) {
        self.control = control
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    deinit { eventContinuation.finish() }

    func devices() async throws(ParrotError) -> [PhoneSummary] {
        control.status == .ready ? [phone] : []
    }

    func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness {
        try checkPhone(udid)
        let ready = control.status == .ready
        return DeviceReadiness(phone: phone, paired: ready, developerModeEnabled: control.developerModeEnabled,
                               developerToolsMounted: ready ? true : nil, tunnelAvailable: ready)
    }

    func prepareDeveloperTools(udid: String, progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        try checkPhone(udid)
        guard control.status == .ready else { throw Self.setupError }
        progress(1)
    }

    func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        try checkPhone(udid)
        guard control.developerModeEnabled == true else { throw Self.setupError }
    }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        try checkPhone(udid)
        await commands.enter()
        defer { commands.leave() }
        try checkWrite(coordinate)
        let session = makeID()
        await willWrite?()
        try checkWrite(coordinate)
        try await submit(coordinate, session: session, route: false)
        return session
    }

    func bindRouteLocation(udid: String) async throws(ParrotError) -> RouteLocationBinding {
        try checkPhone(udid)
        await commands.enter()
        defer { commands.leave() }
        guard !Task.isCancelled else { throw Self.cancelled }
        guard control.status == .ready else { throw Self.setupError }
        // The local adapter has no USB attachment. The session ID scopes this binding.
        let result = RouteLocationBinding(session: makeID(), usbDeviceID: 0)
        binding = result
        lastRouteSession = nil
        return result
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?, onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID {
        try checkPhone(udid)
        await commands.enter()
        defer { commands.leave() }
        try checkWrite(coordinate)
        guard self.binding == binding, !uncertainBindings.contains(binding.session),
              previousSession == lastRouteSession, previousSession == nil || previousSession == heldSession else {
            throw Self.staleRoute
        }
        await willWrite?()
        // The fence can retire this binding while the location reading is pending.
        guard self.binding == binding else { throw Self.staleRoute }
        try checkWrite(coordinate)
        let session = makeID()
        onSubmit(session)
        do {
            try await submit(coordinate, session: session, route: true)
            if self.binding == binding { lastRouteSession = session }
            return session
        } catch {
            ParrotLog.failure(.playback, "PhoneSession.setRouteLocation", error)
            uncertainBindings.insert(binding.session)
            if Self.isConnectionLoss(error) {
                eventContinuation.yield(.sessionLost(udid: udid, session: session, reason: error.message))
            }
            throw error
        }
    }

    /// Retire the binding immediately, then wait for any submitted command to
    /// return. A failed submitted write leaves the final position unconfirmed.
    func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence {
        guard udid == Self.udid else { return .locationUncertain }
        if self.binding == binding {
            self.binding = nil
            lastRouteSession = nil
        }
        await commands.enter()
        defer { commands.leave() }
        return uncertainBindings.contains(binding.session) ? .locationUncertain : .settled
    }

    func clearLocation(udid: String) async throws(ParrotError) {
        try checkPhone(udid)
        await commands.enter()
        defer { commands.leave() }
        guard !Task.isCancelled else { throw Self.cancelled }
        binding = nil
        lastRouteSession = nil
        allowsResend = false
        do {
            try await control.clear()
        } catch {
            ParrotLog.failure(.playback, "PhoneSession.clearLocation", error)
            throw Self.presentable(error)
        }
        resetConnection()
    }

    /// The coordinate is read under the write queue to avoid resending an older fix.
    func resend() async throws {
        await commands.enter()
        defer { commands.leave() }
        try Task.checkCancellation()
        guard allowsResend, let heldSession, let lastCoordinate else { return }
        let activeBinding = binding
        do {
            if activeBinding != nil {
                try await control.setRouteLocation(lastCoordinate)
            } else {
                try await control.resendTick(at: lastCoordinate)
            }
        } catch {
            ParrotLog.failure(.playback, "PhoneSession.resend", error)
            if Self.isConnectionLoss(error) {
                allowsResend = false
                didFailWrite?()
                eventContinuation.yield(.sessionLost(udid: Self.udid, session: activeBinding?.session ?? heldSession,
                                                     reason: error.localizedDescription))
            }
            throw error
        }
    }

    func reloadPairing(using control: IDevicePhoneLocationControl) async -> Bool {
        await commands.enter()
        defer { commands.leave() }
        guard await control.reloadPairing() else { return false }
        resetConnection()
        return true
    }

    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) async -> Bool {
        guard let udid else { return true }
        guard ContinuousClock.now < deadline else { return false }
        let (results, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let restore = Task {
            do {
                try await clearLocation(udid: udid)
                continuation.yield(true)
            } catch {
                ParrotLog.failure(.playback, "PhoneSession.shutdown", error)
                continuation.yield(false)
            }
        }
        let timeout = Task {
            await ParrotLog.optionalAsync(.playback, "PhoneSession.shutdown", operation: { try await ContinuousClock().sleep(until: deadline) })
            if !Task.isCancelled { continuation.yield(false) }
        }
        defer {
            restore.cancel()
            timeout.cancel()
            continuation.finish()
        }
        for await result in results { return result }
        return false
    }

    private func submit(_ coordinate: Coordinate, session: LocationSessionID, route: Bool) async throws(ParrotError) {
        willSubmit?()
        // Once submitted, finish the command even if the player cancels its delivery task.
        let command = Task {
            if route {
                try await control.setRouteLocation(coordinate)
            } else {
                try await control.setLocation(coordinate)
            }
        }
        do {
            try await command.value
        } catch {
            let failure = Self.presentable(error)
            ParrotLog.write(.location, "Location command failed (\(failure.code)): \(failure.message)", level: .error)
            allowsResend = false
            didFailWrite?()
            throw failure
        }
        allowsResend = true
        heldSession = session
        lastCoordinate = coordinate
        didWrite?(coordinate, route)
    }

    private func resetConnection() {
        eventContinuation.yield(.engineStopped(generation: generation))
        generation = UUID()
        heldSession = nil
        lastCoordinate = nil
        allowsResend = false
        binding = nil
        lastRouteSession = nil
        uncertainBindings.removeAll()
    }

    private func makeID() -> LocationSessionID {
        nextRequest += 1
        return LocationSessionID(generation: generation, requestID: nextRequest)
    }

    private func checkPhone(_ udid: String) throws(ParrotError) {
        guard udid == Self.udid else {
            throw ParrotLog.recorded(.playback, code: "no_device", message: "Parrot can change the location of this iPhone only.")
        }
    }

    private func checkWrite(_ coordinate: Coordinate) throws(ParrotError) {
        guard !Task.isCancelled else { throw Self.cancelled }
        guard coordinate.isValid else {
            throw ParrotLog.recorded(.playback, code: "invalid_coordinate", message: "Choose a valid latitude and longitude.")
        }
        guard control.status == .ready else { throw Self.setupError }
    }

    private static let setupError = ParrotError(code: "setup_required", message: "Do this from Setup on this iPhone.")
    private static let cancelled = ParrotError(code: "cancelled", message: "The location change was cancelled.")
    private static let staleRoute = ParrotError(code: "stale_route", message: "This route is no longer active.")

    private static func isConnectionLoss(_ error: any Error) -> Bool {
        if let error = error as? DeviceLinkError {
            return error == .connectionLost || error == .disconnected
        }
        return (error as? ParrotError)?.code == "device_disconnected"
    }

    private static func presentable(_ error: any Error) -> ParrotError {
        if let error = error as? ParrotError { return error }
        return ParrotError(code: isConnectionLoss(error) ? "device_disconnected" : "location_command_failed",
                           message: error.localizedDescription)
    }
}

/// One playback session for this iPhone. Tabs supply Core plans and movement
/// settings, and observe state, sample, and ambientActivity. Stop holds the last
/// confirmed fix. Restore also clears simulation and the saved start spot.
@Observable @MainActor
final class PhoneSession {
    enum GoHomePhase: Equatable { case idle, planning, confirming, driving }

    let control: any PhoneLocationControl
    @ObservationIgnored private var imageDownload: Task<Void, Error>?
    let settings: AppSettings
    let townCache: TownCache
    let startSpots: StartSpotStore
    private let service: PhoneLocationService
    private let player: RoutePlayer
    private let planner: any RoutePlanner
    private let keepAlive: KeepAlive?
    private let assistantStepDuration: (Int) -> Duration
    private let commands = PhoneCommandQueue()
    private let target = PlaybackTarget.phone(udid: PhoneLocationService.udid)

    private(set) var state: PlaybackState = .idle {
        didSet {
            guard state != oldValue else { return }
            let description: String
            switch state {
            case .idle: description = "idle"
            case .playing: description = "playing"
            case .paused: description = "paused"
            case .finished: description = "finished"
            case .failed(let error):
                ParrotLog.write(.playback, "Playback failed (\(error.code)): \(error.message)", level: .error)
                return
            }
            ParrotLog.write(.playback, "Playback state: \(description)")
        }
    }
    private(set) var sample: MovementSample?
    private var hudContext: MovementHUDContext?
    var speedLimitSource: SpeedLimitSource? {
        sample.flatMap { hudContext?.speedLimitSource(for: $0) }
    }
    var isStoppedAtRedLight: Bool {
        sample.map { hudContext?.isStoppedAtRedLight($0) ?? false } ?? false
    }
    var isStoppedAtStopSign: Bool {
        sample.map { hudContext?.isStoppedAtStopSign($0) ?? false } ?? false
    }

    private var requestedMovement = MovementSettings()
    var movement: MovementSettings {
        var result = requestedMovement
        if !settings.advancedControls, !isRunningAssistantPlan {
            result.speedPercent = 100
            result.signal = .auto
        }
        return result
    }
    @ObservationIgnored private var playbackID: UUID?
    @ObservationIgnored private var pendingMovementID: UUID?
    @ObservationIgnored private var movementTask: Task<Void, Never>?
    private(set) var ambientActivity: AmbientActivity?
    private(set) var playingRoute: PlannedRoute?
    private(set) var playingAmbient: AmbientPlan?
    private(set) var current: Coordinate?
    private(set) var placeName: String?
    private(set) var teleportDestination: String?
    private(set) var isFaking = false
    private(set) var isLocationUncertain = false
    private(set) var isRestoring = false
    private(set) var isSubmittingLocation = false
    var lastRealFix: RestoreMapCenter.Fix?
    private(set) var realLocationRestoredAt: Date?
    private(set) var lastSimulatedLocationBeforeRestore: Coordinate?
    private(set) var message: String? {
        didSet {
            if let message, message != oldValue { ParrotLog.write(.ui, "Session message: \(message)") }
        }
    }

    private(set) var goHomePhase: GoHomePhase = .idle {
        didSet {
            if goHomePhase != oldValue { ParrotLog.write(.playback, "Go home phase: \(goHomePhase)") }
        }
    }
    private(set) var pendingRoute: PlannedRoute?
    private(set) var homePlanNote: String? {
        didSet {
            if let homePlanNote { ParrotLog.write(.ui, "Go home message: \(homePlanNote)") }
        }
    }

    var mode: TravelMode = .walk
    var sliderFraction = 0.5
    var joystickTurbo = false {
        didSet {
            guard oldValue, !joystickTurbo, JoystickMath.speedRange(mode: mode, turbo: true) != mode.speedRange else { return }
            sliderFraction = JoystickMath.normalSliderFraction(mode: mode, turboFraction: sliderFraction)
            actualSpeed = min(actualSpeed, mode.speedRange.upperBound)
        }
    }
    private(set) var isLocked = false
    private(set) var heading = 0.0
    private(set) var magnitude = 0.0
    private(set) var actualSpeed = 0.0

    @ObservationIgnored private var subscriptions: [Task<Void, Never>] = []
    @ObservationIgnored private(set) var moveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var planTask: Task<Void, Never>?
    @ObservationIgnored private var arrivalTask: Task<Void, Never>?
    @ObservationIgnored private var candidateStartSpot: Coordinate?
    @ObservationIgnored private var keepAliveID: UUID?
    private struct AssistantRun {
        let steps: [AssistantStep]
        let signal: SignalSetting
        let onTeleport: (AssistantPlace) -> Void
        var index = 0
        var stepID = UUID()
        var deadline: ContinuousClock.Instant?
        var connecting = false
        var isStopping = false
    }
    private var assistantRun: AssistantRun?
    @ObservationIgnored private var assistantStepTask: Task<Void, Never>?
    @ObservationIgnored private var assistantWake: AsyncStream<Void>.Continuation?
    private var pendingCommands = 0
    private var stickCommandInFlight = false
    /// True while a start/stop/restore command is queued or running; Start buttons stay disabled.
    var isRunningCommand: Bool { pendingCommands > 0 }
    // Input gate supplied by the view. Visibility belongs to the user's preference.
    private var joystickActive = false

    init(control: any PhoneLocationControl, startSpots: StartSpotStore, settings: AppSettings,
         keepAlive: KeepAlive? = nil, planner: (any RoutePlanner)? = nil,
         assistantStepDuration: @escaping (Int) -> Duration = { .seconds($0 * 60) }) {
        self.assistantStepDuration = assistantStepDuration
        self.control = control
        self.startSpots = startSpots
        self.settings = settings
        self.keepAlive = keepAlive
        let planner = LoggedRoutePlanner(base: planner ?? ValhallaRoutePlanner(consent: settings.consent) { detail in
            ParrotLog.write(.planner, detail, level: .warning)
        })
        self.planner = planner
        let service = PhoneLocationService(control: control)
        self.service = service
        let streets = OverpassStreets(consent: settings.consent)
        let mapPacks = MapPackSource { await settings.mapPackServer }
        let townCache = TownCache(source: streets, mapPacks: mapPacks)
        self.townCache = townCache
        let player = RoutePlayer(locationService: service, planner: planner, streetSource: streets, townCache: townCache)
        self.player = player

        settings.onMovementPreferencesChanged = { [weak self] signal in
            guard let self else { return }
            var next = requestedMovement
            if let signal { next.signal = signal }
            updateMovement(next)
        }

        service.willWrite = { [weak self] in
            guard let self, !isFaking else { return }
            candidateStartSpot = await startSpots.readForFake()
        }
        service.willSubmit = { [weak self] in self?.isSubmittingLocation = true }
        service.didWrite = { [weak self] coordinate, route in
            guard let self else { return }
            if !isFaking { startSpots.remember(candidateStartSpot) }
            candidateStartSpot = nil
            current = coordinate
            isFaking = true
            isLocationUncertain = false
            isSubmittingLocation = false
            if route { placeName = nil }
            updateKeepAlive()
        }
        service.didFailWrite = { [weak self] in
            self?.isLocationUncertain = true
            self?.isSubmittingLocation = false
            self?.assistantWake?.yield(())
        }
        subscriptions = [
            Task { [weak self, player] in
                for await _ in player.stateUpdates { await self?.syncState() }
            },
            Task { [weak self, player] in
                for await sample in player.samples {
                    guard let self, playingRoute != nil || playingAmbient != nil else { continue }
                    self.sample = sample
                }
            },
            Task { [weak self, player] in
                for await activity in player.ambientActivity {
                    self?.ambientActivity = activity
                }
            },
            Task { [weak self, player] in
                for await _ in player.acknowledgedFixes {
                    self?.assistantWake?.yield(())
                    await self?.checkArrival()
                }
            },
            Task { [player, service] in
                for await event in service.events { await player.handleEngineEvent(event) }
            }
        ]
    }

    isolated deinit {
        imageDownload?.cancel()
        subscriptions.forEach { $0.cancel() }
        moveTask?.cancel()
        planTask?.cancel()
        arrivalTask?.cancel()
        movementTask?.cancel()
        assistantStepTask?.cancel()
        keepAlive?.stop()
    }

    var isConnected: Bool { control.status == .ready }
    /// The saved Home beats the start spot; nil when neither exists.
    var goHomeTarget: GoHomeTarget? {
        GoHomeTarget.choose(savedHome: settings.home, startSpot: startSpots.startSpot)
    }
    /// True while a Go Home plan is for the saved Home (false means the start spot).
    private(set) var goHomeIsSavedHome = false
    var canGoHome: Bool {
        isConnected && isFaking && !isLocationUncertain && goHomeTarget != nil
            && !isRunningAssistantPlan && goHomePhase == .idle && pendingCommands == 0
    }
    var hasPlayback: Bool {
        if isRunningAssistantPlan { return true }
        return switch state {
        case .playing, .paused, .finished: true
        case .idle, .failed: false
        }
    }
    var showsRealLocation: Bool {
        let playbackPending: Bool
        if case .idle = state {
            playbackPending = playingRoute != nil || playingAmbient != nil
        } else {
            playbackPending = false
        }
        return Self.showsRealLocation(isFaking: isFaking, isLocationUncertain: isLocationUncertain,
                                     isRestoring: isRestoring, hasOverride: teleportDestination != nil
                                         || playbackPending || hasPlayback || isSubmittingLocation)
    }

    nonisolated static func showsRealLocation(isFaking: Bool, isLocationUncertain: Bool,
                                              isRestoring: Bool, hasOverride: Bool) -> Bool {
        !isFaking && !isLocationUncertain && !isRestoring && !hasOverride
    }

    var canAdjustPlaybackMovement: Bool {
        if isRunningAssistantPlan { return false }
        return switch state {
        case .playing, .paused: true
        case .idle, .finished, .failed: false
        }
    }
    var currentSpeed: Double {
        JoystickMath.speed(mode: mode, magnitude: magnitude,
                           sliderFraction: settings.advancedControls ? sliderFraction : nil,
                           turbo: settings.advancedControls && joystickTurbo)
    }
    var homeETAText: String { pendingRoute.map { formatDuration($0.expectedDuration) } ?? "" }
    var homeDistanceText: String { pendingRoute.map { settings.unit.formatDistance(meters: $0.distanceMeters) } ?? "" }

    /// Plan a route with the same consent setting that governs Town street lookups.
    func planRoute(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        if settings.followRealRoads {
            do throws(ParrotError) {
                let planned = try await planner.plan(mode: mode, waypoints: waypoints)
                if settings.followRealRoads { return planned }
                ParrotLog.write(.planner, "Using straight lines because road routing permission changed", level: .warning)
            } catch {
                if Task.isCancelled { throw error }
                ParrotLog.write(.planner, "Using straight lines after planner error \(error.code)", level: .warning)
            }
        } else {
            ParrotLog.write(.planner, "Using straight lines because real roads are disabled")
        }
        return try await LoggedRoutePlanner(base: StraightLineRoutePlanner()).plan(mode: mode, waypoints: waypoints)
    }

    func start(route: PlannedRoute, settings: MovementSettings, liveOriginIndex: Int? = nil) async {
        guard pendingCommands == 0 else { return }
        await start(route: route, settings: settings, drivingHome: false, liveOriginIndex: liveOriginIndex)
    }

    private func start(route: PlannedRoute, settings: MovementSettings, drivingHome: Bool,
                       liveOriginIndex: Int? = nil) async {
        await withCommand {
            guard !isRunningAssistantPlan else { return }
            if drivingHome {
                guard goHomePhase == .driving, pendingRoute == route else { return }
                pendingRoute = nil
                homePlanNote = nil
            } else {
                guard playingRoute == nil, playingAmbient == nil else { return }
                resetGoHome()
            }
            let readyRoute: PlannedRoute
            if let liveOriginIndex {
                let location = await assistantLocation(preferFresh: true)
                guard !Task.isCancelled else { return }
                guard let origin = location, route.waypoints.indices.contains(liveOriginIndex) else {
                    message = "Parrot couldn’t find your current location. Allow location access or specify a place."
                    return
                }
                var points = route.waypoints
                points[liveOriginIndex] = origin
                guard Set(points).count >= 2 else {
                    message = "A route needs at least two different places."
                    return
                }
                do {
                    readyRoute = points == route.waypoints ? route : try await planRoute(mode: route.mode, waypoints: points)
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                    return
                }
                guard !Task.isCancelled else { return }
            } else {
                readyRoute = route
            }
            ParrotLog.write(.playback, drivingHome ? "Start Go home playback" : "Start route playback")
            await playRoute(readyRoute, settings: settings)
        }
    }

    private func playRoute(_ route: PlannedRoute, settings: MovementSettings) async {
        resetJoystick()
        message = nil
        sample = nil
        playingAmbient = nil
        playingRoute = route
        playbackID = UUID()
        requestedMovement = Self.clampedMovement(settings)
        hudContext = MovementHUDContext(route: route, repeatMode: movement.repeatMode)
        await player.start(route: route, settings: movement, target: target)
        await syncState()
    }

    func startAmbient(plan: AmbientPlan, settings: MovementSettings) async {
        guard pendingCommands == 0 else { return }
        await withCommand {
            guard !isRunningAssistantPlan, playingRoute == nil, playingAmbient == nil else { return }
            resetGoHome()
            await playAmbient(plan, settings: settings)
        }
    }

    private func playAmbient(_ plan: AmbientPlan, settings: MovementSettings, startingAt coordinate: Coordinate? = nil) async {
        resetJoystick()
        message = nil
        sample = nil
        playingRoute = nil
        playingAmbient = plan
        playbackID = UUID()
        requestedMovement = Self.clampedMovement(settings)
        ParrotLog.write(.playback, "Start ambient playback")
        await player.startAmbient(plan, settings: movement, target: target, startingAt: coordinate)
        await syncState()
    }

    private static func clampedMovement(_ settings: MovementSettings) -> MovementSettings {
        var result = settings
        let range = MovementSettings.speedPercentRange
        result.speedPercent = min(range.upperBound, max(range.lowerBound, result.speedPercent))
        return result
    }

    func setSpeedPercent(_ percent: Int) {
        guard settings.advancedControls, canAdjustPlaybackMovement else { return }
        var next = requestedMovement
        next.speedPercent = percent
        updateMovement(next)
    }

    func setSignal(_ signal: SignalSetting) {
        guard settings.advancedControls, canAdjustPlaybackMovement, playbackID != nil else { return }
        settings.manualBars = if case let .manual(level) = signal { level.rawValue } else { 0 }
    }

    func updateMovement(_ settings: MovementSettings) {
        guard !isRunningAssistantPlan, let playbackID else { return }
        requestedMovement = Self.clampedMovement(settings)
        pendingMovementID = playbackID
        guard movementTask == nil else { return }
        movementTask = Task { [weak self] in
            guard let self else { return }
            defer { movementTask = nil }
            while pendingMovementID != nil, !Task.isCancelled {
                // Coalesce repeat presses and apply changes in the same order as
                // start, pause, stop and restore, only to their original playback.
                await withCommand {
                    let requestedID = pendingMovementID
                    pendingMovementID = nil
                    guard requestedID == self.playbackID, requestedID != nil, canAdjustPlaybackMovement else { return }
                    await player.update(settings: movement)
                }
            }
        }
    }

    func pause() async {
        await withCommand {
            guard !isRunningAssistantPlan else { return }
            ParrotLog.write(.playback, "Pause playback")
            await player.pause()
            await syncState()
        }
    }
    func resume() async {
        await withCommand {
            guard !isRunningAssistantPlan else { return }
            ParrotLog.write(.playback, "Resume playback")
            if case .paused = state {
                pendingMovementID = nil
                await player.update(settings: movement)
            }
            await player.resume()
            await syncState()
        }
    }

    func redownloadDeveloperImage(progress: @escaping DDIDownloader.Progress) async throws {
        guard imageDownload == nil else { throw DDIDownloader.Failure.busy }
        let download = Task { try await control.redownloadDeveloperImage(progress: progress) }
        imageDownload = download
        defer { imageDownload = nil }
        try await withTaskCancellationHandler {
            try await download.value
        } onCancel: {
            download.cancel()
        }
    }

    func cancelDeveloperImageDownload() {
        imageDownload?.cancel()
    }

    func stop() async {
        cancelDeveloperImageDownload()
        cancelAssistantStep()
        await withCommand {
            ParrotLog.write(.playback, "Stop playback")
            resetGoHome()
            resetJoystick()
            await stopPlayback()
        }
    }

    @discardableResult
    func teleport(to coordinate: Coordinate, name: String? = nil) async -> Bool {
        await withCommand {
            ParrotLog.write(.location, "Teleport requested")
            resetGoHome()
            resetJoystick()
            await stopPlayback()
            return await writeTeleport(to: coordinate, name: name ?? "Custom spot")
        }
    }

    private func writeTeleport(to coordinate: Coordinate, name: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        teleportDestination = name
        defer { teleportDestination = nil }
        do throws(ParrotError) {
            _ = try await service.setLocation(coordinate, udid: PhoneLocationService.udid)
            ParrotLog.write(.location, "Teleport succeeded")
            placeName = name
            message = nil
            return true
        } catch {
            ParrotLog.write(.location, "Teleport failed (\(error.code)): \(error.message)", level: .error)
            if !Task.isCancelled { message = error.localizedDescription }
            return false
        }
    }

    @discardableResult
    func restore() async -> Bool {
        cancelDeveloperImageDownload()
        cancelAssistantStep()
        return await withCommand { await restoreLocation() }
    }

    @discardableResult
    private func restoreLocation() async -> Bool {
        cancelDeveloperImageDownload()
        ParrotLog.write(.location, "Restore real location requested")
        resetGoHome()
        resetJoystick()
        isRestoring = true
        defer {
            isRestoring = false
            updateKeepAlive()
        }
        await stopPlayback()
        do throws(ParrotError) {
            try await service.clearLocation(udid: PhoneLocationService.udid)
            ParrotLog.write(.location, "Restore real location succeeded")
            finishRestore()
            return true
        } catch {
            ParrotLog.write(.location, "Restore failed (\(error.code)): \(error.message)", level: .error)
            isLocationUncertain = true
            message = "Couldn't restore your real location. Try Restore again."
            return false
        }
    }

    func reloadPairing(using control: IDevicePhoneLocationControl) async {
        await withCommand {
            guard await service.reloadPairing(using: control) else { return }
            resetGoHome()
            resetJoystick()
            await stopPlayback()
            finishRestore()
        }
    }

    func setBackgrounded(_ backgrounded: Bool) { keepAlive?.setBackgrounded(backgrounded) }
    func dismissMessage() { message = nil }

    private func finishRestore() {
        startSpots.clear()
        candidateStartSpot = nil
        lastSimulatedLocationBeforeRestore = current ?? lastSimulatedLocationBeforeRestore
        realLocationRestoredAt = Date()
        isFaking = false
        isLocationUncertain = false
        current = nil
        placeName = nil
        message = nil
        updateKeepAlive()
    }

    private func stopPlayback() async {
        assistantStepTask?.cancel()
        assistantStepTask = nil
        assistantWake = nil
        assistantRun = nil
        await settlePlayback()
    }

    private func settlePlayback() async {
        playbackID = nil
        pendingMovementID = nil
        await player.stop()
        playingRoute = nil
        playingAmbient = nil
        sample = nil
        hudContext = nil
        ambientActivity = nil
        await syncState()
    }

    private func syncState() async {
        state = await player.state
        if case let .failed(error) = state {
            message = error.message
            resetGoHome()
        }
        updateKeepAlive()
        assistantWake?.yield(())
        await checkArrival()
    }

    private func updateKeepAlive() {
        if isFaking || hasPlayback {
            guard !isRestoring, let keepAlive, keepAliveID == nil else { return }
            let id = UUID()
            keepAliveID = id
            keepAlive.start(resend: { [weak self] in
                guard let self, isFaking, pendingCommands == 0 else { return }
                try await service.resend()
            }, interrupted: { [weak self] in
                guard let self, keepAliveID == id else { return }
                cancelAssistantStep()
                Task { await self.handleKeepAliveInterruption(id) }
            })
        } else {
            keepAliveID = nil
            keepAlive?.stop()
        }
    }

    private func handleKeepAliveInterruption(_ id: UUID) async {
        await withCommand {
            guard keepAliveID == id else { return }
            keepAliveID = nil
            await restoreLocation()
            if !isFaking { message = KeepAlive.interruptionMessage }
        }
    }

    private func withCommand<Result>(_ operation: () async throws -> Result) async rethrows -> Result {
        pendingCommands += 1
        await commands.enter()
        defer {
            commands.leave()
            pendingCommands -= 1
        }
        return try await operation()
    }

    // MARK: Go home

    func requestGoHome() {
        guard canGoHome else { return }
        resetJoystick()
        message = nil
        goHomePhase = .planning
        planTask = Task { [weak self] in await self?.planGoHome() }
    }

    private func planGoHome() async {
        let endpoints: (Coordinate, Coordinate)? = await withCommand {
            guard !Task.isCancelled, goHomePhase == .planning else { return nil }
            await stopPlayback()
            guard !Task.isCancelled, goHomePhase == .planning,
                  let current, let target = goHomeTarget else { return nil }
            let home = target.coordinate
            goHomeIsSavedHome = target.isSavedHome
            guard current.distance(to: home) <= 300_000 else {
                resetGoHome()
                message = "That's too far to drive. Use Restore to go back."
                return nil
            }
            return (current, home)
        }
        guard let (from, home) = endpoints else { return }
        let requestedRoads = settings.followRealRoads
        do {
            let route = try await planRoute(mode: .drive, waypoints: [from, home])
            guard !Task.isCancelled, goHomePhase == .planning else { return }
            planTask = nil
            pendingRoute = route
            if route.source == .straightLine {
                homePlanNote = requestedRoads && settings.followRealRoads
                    ? "Real roads were unavailable. This is a straight-line estimate."
                    : "This is a straight-line estimate."
            }
            goHomePhase = .confirming
        } catch {
            ParrotLog.failure(.playback, "PhoneSession.planGoHome", error)
            guard !Task.isCancelled else { return }
            resetGoHome()
            message = "Couldn't plan the drive. Use Restore to go back."
        }
    }

    func cancelGoHomeDialog() {
        guard goHomePhase == .confirming || goHomePhase == .planning else { return }
        resetGoHome()
    }

    func confirmGoHome() async {
        guard goHomePhase == .confirming, let route = pendingRoute else { return }
        goHomePhase = .driving
        let movement = MovementSettings(repeatMode: .once, gpsWobble: false, speedPercent: 100,
                                        signal: settings.preferredSignal)
        await start(route: route, settings: movement, drivingHome: true)
    }

    private func checkArrival() async {
        guard goHomePhase == .driving, case .finished = state, arrivalTask == nil,
              let destination = playingRoute?.path.last else { return }
        // Core publishes .finished before delivering the final fix. Wait for the
        // device to acknowledge the destination, including a zero-length drive.
        guard await player.lastAcknowledgedFix?.coordinate == destination,
              goHomePhase == .driving, case .finished = state, arrivalTask == nil else { return }
        arrivalTask = Task { [weak self] in
            guard let self else { return }
            await withCommand {
                guard !Task.isCancelled, goHomePhase == .driving, case .finished = state else { return }
                ParrotLog.write(.playback, "Go home destination acknowledged")
                if goHomeIsSavedHome {
                    // The final write already set the override. Stop playback and hold that fix.
                    await stopPlayback()
                    placeName = "Home"
                    arrivalTask = nil
                    resetGoHome()
                } else {
                    arrivalTask = nil
                    await restoreLocation()
                }
            }
        }
    }

    private func resetGoHome() {
        planTask?.cancel()
        planTask = nil
        arrivalTask?.cancel()
        arrivalTask = nil
        pendingRoute = nil
        homePlanNote = nil
        goHomePhase = .idle
    }

    // MARK: Joystick

    private var stickInputAvailable: Bool {
        joystickActive && isConnected && isFaking && !isLocationUncertain && !hasPlayback && goHomePhase == .idle
    }

    var canMoveStick: Bool {
        stickInputAvailable && pendingCommands == 0
    }

    var canTrackStick: Bool {
        // The stick's own location write must not disable its gesture.
        stickInputAvailable && pendingCommands == (stickCommandInFlight ? 1 : 0)
    }

    func setJoystickActive(_ active: Bool) {
        joystickActive = active
        if !active { resetJoystick() }
    }

    func setStick(heading: Double, magnitude: Double) {
        guard canTrackStick else { return }
        self.heading = heading
        self.magnitude = magnitude
        if magnitude > JoystickMath.deadZone { startMoveLoop() }
    }

    func releaseStick() {
        if !isLocked { magnitude = 0 }
    }

    func setLocked(_ on: Bool) {
        guard canMoveStick else { return }
        isLocked = on
        if !on { magnitude = 0 }
    }

    func tick(dt: Double = 1) async {
        guard !Task.isCancelled, canMoveStick, let current else { return }
        let speed = currentSpeed
        guard speed > 0 || actualSpeed > 0 else { resetJoystick(); return }
        let before = actualSpeed
        if speed > actualSpeed {
            actualSpeed = min(speed, actualSpeed + mode.accelerationLimit * dt)
        } else {
            actualSpeed = max(speed, actualSpeed - mode.decelerationLimit * dt)
        }
        if actualSpeed < 0.05 && speed == 0 { actualSpeed = 0 }
        let position = current.moved(meters: (before + actualSpeed) / 2 * dt, heading: heading)
        stickCommandInFlight = true
        defer { stickCommandInFlight = false }
        await withCommand {
            do throws(ParrotError) {
                _ = try await service.setLocation(position, udid: PhoneLocationService.udid)
                placeName = nil
            } catch {
                ParrotLog.write(.location, "Joystick command failed (\(error.code)): \(error.message)", level: .error)
                if !Task.isCancelled { message = error.localizedDescription }
                resetJoystick()
            }
        }
    }

    private func startMoveLoop() {
        guard moveTask == nil else { return }
        moveTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch {
                    ParrotLog.failure(.playback, "PhoneSession.startMoveLoop", error)
                    return
                }
                guard let self else { return }
                await tick()
            }
        }
    }

    private func resetJoystick() {
        moveTask?.cancel()
        moveTask = nil
        magnitude = 0
        actualSpeed = 0
        isLocked = false
    }
}

extension PhoneSession {
    struct AssistantProgress {
        let stepID: UUID
        let step: AssistantStep
        let number: Int
        let count: Int
        let next: String?
        let isConnecting: Bool
        let deadline: ContinuousClock.Instant?
        let estimatedSeconds: TimeInterval?
    }

    var isRunningAssistantPlan: Bool { assistantRun != nil }

    var assistantProgress: AssistantProgress? {
        guard let run = assistantRun else { return nil }
        let step = run.steps[run.index]
        let routeETA = playingRoute.map {
            $0.expectedDuration * (1 - (sample?.progress ?? 0)) * 100 / Double(movement.speedPercent)
        }
        return AssistantProgress(
            stepID: run.stepID, step: step, number: run.index + 1, count: run.steps.count,
            next: run.steps.dropFirst(run.index + 1).first?.setup.title, isConnecting: run.connecting,
            deadline: run.deadline,
            estimatedSeconds: routeETA.map { $0 + (run.connecting ? Double(step.minutes * 60) : 0) }
        )
    }

    func startAssistantPlan(_ steps: [AssistantStep], onTeleport: @escaping (AssistantPlace) -> Void = { _ in }) throws {
        let steps = try AssistantStep.validate(steps, from: current)
        guard isConnected, !hasPlayback, playingRoute == nil, playingAmbient == nil,
              !isRestoring, !isSubmittingLocation, pendingCommands == 0, goHomePhase == .idle,
              !isLocationUncertain else {
            throw AssistantToolError("Wait until the iPhone is connected and location changes have finished.")
        }
        if settings.realRoadsChoice == nil, steps.contains(where: { $0.setup.endsOnArrival }) {
            throw AssistantToolError("Choose whether to use real roads in Settings, then tap Start again.")
        }
        resetJoystick()
        message = nil
        assistantRun = AssistantRun(steps: steps, signal: settings.preferredSignal, onTeleport: onTeleport)
        updateKeepAlive()
        launchAssistantStep()
    }

    private func cancelAssistantStep() {
        assistantRun?.isStopping = true
        assistantStepTask?.cancel()
    }

    func skipAssistantStep(_ stepID: UUID) async {
        guard let run = assistantRun, !run.isStopping, run.stepID == stepID,
              run.index + 1 < run.steps.count else { return }
        assistantStepTask?.cancel()
        await advanceAssistantPlan(after: run.stepID, skipping: true)
    }

    private func launchAssistantStep() {
        guard let run = assistantRun else { return }
        assistantStepTask = Task { [weak self] in
            await self?.runAssistantStep(run.steps[run.index], signal: run.signal, id: run.stepID)
        }
    }

    private func runAssistantStep(_ step: AssistantStep, signal: SignalSetting, id: UUID) async {
        do {
            try checkAssistantStep(id)
            var movement = MovementSettings(repeatMode: .once, gpsWobble: false, signal: signal)
            switch step.setup {
            case let .teleport(place):
                let wrote = await withCommand {
                    guard !Task.isCancelled, assistantRun?.stepID == id else { return false }
                    let wrote = await writeTeleport(to: place.coordinate, name: place.name)
                    if wrote { assistantRun?.onTeleport(place) }
                    return wrote
                }
                try checkAssistantStep(id)
                guard wrote else { throw AssistantToolError(message ?? "Parrot couldn’t move to that place.") }
                if step.minutes > 0 { try await holdAssistantStep(minutes: step.minutes, id: id) }

            case let .travel(place, mode):
                let origin = try await assistantOrigin(id)
                try await playAssistantRoute(mode: mode, waypoints: [origin, place.coordinate], movement: movement,
                                             id: id, estimatedMinutes: step.minutes)

            case let .stay(place):
                guard try await assistantOrigin(id) == place.coordinate else {
                    throw AssistantToolError("Reach \(place.name) before starting this stay.")
                }
                if !isFaking {
                    // The preceding travel was already at its destination. Hold the confirmed fix.
                    try await withCommand {
                        try checkAssistantStep(id)
                        _ = try await service.setLocation(place.coordinate, udid: PhoneLocationService.udid)
                    }
                }
                try await holdAssistantStep(minutes: step.minutes, id: id)

            case let .route(stops, mode, speedPercent):
                movement.speedPercent = speedPercent ?? 100
                let origin = try await assistantOrigin(id)
                let points = stops.map(\.coordinate)
                let waypoints = points.first == origin ? points : [origin] + points
                try await playAssistantRoute(mode: mode, waypoints: waypoints, movement: movement,
                                             id: id, estimatedMinutes: step.minutes)

            case let .wander(area):
                try await runAssistantAmbient(.wander(area), mode: area.mode, step: step, movement: movement, id: id)
            case let .house(area):
                try await runAssistantAmbient(.house(area), mode: .walk, step: step, movement: movement, id: id)
            }
            try checkAssistantStep(id)
            await advanceAssistantPlan(after: id)
        } catch {
            guard !Task.isCancelled else { return }
            await withCommand {
                guard !Task.isCancelled, assistantRun?.stepID == id else { return }
                let issue = error.localizedDescription
                await stopPlayback()
                message = "Plan ended. \(issue)"
            }
        }
    }

    private func runAssistantAmbient(
        _ plan: AmbientPlan, mode: TravelMode, step: AssistantStep, movement: MovementSettings, id: UUID
    ) async throws {
        var origin = try await assistantOrigin(id)
        if let entry = try step.setup.ambientEntry(from: origin) {
            assistantRun?.connecting = true
            try await playAssistantRoute(mode: mode, waypoints: [origin, entry], movement: movement, id: id)
            try await withCommand {
                try checkAssistantStep(id)
                await settlePlayback()
                try checkAssistantStep(id)
                if case let .failed(error) = state { throw error }
            }
            origin = try await assistantOrigin(id)
            assistantRun?.connecting = false
        }
        try await withCommand {
            try checkAssistantStep(id)
            await playAmbient(plan, settings: movement, startingAt: origin)
            try checkAssistantStep(id)
            try requireAssistantPlayback()
        }
        // A Town player can be in .playing while it waits for streets and emits no phone fixes.
        try await waitForAssistantPlayback(id: id, deadline: .now + .seconds(120), awaitingFirstFix: true)
        try await holdAssistantStep(minutes: step.minutes, id: id)
    }

    private func checkAssistantStep(_ id: UUID) throws {
        try Task.checkCancellation()
        guard let run = assistantRun, run.stepID == id, !run.isStopping else { throw CancellationError() }
        guard isConnected, !isLocationUncertain else {
            throw AssistantToolError(message ?? "Check the iPhone’s connection before starting again.")
        }
    }

    private func requireAssistantPlayback() throws {
        switch state {
        case let .failed(error): throw error
        case .idle: throw AssistantToolError("Playback couldn’t start. Check the iPhone’s connection.")
        case .playing, .paused, .finished: break
        }
    }

    private func assistantOrigin(_ id: UUID) async throws -> Coordinate {
        try checkAssistantStep(id)
        let location = await assistantLocation()
        try checkAssistantStep(id)
        guard let location else {
            throw AssistantToolError("Parrot couldn’t find your current location. Allow location access or start with a Teleport step.")
        }
        return location
    }

    func assistantLocation(preferFresh: Bool = false) async -> Coordinate? {
        if let current, current.isValid, !isLocationUncertain { return current }
        if !preferFresh {
            let restoredAt = realLocationRestoredAt
            let cached = CurrentLocationChoice.cachedFix(
                map: lastRealFix, manager: startSpots.coreLocation?.cachedRealFix(restoredAt: restoredAt),
                restoredAt: restoredAt, lastSimulated: lastSimulatedLocationBeforeRestore
            )
            if let cached, cached.isRecent() { return cached.coordinate }
        }
        let real = await startSpots.freshLocation()
        guard let coordinate = real, coordinate.isValid,
              coordinate != lastSimulatedLocationBeforeRestore else {
            return nil
        }
        return coordinate
    }

    private func playAssistantRoute(
        mode: TravelMode, waypoints: [Coordinate], movement: MovementSettings, id: UUID, estimatedMinutes: Int? = nil
    ) async throws {
        guard let origin = waypoints.first, let destination = waypoints.last else {
            throw AssistantToolError("This route has no destination.")
        }
        if waypoints.allSatisfy({ $0 == origin }) { return }
        let route = try await planRoute(mode: mode, waypoints: waypoints)
        try await withCommand {
            try checkAssistantStep(id)
            guard route.path.first == origin, route.path.last == destination else {
                throw AssistantToolError("Parrot couldn’t connect the route to the plan’s stops.")
            }
            await playRoute(route, settings: movement)
            try checkAssistantStep(id)
            try requireAssistantPlayback()
        }
        let estimate = estimatedMinutes ?? AssistantStep.estimatedTravelMinutes(mode: mode, waypoints: waypoints)
        let deadline = ContinuousClock.now + assistantStepDuration(estimate * 3 + 10)
        try await waitForAssistantPlayback(id: id, destination: destination, deadline: deadline)
    }

    private func holdAssistantStep(minutes: Int, id: UUID) async throws {
        try checkAssistantStep(id)
        let deadline = ContinuousClock.now + assistantStepDuration(minutes)
        assistantRun?.deadline = deadline
        try await waitForAssistantPlayback(id: id, deadline: deadline)
    }

    /// Wake on player state changes, confirmed fixes or the timed step's deadline.
    private func waitForAssistantPlayback(
        id: UUID, destination: Coordinate? = nil, deadline: ContinuousClock.Instant? = nil,
        awaitingFirstFix: Bool = false
    ) async throws {
        let (updates, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        assistantWake = wake
        let timer = deadline.map { deadline in
            Task {
                try await ContinuousClock().sleep(until: deadline)
                wake.yield(())
            }
        }
        defer {
            timer?.cancel()
            wake.finish()
            if assistantRun?.stepID == id { assistantWake = nil }
        }
        wake.yield(())
        for await _ in updates {
            try checkAssistantStep(id)
            let playbackState = await player.state
            if case let .failed(error) = playbackState { throw error }
            if awaitingFirstFix, await player.lastAcknowledgedFix != nil { return }
            if let destination, case .finished = playbackState,
               await player.lastAcknowledgedFix?.coordinate == destination { return }
            if let deadline, ContinuousClock.now >= deadline {
                if destination != nil {
                    throw AssistantToolError("Travel took too long to reach the destination.")
                }
                if awaitingFirstFix {
                    throw AssistantToolError("The iPhone didn’t confirm the first location for this step.")
                }
                return
            }
            if (awaitingFirstFix || destination != nil || playingAmbient != nil), playbackState == .idle {
                throw AssistantToolError("Playback stopped before finishing this step.")
            }
        }
        throw CancellationError()
    }

    private func advanceAssistantPlan(after id: UUID, skipping: Bool = false) async {
        await withCommand {
            guard skipping || !Task.isCancelled else { return }
            guard var run = assistantRun, run.stepID == id, !run.isStopping else { return }
            // Fence pending writes before the next step reads the confirmed position.
            await settlePlayback()
            guard assistantRun?.isStopping == false, skipping || !Task.isCancelled else { return }
            assistantWake = nil
            if state != .idle || isLocationUncertain || !isConnected || run.index + 1 == run.steps.count {
                assistantRun = nil
                assistantStepTask = nil
                updateKeepAlive()
                return
            }
            run.index += 1
            run.stepID = UUID()
            run.deadline = nil
            run.connecting = false
            assistantRun = run
            launchAssistantStep()
        }
    }
}
