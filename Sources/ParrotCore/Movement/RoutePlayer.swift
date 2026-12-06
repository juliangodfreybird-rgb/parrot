import Foundation

public actor RoutePlayer: RoutePlaying {
    public private(set) var state: PlaybackState = .idle
    public nonisolated let samples: AsyncStream<MovementSample>
    public nonisolated let stateUpdates: AsyncStream<PlaybackState>
    public nonisolated let acknowledgedFixes: AsyncStream<AcknowledgedRouteFix>
    public private(set) var lastAcknowledgedFix: AcknowledgedRouteFix?

    private enum Delivery {
        case queued
        case sending(UUID)
    }

    private let locationService: any LocationService
    private let seed: UInt64
    private let sampleContinuation: AsyncStream<MovementSample>.Continuation
    private let stateContinuation: AsyncStream<PlaybackState>.Continuation
    private let fixContinuation: AsyncStream<AcknowledgedRouteFix>.Continuation
    private var simulator: MovementSimulator?
    private var generation: UUID?
    private var driver: Task<Void, Never>?
    private var delivery: Delivery?
    private var holdTicks = 0
    private var heldLastTick = false
    private var bindingPhone: String?
    private var phoneToFence: (udid: String, binding: RouteLocationBinding)?
    private var acknowledgedSession: LocationSessionID?
    private var submittedSession: LocationSessionID?
    private var lostSessions: Set<LocationSessionID> = []
    private var stoppedEngines: Set<UUID> = []
    private var fenceTask: Task<ParrotError?, Never>?
    private var transition = UUID()

    public init(locationService: any LocationService, seed: UInt64? = nil) {
        self.locationService = locationService
        self.seed = seed ?? UInt64.random(in: .min ... .max)
        (samples, sampleContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (stateUpdates, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
        (acknowledgedFixes, fixContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        stateContinuation.yield(.idle)
    }

    deinit {
        driver?.cancel()
        sampleContinuation.finish()
        stateContinuation.finish()
        fixContinuation.finish()
    }

    public func start(route: PlannedRoute, settings: MovementSettings, target: PlaybackTarget) async {
        let operation = UUID()
        transition = operation
        let failure = await settlePlayback()
        guard transition == operation else { return }
        if let failure, case .phone = target {
            updateState(.failed(failure))
            return
        }
        if case let .phone(udid) = target {
            bindingPhone = udid
            do throws(ParrotError) {
                let binding = try await locationService.bindRouteLocation(udid: udid)
                guard transition == operation else { return }
                bindingPhone = nil
                phoneToFence = (udid, binding)
                if wasLost(binding.session) {
                    failPlayback(Self.disconnected)
                    return
                }
            } catch {
                guard transition == operation else { return }
                failPlayback(Self.playbackError(error))
                return
            }
        }
        let id = UUID()
        generation = id
        lastAcknowledgedFix = nil
        simulator = MovementSimulator(route: route, settings: settings, seed: seed)
        holdTicks = 0
        heldLastTick = false
        updateState(.playing(target))
        if let sample = simulator?.advance(by: 0) {
            sampleContinuation.yield(sample)
        }

        switch target {
        case .preview:
            driver = Task { [weak self] in
                await Self.runClock(every: .milliseconds(100)) { [weak self] in
                    await self?.tick(id: id, target: target) ?? false
                }
            }
        case let .phone(udid):
            guard let binding = phoneToFence?.binding else { return }
            let (fixes, continuation) = AsyncStream<Coordinate>.makeStream(bufferingPolicy: .bufferingNewest(1))
            driver = Task { [weak self, locationService] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [weak self] in
                        defer { continuation.finish() }
                        await Self.runClock(every: .seconds(1)) { [weak self] in
                            await self?.tick(id: id, target: target, phoneFixes: continuation) ?? false
                        }
                    }
                    group.addTask { [weak self] in
                        for await coordinate in fixes {
                            guard !Task.isCancelled else { return }
                            guard let write = await self?.beginDelivery(id: id) else { continue }
                            let result: Result<LocationSessionID, ParrotError>
                            do throws(ParrotError) {
                                let session = try await locationService.setRouteLocation(
                                    coordinate, udid: udid, binding: binding, continuing: write.previous
                                ) { [weak self] session in
                                    Task { await self?.submitted(session, write: write.token, id: id) }
                                }
                                result = .success(session)
                            } catch {
                                result = .failure(error)
                            }
                            await self?.completeDelivery(
                                write: write.token, id: id, coordinate: coordinate, udid: udid, result: result
                            )
                        }
                    }
                    await group.next()
                    group.cancelAll()
                }
            }
        }
    }

    public func handleEngineEvent(_ event: EngineEvent) {
        if let bindingPhone {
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
        updateState(.paused(target))
    }

    public func resume() {
        guard generation != nil, case let .paused(target) = state else { return }
        updateState(.playing(target))
    }

    public func update(settings: MovementSettings) {
        simulator?.update(settings: settings)
    }

    public func stop() async {
        let operation = UUID()
        transition = operation
        let failure = await settlePlayback()
        guard transition == operation else { return }
        updateState(failure.map(PlaybackState.failed) ?? .idle)
    }

    private func settlePlayback() async -> ParrotError? {
        cancelPlayback()
        guard let (udid, binding) = phoneToFence else {
            driver = nil
            return nil
        }
        let task: Task<ParrotError?, Never>
        if let fenceTask {
            task = fenceTask
        } else {
            task = Task { [locationService, driver] in
                let result = await locationService.fenceLocationWrites(udid: udid, binding: binding)
                await driver?.value
                if result == .locationUncertain {
                    return ParrotError(code: "location_uncertain", message:
                        "Parrot did not receive confirmation of every route write. Your iPhone’s location is uncertain. Try Restore real location.")
                }
                return nil
            }
            fenceTask = task
        }
        let operation = transition
        let failure = await task.value
        if transition == operation {
            fenceTask = nil
            phoneToFence = nil
            driver = nil
            delivery = nil
        }
        return failure
    }

    private func tick(
        id: UUID, target: PlaybackTarget, phoneFixes: AsyncStream<Coordinate>.Continuation? = nil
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

        guard let sample = simulator?.advance(by: seconds) else { return false }
        sampleContinuation.yield(sample)
        if sample.finished && !holding {
            updateState(.finished(target))
        }
        guard let phoneFixes else { return true }

        let recovered = heldLastTick && !sample.lagging
        heldLastTick = sample.lagging
        if sample.lagging { return true }
        if holding { holdTicks += 1 }
        if (!holding || recovered || holdTicks.isMultiple(of: 2)) && delivery == nil {
            delivery = .queued
            phoneFixes.yield(sample.reported)
        }
        return true
    }

    private func beginDelivery(id: UUID) -> (token: UUID, previous: LocationSessionID?)? {
        guard !Task.isCancelled, generation == id, case .queued = delivery else { return nil }
        switch state {
        case .playing, .finished:
            let token = UUID()
            delivery = .sending(token)
            return (token, acknowledgedSession)
        case .paused, .idle, .failed:
            delivery = nil
            return nil
        }
    }

    private func submitted(_ session: LocationSessionID, write: UUID, id: UUID) {
        guard generation == id, case .sending(write) = delivery else { return }
        submittedSession = session
        if wasLost(session) { failPlayback(Self.disconnected) }
    }

    private func completeDelivery(
        write: UUID, id: UUID, coordinate: Coordinate, udid: String, result: Result<LocationSessionID, ParrotError>
    ) {
        guard case .sending(write) = delivery else { return }
        delivery = nil
        if case let .success(session) = result {
            let fix = AcknowledgedRouteFix(coordinate: coordinate, udid: udid, session: session)
            lastAcknowledgedFix = fix
            fixContinuation.yield(fix)
        }
        guard generation == id else { return }
        switch result {
        case let .success(session):
            if wasLost(session) {
                failPlayback(Self.disconnected)
            } else {
                acknowledgedSession = session
            }
        case let .failure(error):
            failPlayback(Self.playbackError(error))
        }
        submittedSession = nil
        lostSessions.removeAll()
        stoppedEngines.removeAll()
    }

    private func wasLost(_ session: LocationSessionID) -> Bool {
        lostSessions.contains(session) || stoppedEngines.contains(session.generation)
    }

    private static func playbackError(_ error: ParrotError) -> ParrotError {
        ["device_disconnected", "engine_crashed", "no_device"].contains(error.code) ? disconnected : error
    }

    private static let disconnected = ParrotError(code: "device_disconnected", message:
        "Your iPhone disconnected, so the route stopped. Reconnect and press Start to continue.")

    private func failPlayback(_ error: ParrotError) {
        cancelPlayback()
        updateState(.failed(error))
    }

    private func cancelPlayback() {
        driver?.cancel()
        bindingPhone = nil
        generation = nil
        simulator = nil
        if case .queued = delivery { delivery = nil }
        acknowledgedSession = nil
        submittedSession = nil
        lostSessions.removeAll()
        stoppedEngines.removeAll()
    }

    private func updateState(_ newState: PlaybackState) {
        guard state != newState else { return }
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
                return
            }
            guard !Task.isCancelled, await tick() else { return }
            deadline += interval
            let now = clock.now
            if deadline <= now { deadline = now + interval }
        }
    }
}
