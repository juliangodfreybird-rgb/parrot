import Foundation
import ParrotCore

struct RouteWaypoint: Identifiable {
    let id = UUID()
    let pin: MapPin
}

enum PreviewSpeed: Int, CaseIterable {
    case normal = 1
    case fast = 5
    case fastest = 20
}

@Observable @MainActor
final class RouteModel {
    private static let routePrivacyKey = "followRealRoads"
    private let defaults: UserDefaults
    private let roadPlanner: (any RoutePlanner)?
    private(set) var followRealRoads: Bool?
    private let player: (any RoutePlaying)?
    private var planTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var sampleTask: Task<Void, Never>?
    private var fixTask: Task<Void, Never>?
    private var onPhoneFix: ((AcknowledgedRouteFix) -> Void)?
    private var forwardedFix: LocationSessionID?
    private var commandTask: Task<Void, Never>?
    private var commandID = UUID()

    var mode: TravelMode = .walk {
        didSet { if mode != oldValue { replan() } }
    }
    private(set) var waypoints: [RouteWaypoint] = []
    private(set) var plannedRoute: PlannedRoute?
    private(set) var isPlanning = false
    private(set) var planningError: ParrotError?
    var settings = MovementSettings()
    var previewSpeed: PreviewSpeed = .normal

    private(set) var playbackState: PlaybackState = .idle
    private(set) var phoneFixIsUncertain = false
    var writeFenceIsUncertain: Bool {
        if case let .failed(error) = playbackState { return error.code == "location_uncertain" }
        return false
    }
    private(set) var playingRoute: PlannedRoute?
    private(set) var target: PlaybackTarget?
    private(set) var sample: MovementSample?
    private(set) var commandInProgress = false

    init(planner: (any RoutePlanner)?, player: (any RoutePlaying)?, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        roadPlanner = planner
        self.player = player
        followRealRoads = defaults.object(forKey: Self.routePrivacyKey) as? Bool
    }

    func chooseRealRoads(_ enabled: Bool) {
        guard followRealRoads != enabled else { return }
        defaults.set(enabled, forKey: Self.routePrivacyKey)
        followRealRoads = enabled
        replan()
    }

    var previewPosition: Coordinate? {
        guard case .preview? = target else { return nil }
        return sample?.reported
    }

    var canEdit: Bool { playingRoute == nil && !commandInProgress }
    var canStart: Bool { plannedRoute != nil && player != nil && canEdit }

    var canPauseOrResume: Bool {
        guard !commandInProgress else { return false }
        switch playbackState {
        case .playing, .paused: return true
        default: return false
        }
    }

    func add(_ pin: MapPin) {
        guard canEdit, pin.coordinate.isValid else { return }
        waypoints.append(RouteWaypoint(pin: pin))
        replan()
    }

    func remove(_ id: RouteWaypoint.ID) {
        guard canEdit else { return }
        waypoints.removeAll { $0.id == id }
        replan()
    }

    func move(_ id: RouteWaypoint.ID, by offset: Int) {
        guard canEdit, let index = waypoints.firstIndex(where: { $0.id == id }),
              waypoints.indices.contains(index + offset), offset != 0 else { return }
        let waypoint = waypoints.remove(at: index)
        waypoints.insert(waypoint, at: index + offset)
        replan()
    }

    func clear() {
        guard canEdit else { return }
        waypoints = []
        replan()
    }

    private func replan() {
        planTask?.cancel()
        plannedRoute = nil
        planningError = nil
        let points = waypoints.map(\.pin.coordinate)
        isPlanning = false
        guard points.count >= 2, let followRealRoads else { return }
        let planner: (any RoutePlanner)? = followRealRoads ? roadPlanner : StraightLineRoutePlanner()
        guard let planner else { return }
        isPlanning = true
        planTask = Task { [weak self, mode] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch { return }
            do throws(ParrotError) {
                let result = try await planner.plan(mode: mode, waypoints: points)
                guard !Task.isCancelled else { return }
                self?.plannedRoute = result
            } catch {
                guard !Task.isCancelled else { return }
                self?.planningError = error
            }
            self?.isPlanning = false
        }
    }

    func startListening(onPhoneFix: @escaping (AcknowledgedRouteFix) -> Void) {
        guard let player, stateTask == nil else { return }
        self.onPhoneFix = onPhoneFix
        stateTask = Task { [weak self] in
            for await _ in player.stateUpdates {
                guard let self else { break }
                await commandTask?.value
                let observedCommand = commandID
                let current = await player.state
                guard !commandInProgress, observedCommand == commandID else { continue }
                applyPlaybackState(current)
            }
        }
        sampleTask = Task { [weak self] in
            for await sample in player.samples {
                guard let self, target != nil else { continue }
                self.sample = sample
            }
        }
        fixTask = Task { [weak self] in
            for await _ in player.acknowledgedFixes {
                guard let self else { return }
                await commandTask?.value
                let observedCommand = commandID
                guard let fix = await player.lastAcknowledgedFix,
                      !commandInProgress, observedCommand == commandID else { continue }
                acceptPhoneFix(fix)
            }
        }
    }

    func start(target: PlaybackTarget) async {
        guard canStart, let plannedRoute else { return }
        playingRoute = plannedRoute
        self.target = target
        sample = nil
        await perform { [settings] player in
            await player.start(route: plannedRoute, settings: settings, target: target)
        }
    }

    func handleEngineEvent(_ event: EngineEvent) async {
        await player?.handleEngineEvent(event)
    }

    func togglePause() async {
        guard canPauseOrResume else { return }
        switch playbackState {
        case .playing: await perform { await $0.pause() }
        case .paused: await perform { await $0.resume() }
        default: break
        }
    }

    func stop() async {
        await commandTask?.value
        await perform { await $0.stop() }
    }

    func shutdown() async {
        planTask?.cancel()
        await stop()
        stateTask?.cancel()
        sampleTask?.cancel()
        fixTask?.cancel()
    }

    private func acceptPhoneFix(_ fix: AcknowledgedRouteFix) {
        guard forwardedFix != fix.session else { return }
        forwardedFix = fix.session
        phoneFixIsUncertain = false
        onPhoneFix?(fix)
    }

    private func perform(_ action: @escaping (any RoutePlaying) async -> Void) async {
        guard let player, !commandInProgress else { return }
        commandInProgress = true
        commandID = UUID()
        let task = Task {
            await action(player)
            if let fix = await player.lastAcknowledgedFix { acceptPhoneFix(fix) }
            applyPlaybackState(await player.state)
            commandInProgress = false
            commandTask = nil
        }
        commandTask = task
        await task.value
    }

    private func applyPlaybackState(_ state: PlaybackState) {
        playbackState = state
        if case .failed = state, case .phone? = target { phoneFixIsUncertain = true }
        if writeFenceIsUncertain { phoneFixIsUncertain = true }
        switch state {
        case .idle, .failed:
            playingRoute = nil
            target = nil
            sample = nil
        case .playing, .paused, .finished:
            break
        }
    }
}
