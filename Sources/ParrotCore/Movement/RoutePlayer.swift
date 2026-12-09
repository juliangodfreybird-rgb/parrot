import Foundation
import os

public actor RoutePlayer: RoutePlaying {
    public private(set) var state: PlaybackState = .idle
    public nonisolated let samples: AsyncStream<MovementSample>
    public nonisolated let stateUpdates: AsyncStream<PlaybackState>
    public nonisolated let acknowledgedFixes: AsyncStream<AcknowledgedRouteFix>
    public private(set) var lastAcknowledgedFix: AcknowledgedRouteFix?
    /// The failed route's phone and whether a fence confirmed its location writes.
    public private(set) var failedPhoneRoute: FailedPhoneRoute?
    public nonisolated let ambientActivity: AsyncStream<AmbientActivity?>

    public struct FailedPhoneRoute: Sendable {
        public let udid: String
        public let writesSettled: Bool
    }

    struct QueuedFix: Sendable {
        let id = UUID()
        let coordinate: Coordinate
    }

    enum Delivery {
        case idle
        case queued(UUID)
        case sending(UUID, RouteDeliveryToken)

        mutating func offer(_ coordinate: Coordinate, lagging: Bool, shouldReport: Bool) -> QueuedFix? {
            if lagging {
                revokeOutstanding()
                return nil
            }
            guard shouldReport, case .idle = self else { return nil }
            let fix = QueuedFix(coordinate: coordinate)
            self = .queued(fix.id)
            return fix
        }

        mutating func claim(_ fix: QueuedFix) -> RouteDeliveryToken? {
            guard case .queued(fix.id) = self else { return nil }
            let token = RouteDeliveryToken()
            self = .sending(fix.id, token)
            return token
        }

        mutating func discardQueued() {
            if case .queued = self { self = .idle }
        }

        mutating func revokeOutstanding() {
            if case let .sending(_, token) = self { token.revoke() }
            discardQueued()
        }
    }

    private let locationService: any LocationService
    private let seed: UInt64
    typealias PlaybackClock = @Sendable (@escaping @Sendable () async -> Bool) async -> Void
    private let previewClock: PlaybackClock
    private let phoneClock: PlaybackClock
    private let planner: (any RoutePlanner)?
    private let streetSource: OverpassStreets?
    private let townCache: TownCache?
    private var appleAccess: TownMapAccess?
    private var placesTask: Task<Void, Never>?
    private var directions: TownDirections?
    private var directionsTask: Task<Void, Never>?
    private let signalEstimator: (any SignalEstimator)?
    private let realNow: @Sendable () -> Duration
    /// Real-time minimum between town street requests, kept across sessions.
    static let minimumPlannerGap = Duration.seconds(20)
    private let plannerTimeout: Duration
    private var lastPlannerRequest: Duration?
    private var streetLookup: StreetLookup?
    private var requestedStreets = false
    /// Town needs real streets: one retry after the gap, then the session fails.
    private var streetAttempts = 0
    private var streetToken: UUID?
    static let streetsUnavailable = ParrotError(
        code: "wander_streets_unavailable",
        message: "Couldn't load the streets here — try again in a minute.")
    static let streetsNeedRoads = ParrotError(
        code: "wander_needs_real_roads",
        message: "Town needs a downloaded town that covers this area and start, or \"Use real roads\" in Settings.")
    static let noStreetsNearby = ParrotError(
        code: "wander_no_streets_nearby",
        message: "No walkable streets near the starting point or inside the Wander area.")
    /// Ambient sessions only write when the reported point changes (plus a slow keep-alive).
    static let ambientKeepAlive = Duration.seconds(60)
    private var lastWrittenReport: (coordinate: Coordinate, at: Duration)?
    private let activityContinuation: AsyncStream<AmbientActivity?>.Continuation
    private var ambient: (any AmbientSource)?
    private var planDeadlineTask: Task<Void, Never>?
    private var plannerWork: (token: UUID, task: Task<Void, Never>)?
    var isStreetLookupInFlight: Bool { plannerWork != nil }
    private var lastActivity: AmbientActivity?
    private var ambientStart: Date?
    private let sampleContinuation: AsyncStream<MovementSample>.Continuation
    private let stateContinuation: AsyncStream<PlaybackState>.Continuation
    private let fixContinuation: AsyncStream<AcknowledgedRouteFix>.Continuation
    private var simulator: MovementSimulator?
    private var generation: UUID?
    private var driver: Task<Void, Never>?
    private var delivery = Delivery.idle
    private var holdTicks = 0
    private var heldLastTick = false
    private struct PendingBinding {
        let udid: String
        let token: RouteDeliveryToken
        let task: Task<BindOutcome, Never>
    }

    private struct BindOutcome {
        let result: Result<RouteLocationBinding?, ParrotError>
        let submittedSession: LocationSessionID?

        var fenceBinding: RouteLocationBinding? {
            if case let .success(binding) = result { return binding }
            // The fence needs only the helper generation and the bind request ID.
            return submittedSession.map { RouteLocationBinding(session: $0, usbDeviceID: 0) }
        }
    }

    private var pendingBinding: PendingBinding?
    private var phoneToFence: (udid: String, binding: RouteLocationBinding)?
    private var acknowledgedSession: LocationSessionID?
    private var submittedSession: LocationSessionID?
    private var lostSessions: Set<LocationSessionID> = []
    private var stoppedEngines: Set<UUID> = []
    private var fenceTask: Task<RouteWriteSettlement, Never>?
    private var unreportedWriteUncertainty = false
    private var transition = UUID()
    private var shuttingDown = false

    public init(locationService: any LocationService, planner: (any RoutePlanner)? = nil, seed: UInt64? = nil,
                signalEstimator: (any SignalEstimator)? = nil, streetSource: OverpassStreets? = nil,
                townCache: TownCache? = nil) {
        self.init(locationService: locationService, planner: planner, seed: seed,
                  signalEstimator: signalEstimator, streetSource: streetSource, townCache: townCache) { tick in
            await Self.runClock(every: .milliseconds(100), tick: tick)
        }
    }

    init(locationService: any LocationService, planner: (any RoutePlanner)? = nil, seed: UInt64? = nil,
         signalEstimator: (any SignalEstimator)? = nil, streetSource: OverpassStreets? = nil,
         townCache: TownCache? = nil, realNow: (@Sendable () -> Duration)? = nil,
         plannerTimeout: Duration = OverpassEndpoints.streetBudget,
         phoneClock: @escaping PlaybackClock = { tick in
             await RoutePlayer.runClock(every: .seconds(1), tick: tick)
         },
         previewClock: @escaping PlaybackClock) {
        self.locationService = locationService
        self.planner = planner
        self.streetSource = streetSource
        self.townCache = townCache
        self.signalEstimator = signalEstimator
        self.plannerTimeout = plannerTimeout
        if let realNow {
            self.realNow = realNow
        } else {
            let origin = ContinuousClock.now
            self.realNow = { origin.duration(to: ContinuousClock.now) }
        }
        self.seed = seed ?? UInt64.random(in: .min ... .max)
        self.previewClock = previewClock
        self.phoneClock = phoneClock
        (samples, sampleContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (stateUpdates, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
        (acknowledgedFixes, fixContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (ambientActivity, activityContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        stateContinuation.yield(.idle)
    }

    deinit {
        pendingBinding?.token.revoke()
        delivery.revokeOutstanding()
        driver?.cancel()
        planDeadlineTask?.cancel()
        plannerWork?.task.cancel()
        placesTask?.cancel()
        directionsTask?.cancel()
        activityContinuation.finish()
        sampleContinuation.finish()
        stateContinuation.finish()
        fixContinuation.finish()
    }

    public func start(route: PlannedRoute, settings: MovementSettings, target: PlaybackTarget) async {
        ParrotLog.write(.route, "Route start requested mode=\(route.mode) points=\(route.path.count) source=\(route.source) target=\(target.diagnosticLabel)")
        await begin(.route(route), settings: settings, target: target)
    }

    public func startAmbient(_ plan: AmbientPlan, settings: MovementSettings, target: PlaybackTarget) async {
        await startAmbient(plan, settings: settings, target: target, startingAt: nil)
    }

    public func startAmbient(_ plan: AmbientPlan, settings: MovementSettings, target: PlaybackTarget,
                             startingAt coordinate: Coordinate?) async {
        switch plan {
        case let .wander(area):
            let style = if case .town = area.style { "town" } else { "park" }
            ParrotLog.write(.wander, "Wander start requested style=\(style) mode=\(area.mode) radiusMeters=\(area.radiusMeters) favorites=\(area.favorites.count) target=\(target.diagnosticLabel)")
        case let .house(area):
            ParrotLog.write(.ambient, "House start requested activityLevel=\(area.activityLevel) target=\(target.diagnosticLabel)")
        }
        await begin(.ambient(plan, startingAt: coordinate), settings: settings, target: target,
                    refreshDownloadedTown: coordinate == nil)
    }

    /// Test seam: the simulated wall-clock time at which the next ambient session begins.
    func useAmbientStart(_ date: Date?) { ambientStart = date }

    private enum Content {
        case route(PlannedRoute)
        case ambient(AmbientPlan, startingAt: Coordinate?)
    }

    private func begin(_ content: Content, settings: MovementSettings, target: PlaybackTarget,
                       refreshDownloadedTown: Bool = true) async {
        guard !shuttingDown else { return }
        let operation = UUID()
        transition = operation
        let settlingPhone = phoneToFence?.udid ?? pendingBinding?.udid ?? failedPhoneRoute?.udid
        let settlement = await settlePlayback(operation: operation)
        guard transition == operation else { return }
        if settlement == .locationUncertain, case .phone = target {
            failedPhoneRoute = settlingPhone.map { FailedPhoneRoute(udid: $0, writesSettled: false) }
            updateState(.failed(Self.locationUncertain))
            return
        }
        failedPhoneRoute = nil
        var newAmbient: (any AmbientSource)?
        var newStreetLookup: StreetLookup?
        var cachedTown: TownCache.Town?
        if case let .ambient(plan, entry) = content {
            if case let .wander(area) = plan, case .town = area.style, area.mode != .drive {
                newStreetLookup = makeStreetLookup()
            }
            let signal = await startingSignal(for: plan)
            guard transition == operation else { return }
            do throws(ParrotError) {
                newAmbient = try AmbientFactory.make(
                    plan: plan, settings: settings, seed: seed, start: ambientStart ?? Date(), signal: signal, startingAt: entry
                )
            } catch {
                ParrotLog.failure(.planner, "RoutePlayer.begin", error)
                publishActivity(nil)
                updateState(.failed(error))
                return
            }
        }
        if let townCache, let wander = newAmbient as? WanderSource, let request = wander.request,
           let cached = await townCache.lookup(for: request) {
            guard transition == operation, !Task.isCancelled else { return }
            if wander.useStreets(cached.graph) {
                cachedTown = cached.town
                newStreetLookup = nil
            }
        }
        guard transition == operation, !Task.isCancelled else { return }
        if let wander = newAmbient as? WanderSource, wander.request != nil,
           cachedTown == nil, newStreetLookup?.isAllowed() != true {
            updateState(.failed(Self.streetsNeedRoads))
            return
        }
        if case let .phone(udid) = target {
            let pending = requestBinding(udid: udid)
            pendingBinding = pending
            let outcome = await withTaskCancellationHandler {
                await pending.task.value
            } onCancel: {
                pending.token.revoke()
            }
            guard transition == operation else { return }
            if Task.isCancelled {
                await stop()
                return
            }
            switch outcome.result {
            case let .success(binding?):
                pendingBinding = nil
                phoneToFence = (udid, binding)
                if wasLost(binding.session) {
                    failPlayback(Self.disconnected)
                    return
                }
            case .success(nil):
                pendingBinding = nil
                return
            case let .failure(error):
                phoneToFence = outcome.fenceBinding.map { (udid, $0) }
                failPlayback(Self.playbackError(error))
                pendingBinding = nil
                return
            }
        }
        let id = UUID()
        generation = id
        lastAcknowledgedFix = nil
        lastWrittenReport = nil
        switch content {
        case let .route(route):
            simulator = MovementSimulator(route: route, settings: settings, seed: seed)
            ambient = nil
            publishActivity(nil)
        case .ambient:
            simulator = nil
            ambient = newAmbient
            streetLookup = newStreetLookup
            appleAccess = newStreetLookup?.places
            requestedStreets = false
            streetAttempts = 0
            streetToken = nil
            if let lookup = newStreetLookup, lookup.isAllowed() { (newAmbient as? WanderSource)?.holdForStreets() }
        }
        holdTicks = 0
        heldLastTick = false
        updateState(.playing(target))
        if let sample = advanceSimulation(by: 0) {
            publishSample(sample, for: target)
            afterAmbientAdvance(id: id)
        }

        guard generation == id else { return }
        if refreshDownloadedTown, let cachedTown, let townCache {
            Task { await townCache.refreshIfStale(cachedTown) }
        }
        switch target {
        case .preview:
            driver = Task { [weak self, previewClock] in
                await previewClock { [weak self] in
                    await self?.tick(id: id, target: target) ?? false
                }
            }
        case let .phone(udid):
            guard let binding = phoneToFence?.binding else { return }
            let (fixes, continuation) = AsyncStream<QueuedFix>.makeStream(bufferingPolicy: .bufferingNewest(1))
            driver = Task { [weak self, locationService, phoneClock] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [weak self] in
                        defer { continuation.finish() }
                        await phoneClock { [weak self] in
                            await self?.tick(id: id, target: target, phoneFixes: continuation) ?? false
                        }
                    }
                    group.addTask { [weak self] in
                        for await fix in fixes {
                            guard !Task.isCancelled else { return }
                            guard let write = await self?.beginDelivery(fix, id: id) else { continue }
                            let result: Result<LocationSessionID?, ParrotError>
                            do throws(ParrotError) {
                                let onSubmit: @Sendable (LocationSessionID) -> Void = { [weak self] session in
                                    Task { await self?.submitted(session, write: fix.id, id: id) }
                                }
                                if let revocable = locationService as? any RevocableRouteWriting {
                                    result = .success(try await revocable.setRouteLocation(
                                        fix.coordinate, udid: udid, binding: binding, continuing: write.previous,
                                        deliveryToken: write.token, onSubmit: onSubmit
                                    ))
                                } else if write.token.isRevoked {
                                    result = .success(nil)
                                } else {
                                    result = .success(try await locationService.setRouteLocation(
                                        fix.coordinate, udid: udid, binding: binding,
                                        continuing: write.previous, onSubmit: onSubmit
                                    ))
                                }
                            } catch {
                                ParrotLog.failure(.planner, "RoutePlayer.begin", error)
                                result = .failure(error)
                            }
                            await self?.completeDelivery(
                                write: fix.id, id: id, coordinate: fix.coordinate, udid: udid, result: result
                            )
                        }
                    }
                    await group.next()
                    group.cancelAll()
                }
            }
        }
    }

    private func requestBinding(udid: String) -> PendingBinding {
        let token = RouteDeliveryToken()
        let task = Task { [locationService] in
            let submitted = OSAllocatedUnfairLock<LocationSessionID?>(initialState: nil)
            let result: Result<RouteLocationBinding?, ParrotError>
            do throws(ParrotError) {
                if let revocable = locationService as? any RevocableRouteBinding {
                    result = .success(try await revocable.bindRouteLocation(udid: udid, deliveryToken: token) { session in
                        submitted.withLock { $0 = session }
                    })
                } else if token.isRevoked {
                    result = .success(nil)
                } else {
                    result = .success(try await locationService.bindRouteLocation(udid: udid))
                }
            } catch {
                ParrotLog.failure(.planner, "RoutePlayer.requestBinding", error)
                token.revoke()
                result = .failure(error)
            }
            return BindOutcome(result: result, submittedSession: token.hasStartedFrame ? submitted.withLock { $0 } : nil)
        }
        return PendingBinding(udid: udid, token: token, task: task)
    }

    public func handleEngineEvent(_ event: EngineEvent) {
        if let bindingPhone = pendingBinding?.udid {
            switch event {
            case let .sessionLost(udid, session, _) where udid.caseInsensitiveCompare(bindingPhone) == .orderedSame:
                lostSessions.insert(session)
            case let .engineStopped(engine):
                stoppedEngines.insert(engine)
            default:
                break
            }
            return
        }
        guard generation != nil, let (udid, binding) = phoneToFence else { return }
        switch event {
        case let .sessionLost(phone, session, _) where phone.caseInsensitiveCompare(udid) == .orderedSame:
            if session == binding.session || session == acknowledgedSession || session == submittedSession {
                failPlayback(Self.disconnected)
            } else if case .sending = delivery, submittedSession == nil {
                lostSessions.insert(session)
            }
        case let .engineStopped(engine):
            if engine == binding.session.generation { failPlayback(Self.disconnected) }
        default:
            break
        }
    }

    public func pause() {
        guard generation != nil, case let .playing(target) = state else { return }
        ParrotLog.write(.playback, "Pause requested")
        updateState(.paused(target))
    }

    public func resume() {
        guard generation != nil, case let .paused(target) = state else { return }
        ParrotLog.write(.playback, "Resume requested")
        updateState(.playing(target))
    }

    public func update(settings: MovementSettings) {
        ParrotLog.write(.settings, "Playback settings repeat=\(settings.repeatMode) wobble=\(settings.gpsWobble) speedPercent=\(settings.speedPercent) signal=\(settings.signal)")
        simulator?.update(settings: settings)
        ambient?.update(settings: settings)
    }

    public func invalidateForShutdown() {
        ParrotLog.write(.playback, "Playback invalidated for shutdown")
        shuttingDown = true
        transition = UUID()
        cancelPlayback()
    }

    public func stop() async {
        if state != .idle { ParrotLog.write(.playback, "Stop requested") }
        let operation = UUID()
        transition = operation
        let settlingPhone = phoneToFence?.udid ?? pendingBinding?.udid ?? failedPhoneRoute?.udid
        let settlement = await settlePlayback(operation: operation)
        guard transition == operation else { return }
        if settlement == .locationUncertain {
            failedPhoneRoute = settlingPhone.map { FailedPhoneRoute(udid: $0, writesSettled: false) }
            updateState(.failed(Self.locationUncertain))
        } else {
            failedPhoneRoute = nil
            updateState(.idle)
        }
    }

    private func settlePlayback(operation: UUID) async -> RouteWriteSettlement {
        cancelPlayback()
        guard phoneToFence != nil || pendingBinding != nil else {
            driver = nil
            if unreportedWriteUncertainty {
                unreportedWriteUncertainty = false
                return .locationUncertain
            }
            return .settled(nil)
        }
        let task: Task<RouteWriteSettlement, Never>
        if let fenceTask {
            task = fenceTask
        } else {
            task = Task { [locationService, driver, phoneToFence, pendingBinding] in
                let fenceTarget: (udid: String, binding: RouteLocationBinding)?
                if let pendingBinding {
                    let outcome = await pendingBinding.task.value
                    fenceTarget = outcome.fenceBinding.map { (pendingBinding.udid, $0) }
                } else {
                    fenceTarget = phoneToFence
                }
                guard let (udid, binding) = fenceTarget else { return .settled(nil) }
                let result: RouteWriteSettlement
                if let engine = locationService as? any RouteWriteReconciling {
                    result = await engine.reconcileLocationWrites(udid: udid, binding: binding)
                } else {
                    let fence = await locationService.fenceLocationWrites(udid: udid, binding: binding)
                    result = fence == .settled ? .settled(nil) : .locationUncertain
                }
                await driver?.value
                return result
            }
            fenceTask = task
        }
        let result = await task.value
        if transition == operation {
            fenceTask = nil
            pendingBinding = nil
            phoneToFence = nil
            driver = nil
            delivery = .idle
            if case let .settled(fix?) = result { publishFix(fix) }
        }
        return result
    }

    private func tick(
        id: UUID, target: PlaybackTarget, phoneFixes: AsyncStream<QueuedFix>.Continuation? = nil
    ) -> Bool {
        guard !Task.isCancelled, generation == id else { return false }
        let holding: Bool
        switch state {
        case .paused: return true
        case .playing: holding = false
        case .finished: holding = true
        case .idle, .failed: return false
        }
        let seconds: TimeInterval
        switch target {
        case let .preview(scale):
            seconds = scale.isFinite && scale > 0 ? 0.1 * scale : 0.1
        case .phone:
            seconds = 1
        }

        let sample: MovementSample?
        if phoneFixes != nil, simulator != nil {
            let writeInFlight: Bool
            if case .sending = delivery { writeInFlight = true } else { writeInFlight = false }
            sample = simulator?.advancePhoneTick(writeInFlight: writeInFlight, lastFix: lastWrittenReport?.coordinate)
        } else {
            // A pause can discard a queued fix. Keep the snap until the first write is acknowledged.
            let waitingForTownStartFix = phoneFixes != nil && lastWrittenReport == nil
                && (ambient as? WanderSource)?.hasAdoptedStreets == true
            sample = advanceSimulation(by: waitingForTownStartFix ? 0 : seconds)
        }
        guard let sample else { return false }
        publishSample(sample, for: target)
        afterAmbientAdvance(id: id)
        if sample.finished && !holding {
            updateState(.finished(target))
        }
        // A loading Town sample is only a map marker. It must never enter phone delivery.
        guard let phoneFixes else { return true }
        if let wander = ambient as? WanderSource, wander.request != nil, !wander.hasAdoptedStreets { return true }

        let recovered = heldLastTick && !sample.lagging
        heldLastTick = sample.lagging
        if holding && !sample.lagging { holdTicks += 1 }
        var shouldReport = !holding || recovered || holdTicks.isMultiple(of: 2)
        if ambient != nil, let last = lastWrittenReport, last.coordinate == sample.reported,
           realNow() - last.at < Self.ambientKeepAlive {
            shouldReport = false
        }
        if let fix = delivery.offer(sample.reported, lagging: sample.lagging, shouldReport: shouldReport) {
            phoneFixes.yield(fix)
        }
        return true
    }

    private struct ClaimedFix {
        let previous: LocationSessionID?
        let token: RouteDeliveryToken
    }

    private func beginDelivery(_ fix: QueuedFix, id: UUID) -> ClaimedFix? {
        guard !Task.isCancelled, generation == id else { return nil }
        switch state {
        case .playing, .finished:
            guard let token = delivery.claim(fix) else { return nil }
            return ClaimedFix(previous: acknowledgedSession, token: token)
        case .paused, .idle, .failed:
            if case .queued(fix.id) = delivery { delivery.discardQueued() }
            return nil
        }
    }

    private func submitted(_ session: LocationSessionID, write: UUID, id: UUID) {
        guard generation == id, case .sending(write, _) = delivery else { return }
        submittedSession = session
        if wasLost(session) { failPlayback(Self.disconnected) }
    }

    private func completeDelivery(
        write: UUID, id: UUID, coordinate: Coordinate, udid: String, result: Result<LocationSessionID?, ParrotError>
    ) {
        guard case .sending(write, _) = delivery else { return }
        delivery = .idle
        if case let .success(session?) = result {
            let fix = AcknowledgedRouteFix(coordinate: coordinate, udid: udid, session: session)
            publishFix(fix)
            if generation == id { lastWrittenReport = (coordinate, realNow()) }
        }
        guard generation == id else {
            // A disconnect event can precede the failed reply for the same write.
            if case .failure = result, case let .failed(error) = state, fenceTask == nil, phoneToFence != nil {
                settleWriteFailure(error, udid: udid)
            }
            return
        }
        switch result {
        case let .success(session?):
            if wasLost(session) {
                failPlayback(Self.disconnected)
            } else {
                acknowledgedSession = session
            }
        case let .failure(error):
            settleWriteFailure(Self.playbackError(error), udid: udid)
        case .success(nil):
            break
        }
        submittedSession = nil
        lostSessions.removeAll()
        stoppedEngines.removeAll()
    }

    private func publishFix(_ fix: AcknowledgedRouteFix) {
        lastAcknowledgedFix = fix
        fixContinuation.yield(fix)
    }

    private func wasLost(_ session: LocationSessionID) -> Bool {
        lostSessions.contains(session) || stoppedEngines.contains(session.generation)
    }

    private static func playbackError(_ error: ParrotError) -> ParrotError {
        ["device_disconnected", "engine_crashed", "no_device"].contains(error.code) ? disconnected : error
    }

    private static let disconnected = ParrotError(code: "device_disconnected", message:
        "Your iPhone disconnected, so the route stopped. Reconnect and press Start to continue.")

    private static let locationUncertain = ParrotError(code: "location_uncertain", message:
        "Parrot could not confirm your iPhone’s last route position. Try Restore real location.")

    private func settleWriteFailure(_ error: ParrotError, udid: String) {
        cancelPlayback()
        let operation = transition
        // The fence drains the driver, so run it outside the delivery task.
        Task {
            guard transition == operation else { return }
            let result = await settlePlayback(operation: operation)
            guard transition == operation else { return }
            failedPhoneRoute = FailedPhoneRoute(udid: udid, writesSettled: result != .locationUncertain)
            switch result {
            case .settled(nil):
                updateState(.failed(error))
            case .settled(.some):
                updateState(.failed(ParrotError(code: error.code, message:
                    "The route stopped after a location write failed. Parrot confirmed your iPhone’s last simulated location.")))
            case .locationUncertain:
                // Let a subsequent Stop hand the uncertainty to the caller's restore flow.
                unreportedWriteUncertainty = true
                updateState(.failed(Self.locationUncertain))
            }
        }
    }

    private func failPlayback(_ error: ParrotError) {
        failedPhoneRoute = (phoneToFence?.udid ?? pendingBinding?.udid).map {
            FailedPhoneRoute(udid: $0, writesSettled: false)
        }
        cancelPlayback()
        updateState(.failed(error))
    }

    private func cancelPlayback() {
        driver?.cancel()
        pendingBinding?.token.revoke()
        generation = nil
        simulator = nil
        ambient = nil
        cancelRoadPlanning()
        publishActivity(nil)
        delivery.revokeOutstanding()
        acknowledgedSession = nil
        submittedSession = nil
        lostSessions.removeAll()
        stoppedEngines.removeAll()
    }

    private func publishSample(_ sample: MovementSample, for target: PlaybackTarget) {
        if case .preview = target, let wander = ambient as? WanderSource,
           let request = wander.request, !wander.hasAdoptedStreets, request.startPoint == nil { return }
        sampleContinuation.yield(sample)
    }

    private func advanceSimulation(by seconds: TimeInterval) -> MovementSample? {
        if let ambient {
            if streetLookup?.isAllowed() == false || appleAccess?.ticket.check() == false {
                cancelRoadPlanning()
                if self.ambient == nil { return nil }
            }
            // Ambient sources integrate one simulated second at a time.
            let sample = ambient.advance(by: min(seconds, 30))
            if streetLookup != nil, (ambient as? WanderSource)?.hasAdoptedStreets == true {
                streetLookup = nil
            }
            return sample
        }
        return simulator?.advance(by: seconds)
    }

    private func publishActivity(_ activity: AmbientActivity?) {
        guard activity != lastActivity else { return }
        if activity?.kind != lastActivity?.kind, let activity {
            ParrotLog.write(.ambient, "Activity kind=\(activity.kind.rawValue)", level: .debug)
        }
        lastActivity = activity
        activityContinuation.yield(activity)
    }

    public func cancelRoadPlanning() {
        if streetLookup != nil || plannerWork != nil {
            ParrotLog.write(.network, "Cancelling pending Town street planning", level: .debug)
        }
        let wasUsingDirections = directions != nil
        streetLookup = nil
        appleAccess = nil
        placesTask?.cancel()
        placesTask = nil
        directionsTask?.cancel()
        directionsTask = nil
        directions = nil
        streetToken = nil
        planDeadlineTask?.cancel()
        planDeadlineTask = nil
        // The worker keeps its slot until it actually returns.
        plannerWork?.task.cancel()
        // Adopted street graphs remain local after consent changes.
        if generation != nil, let wander = ambient as? WanderSource,
           wander.isAwaitingStreets || wasUsingDirections {
            failPlayback(Self.streetsNeedRoads)
        }
    }

    /// An unavailable graph falls through to Apple directions when configured.
    private func streetFetchFailed() {
        ParrotLog.write(.wander, "Town street lookup returned no usable streets", level: .warning)
        if startAppleDirections(osm: []) { return }
        if streetAttempts >= 2 {
            failPlayback(Self.streetsUnavailable)
        } else {
            requestedStreets = false
        }
    }

    private func startAppleDirections(osm: [TownPlace]) -> Bool {
        guard let access = appleAccess, access.ticket.check(),
              let wander = ambient as? WanderSource, wander.request?.mode == .walk else { return false }
        planDeadlineTask?.cancel()
        planDeadlineTask = nil
        streetLookup = nil
        directions = TownDirections(access: access)
        wander.useWalkingDirections(osm: osm)
        return true
    }

    private func planWithApple(id: UUID, wander: WanderSource) {
        guard let request = wander.request, let access = appleAccess, access.ticket.check() else { return }
        if placesTask == nil {
            placesTask = Task.detached { [weak self] in
                let places = await access.places(in: request)
                await self?.applePlacesReturned(places, id: id)
            }
        }
        if directionsTask == nil, let directions, let leg = wander.requestWalkingLeg() {
            directionsTask = Task.detached { [weak self] in
                let path = await directions.path(for: leg)
                await self?.appleLegReturned(path, leg: leg, id: id)
            }
        }
    }

    private func applePlacesReturned(_ places: [TownPlace], id: UUID) {
        guard generation == id, appleAccess?.ticket.check() == true else { return }
        (ambient as? WanderSource)?.useApplePlaces(places)
    }

    private func appleLegReturned(_ path: [Coordinate]?, leg: TownDirections.Leg, id: UUID) {
        guard generation == id, appleAccess?.ticket.check() == true else { return }
        directionsTask = nil
        guard let wander = ambient as? WanderSource else { return }
        wander.useWalkingPath(path, for: leg)
        if wander.walkingDirectionsExhausted { failPlayback(Self.streetsUnavailable) }
    }

    private func makeStreetLookup() -> StreetLookup? {
        if let streetSource { return streetSource.lookup(preferPacksFrom: townCache) }
        // Preserve the explicit planner injection used by existing RoutePlayer clients.
        // Live town sessions use the street source exclusively.
        guard let planner, !(planner is ValhallaRoutePlanner) else { return nil }
        let estimator = signalEstimator
        return StreetLookup(isAllowed: { true }, result: { request in
            let end = MovementGeodesy.destination(from: request.center, bearing: 90, distance: request.radius * 0.65)
            guard var route = await ParrotLog.optionalAsync(.planner, "RoutePlayer.makeStreetLookup", operation: { try await planner.plan(mode: request.mode, waypoints: [request.center, end]) }),
                  !Task.isCancelled else { return .init() }
            if let estimator { route = await estimator.annotate(route) }
            guard !Task.isCancelled, route.source == .roads else { return .init() }
            return .init(graph: StreetGraph.fromRoute(route, inside: request))
        })
    }

    /// Publishes the status line and dispatches the town request or its single retry.
    private func afterAmbientAdvance(id: UUID) {
        guard let ambient else { return }
        publishActivity(ambient.activity)
        guard let wander = ambient as? WanderSource else { return }
        planWithApple(id: id, wander: wander)
        guard !requestedStreets, let lookup = streetLookup,
              let request = wander.request, lookup.isAllowed() else { return }
        if isStreetLookupInFlight {
            waitForPlannerSlot(id: id)
            return
        }
        let now = realNow()
        if let last = lastPlannerRequest, now - last < Self.minimumPlannerGap {
            // Rate-limited: keep holding at the start ("Loading streets…") and retry on a
            // later tick once the gap has passed.
            return
        }

        requestedStreets = true
        streetAttempts += 1
        lastPlannerRequest = now
        let token = UUID()
        streetToken = token
        let deadline = ContinuousClock.now + plannerTimeout + lookup.extraTimeout
        planDeadlineTask = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                ParrotLog.failure(.planner, "RoutePlayer.afterAmbientAdvance", error)
                return
            }
            await self?.streetLookupTimedOut(id: id, token: token)
        }
        // An uncooperative fetch must never block movement or let another request overlap.
        let task = Task.detached { [weak self] in
            let result = await lookup.result(request)
            await self?.streetLookupReturned(Task.isCancelled ? .init() : result, id: id, token: token)
        }
        plannerWork = (token, task)
    }

    private func waitForPlannerSlot(id: UUID) {
        guard planDeadlineTask == nil else { return }
        let deadline = ContinuousClock.now + plannerTimeout
        planDeadlineTask = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                ParrotLog.failure(.planner, "RoutePlayer.waitForPlannerSlot", error)
                return
            }
            await self?.plannerSlotTimedOut(id: id)
        }
    }

    private func plannerSlotTimedOut(id: UUID) {
        guard !Task.isCancelled, generation == id, streetToken == nil, isStreetLookupInFlight else { return }
        guard streetLookup?.isAllowed() == true else {
            cancelRoadPlanning()
            return
        }
        if !startAppleDirections(osm: []) { failPlayback(Self.streetsUnavailable) }
    }

    private func streetLookupTimedOut(id: UUID, token: UUID) {
        guard generation == id, streetToken == token else { return }
        ParrotLog.write(.network, "Town streets lookup timed out", level: .warning)
        streetToken = nil
        planDeadlineTask = nil
        plannerWork?.task.cancel()
        guard streetLookup?.isAllowed() == true else {
            cancelRoadPlanning()
            return
        }
        streetFetchFailed()
        if generation == id, streetLookup != nil, isStreetLookupInFlight { waitForPlannerSlot(id: id) }
    }

    private func streetLookupReturned(_ result: StreetLookup.Result, id: UUID, token: UUID) {
        guard plannerWork?.token == token else { return }
        plannerWork = nil
        planDeadlineTask?.cancel()
        planDeadlineTask = nil
        guard generation == id, streetToken == token else { return }
        streetToken = nil
        guard streetLookup?.isAllowed() == true else {
            cancelRoadPlanning()
            return
        }
        guard let graph = result.graph else {
            if !startAppleDirections(osm: result.places) { streetFetchFailed() }
            return
        }
        if let wander = ambient as? WanderSource, !wander.useStreets(graph),
           !startAppleDirections(osm: result.places) {
            failPlayback(Self.noStreetsNearby)
        }
    }

    /// The signal where an ambient session begins (a tiny route there), or nil for the default.
    private func startingSignal(for plan: AmbientPlan) async -> SignalLevel? {
        guard let signalEstimator else { return nil }
        let spot: Coordinate?
        let mode: TravelMode
        switch plan {
        case let .wander(area):
            // An old request may still be awaiting this estimator.
            guard !isStreetLookupInFlight else { return nil }
            switch area.style {
            case .town: spot = area.startPoint ?? area.center
            case let .park(paths): spot = ParkStreetGraph.startPoint(in: paths)
            }
            mode = area.mode == .drive ? .walk : area.mode
        case let .house(area):
            spot = area.outline.first { $0.isValid }
            mode = .walk
        }
        guard let spot else { return nil }
        let tiny = AmbientRoutes.straight(mode: mode, points: [spot, spot])
        return await signalEstimator.annotate(tiny).segments.first?.signalEstimate
    }

    private func updateState(_ newState: PlaybackState) {
        guard state != newState else { return }
        switch newState {
        case .idle: ParrotLog.write(.playback, "Playback idle")
        case let .playing(target): ParrotLog.write(.playback, "Playback playing target=\(target.diagnosticLabel)")
        case let .paused(target): ParrotLog.write(.playback, "Playback paused target=\(target.diagnosticLabel)")
        case let .finished(target): ParrotLog.write(.playback, "Playback finished target=\(target.diagnosticLabel)")
        case let .failed(error): ParrotLog.failure(.playback, "Playback failed", error)
        }
        state = newState
        stateContinuation.yield(newState)
    }

    private static func runClock(every interval: Duration, tick: @Sendable () async -> Bool) async {
        let clock = ContinuousClock()
        var deadline = clock.now + interval
        while !Task.isCancelled {
            do {
                try await clock.sleep(until: deadline)
            } catch {
                ParrotLog.failure(.planner, "RoutePlayer.runClock", error)
                return
            }
            guard !Task.isCancelled, await tick() else { return }
            deadline += interval
            let now = clock.now
            if deadline <= now { deadline = now + interval }
        }
    }
}

private extension PlaybackTarget {
    var diagnosticLabel: String {
        switch self {
        case .phone: "phone"
        case let .preview(scale): "preview scale=\(scale)"
        }
    }
}
