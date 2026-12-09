import Foundation
import ParrotCore

struct RouteWaypoint: Identifiable {
    let id = UUID()
    var pin: MapPin
}

// INTEGRATION: When the real estimator can report tower use, forward that
// result here so the map attributes only estimates based on OpenCelliD data.
protocol AttributedSignalEstimator: SignalEstimator {
    func annotateWithAttribution(_ route: PlannedRoute) async -> (route: PlannedRoute, usedTowerData: Bool)
}

extension AttributedSignalEstimator {
    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        await annotateWithAttribution(route).route
    }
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
    private let consent: RoutePlanningConsent?
    private(set) var followRealRoads: Bool?
    private let signalEstimator: (any SignalEstimator)?
    private let player: (any RoutePlaying)?
    private var planTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var sampleTask: Task<Void, Never>?
    @ObservationIgnored private var samplePublicationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSample: MovementSample?
    private var fixTask: Task<Void, Never>?
    private var ambientTask: Task<Void, Never>?
    private var onPhoneWriteUncertain: ((ParrotError) -> Void)?
    private var onPhoneFix: ((AcknowledgedRouteFix) -> Void)?
    private var forwardedFix: LocationSessionID?
    private var commandTask: Task<Void, Never>?
    private var commandID = UUID()
    private var settingsTask: Task<Void, Never>?
    private var pendingSettings: MovementSettings?
    private var shuttingDown = false

    private enum PreferenceKey {
        static let units = "routeUnits"
        static let advanced = "advancedRouteControls"
        static let speedPercent = "routeSpeedPercent"
        static let signal = "routeManualSignal"
    }

    var units: RouteUnits {
        didSet {
            defaults.set(units.rawValue, forKey: PreferenceKey.units)
            if units != oldValue { ParrotLog.write(.settings, "routeUnits=\(units.rawValue)") }
        }
    }
    var advancedControls: Bool {
        didSet {
            defaults.set(advancedControls, forKey: PreferenceKey.advanced)
            if advancedControls != oldValue {
                ParrotLog.write(.settings, "advancedRouteControls=\(advancedControls)")
                updatePlaybackSettings()
            }
        }
    }
    private(set) var speedPercent: Int
    private(set) var signalSetting: SignalSetting
    private var plannedRouteUsesTowers = false
    private var playingRouteUsesTowers = false
    var usesCellTowerData: Bool { playingRoute == nil ? plannedRouteUsesTowers : playingRouteUsesTowers }

    var mode: TravelMode = .walk {
        didSet { if mode != oldValue { replan() } }
    }
    private(set) var waypoints: [RouteWaypoint] = []
    private(set) var plannedRoute: PlannedRoute?
    private var previousRouteLine: PlannedRoute?
    var displayedRoute: PlannedRoute? { playingRoute ?? plannedRoute ?? previousRouteLine }
    private(set) var isPlanning = false
    private(set) var planningError: ParrotError?
    var settings = MovementSettings()
    var previewSpeed: PreviewSpeed = .normal

    private(set) var playbackState: PlaybackState = .idle
    private(set) var phoneFixIsUncertain = false
    private(set) var failedPhoneRoute = false
    private(set) var playingRoute: PlannedRoute?
    private(set) var playingAmbient: AmbientPlan?
    private(set) var ambientActivity: AmbientActivity?
    private(set) var target: PlaybackTarget?
    private(set) var sample: MovementSample?
    @ObservationIgnored private var hudContext: MovementHUDContext?
    private var sampleHUD: SampleHUD?
    var speedLimitSource: SpeedLimitSource? { sampleHUD?.speedLimitSource }
    var isStoppedAtRedLight: Bool { sampleHUD?.isStoppedAtRedLight ?? false }
    var isStoppedAtStopSign: Bool { sampleHUD?.isStoppedAtStopSign ?? false }

    private struct SampleHUD: Sendable {
        let speedLimitSource: SpeedLimitSource?
        let isStoppedAtRedLight: Bool
        let isStoppedAtStopSign: Bool

        @concurrent
        static func read(_ sample: MovementSample, in context: MovementHUDContext) async -> Self {
            Self(speedLimitSource: context.speedLimitSource(for: sample),
                 isStoppedAtRedLight: context.isStoppedAtRedLight(sample),
                 isStoppedAtStopSign: context.isStoppedAtStopSign(sample))
        }
    }
    private(set) var commandInProgress = false

    init(planner: (any RoutePlanner)?, player: (any RoutePlaying)?,
         signalEstimator: (any SignalEstimator)? = nil, defaults: UserDefaults = .standard,
         consent: RoutePlanningConsent? = nil) {
        self.defaults = defaults
        roadPlanner = planner
        self.consent = consent
        self.player = player
        self.signalEstimator = signalEstimator
        units = (defaults.object(forKey: PreferenceKey.units) as? String)
            .flatMap(RouteUnits.init(rawValue:)) ?? .forLocale(.current)
        advancedControls = defaults.object(forKey: PreferenceKey.advanced) as? Bool ?? false
        speedPercent = Self.clampedPercent(defaults.object(forKey: PreferenceKey.speedPercent) as? Int ?? 100)
        let manualLevel = (defaults.object(forKey: PreferenceKey.signal) as? Int).flatMap(SignalLevel.init(rawValue:))
        signalSetting = manualLevel.map(SignalSetting.manual) ?? .auto
        let savedChoice = defaults.object(forKey: Self.routePrivacyKey) as? Bool
        followRealRoads = savedChoice
        consent?.setAllowed(savedChoice == true)
    }

    var effectiveSettings: MovementSettings {
        var result = settings
        result.speedPercent = advancedControls ? speedPercent : 100
        result.signal = advancedControls ? signalSetting : .auto
        return result
    }

    func setSpeedPercent(_ percent: Int) {
        let percent = Self.clampedPercent(percent)
        guard speedPercent != percent else { return }
        speedPercent = percent
        defaults.set(percent, forKey: PreferenceKey.speedPercent)
        ParrotLog.write(.settings, "routeSpeedPercent=\(percent)")
        updatePlaybackSettings()
    }

    func setSignal(_ signal: SignalSetting) {
        guard signalSetting != signal else { return }
        signalSetting = signal
        let value = if case let .manual(level) = signal { level.rawValue } else { 0 }
        defaults.set(value, forKey: PreferenceKey.signal)
        ParrotLog.write(.settings, "routeManualSignal=\(value)")
        updatePlaybackSettings()
    }

    private static func clampedPercent(_ value: Int) -> Int {
        let range = MovementSettings.speedPercentRange
        return min(range.upperBound, max(range.lowerBound, value))
    }

    private func updatePlaybackSettings() {
        guard let player, isActive else { return }
        pendingSettings = effectiveSettings
        guard settingsTask == nil else { return }
        settingsTask = Task { [weak self] in
            guard let self else { return }
            defer { settingsTask = nil }
            while pendingSettings != nil {
                await commandTask?.value
                guard let latest = pendingSettings, isActive else { return }
                pendingSettings = nil
                await player.update(settings: latest)
            }
        }
    }

    func waitForPlaybackSettings() async {
        await settingsTask?.value
    }

    func chooseRealRoads(_ enabled: Bool) {
        guard followRealRoads != enabled else { return }
        consent?.setAllowed(enabled)
        defaults.set(enabled, forKey: Self.routePrivacyKey)
        followRealRoads = enabled
        replan()
        if !enabled, let player { Task { await player.cancelRoadPlanning() } }
    }

    var previewPosition: Coordinate? {
        guard case .preview? = target else { return nil }
        return sample?.reported
    }

    var canEdit: Bool { playingRoute == nil && playingAmbient == nil && !commandInProgress && !shuttingDown }
    var canStart: Bool { plannedRoute != nil && player != nil && canEdit }
    var canStartAmbient: Bool { player != nil && canEdit }
    /// Ambient controls can request a replacement while playback is active.
    var canBeginAmbient: Bool { player != nil && !commandInProgress && !shuttingDown }
    var canBeginRoutePreview: Bool { plannedRoute != nil && canBeginAmbient }
    var hasPhoneSession: Bool {
        if case .phone? = target { return true }
        return false
    }
    private var canStartPreview: Bool { canBeginAmbient && !hasPhoneSession && !failedPhoneRoute }
    /// A route, Wander or House session is running (or paused/finished).
    var isActive: Bool { playingRoute != nil || playingAmbient != nil }

    var canPauseOrResume: Bool {
        guard !commandInProgress, !shuttingDown else { return false }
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

    func relocate(_ id: RouteWaypoint.ID, to coordinate: Coordinate) {
        guard canEdit, coordinate.isValid, let index = waypoints.firstIndex(where: { $0.id == id }),
              waypoints[index].pin.coordinate != coordinate else { return }
        waypoints[index].pin = MapPin(coordinate: coordinate, name: "Dropped pin")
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

    /// Replaces the waypoints (saved route or GPX import) and plans again.
    /// Set by `AppModel` to add its own conditions (e.g. phone route recovery).
    var loadAllowed: () -> Bool = { true }
    var onLoadMessage: (String?) -> Void = { _ in }
    var canLoadSaved: Bool { canEdit && !hasPhoneSession && !failedPhoneRoute && loadAllowed() }
    static let loadBlockedMessage = SavedLoad.blockedMessage

    func load(mode newMode: TravelMode, points: [Coordinate]) {
        guard canLoadSaved else { onLoadMessage(Self.loadBlockedMessage); return }
        onLoadMessage(nil)
        let valid = points.filter(\.isValid)
        waypoints = valid.enumerated().map { index, point in
            RouteWaypoint(pin: MapPin(coordinate: point, name: "Point \(index + 1)"))
        }
        mode = newMode
        replan()
    }

    func clear() {
        guard canEdit else { return }
        waypoints = []
        replan()
    }

    private func replan() {
        planTask?.cancel()
        let oldLine = plannedRoute ?? previousRouteLine
        previousRouteLine = nil
        plannedRoute = nil
        planningError = nil
        plannedRouteUsesTowers = false
        let points = waypoints.map(\.pin.coordinate)
        isPlanning = false
        guard points.count >= 2, let followRealRoads else { return }
        let planner: (any RoutePlanner)? = followRealRoads ? roadPlanner : StraightLineRoutePlanner()
        guard let planner else { return }
        previousRouteLine = oldLine
        isPlanning = true
        planTask = Task { [weak self, mode, signalEstimator] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                ParrotLog.failure(.route, "RouteModel.replan", error)
                return
            }
            do throws(ParrotError) {
                let result = try await planner.plan(mode: mode, waypoints: points)
                guard !Task.isCancelled else { return }
                let annotation: (route: PlannedRoute, usedTowerData: Bool)
                if let estimator = signalEstimator as? any AttributedSignalEstimator {
                    annotation = await estimator.annotateWithAttribution(result)
                } else {
                    annotation = (await signalEstimator?.annotate(result) ?? result, false)
                }
                guard !Task.isCancelled else { return }
                self?.plannedRouteUsesTowers = annotation.usedTowerData
                self?.plannedRoute = annotation.route
            } catch {
                ParrotLog.failure(.route, "RouteModel.replan", error)
                guard !Task.isCancelled else { return }
                self?.planningError = error
            }
            self?.previousRouteLine = nil
            self?.isPlanning = false
        }
    }

    func waitForPlanning() async {
        await planTask?.value
    }

    func startListening(onPhoneWriteUncertain: ((ParrotError) -> Void)? = nil,
                        onPhoneFix: @escaping (AcknowledgedRouteFix) -> Void) {
        guard let player, stateTask == nil else { return }
        self.onPhoneWriteUncertain = onPhoneWriteUncertain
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
                enqueueSample(sample)
            }
        }
        ambientTask = Task { [weak self] in
            for await activity in player.ambientActivity {
                guard let self else { return }
                ambientActivity = playingAmbient == nil ? nil : activity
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
        guard let plannedRoute else { return }
        switch target {
        case .preview: guard canStartPreview else { return }
        case .phone: guard canStart else { return }
        }
        playingAmbient = nil
        ambientActivity = nil
        playingRouteUsesTowers = plannedRouteUsesTowers
        playingRoute = plannedRoute
        self.target = target
        resetSamplePublication()
        let settings = effectiveSettings
        hudContext = MovementHUDContext(route: plannedRoute, repeatMode: settings.repeatMode)
        await perform { player in
            await player.start(route: plannedRoute, settings: settings, target: target)
        }
    }

    func startAmbient(_ plan: AmbientPlan, target: PlaybackTarget) async {
        switch target {
        case .preview: guard canStartPreview else { return }
        case .phone: guard canStartAmbient else { return }
        }
        playingRoute = nil
        playingAmbient = plan
        ambientActivity = nil
        self.target = target
        resetSamplePublication()
        hudContext = nil
        let settings = effectiveSettings
        await perform { player in
            await player.startAmbient(plan, settings: settings, target: target)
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
        pendingSettings = nil
        await perform { await $0.stop() }
    }

    func shutdown() async {
        shuttingDown = true
        planTask?.cancel()
        await player?.invalidateForShutdown()
        await stop()
        stateTask?.cancel()
        sampleTask?.cancel()
        fixTask?.cancel()
        ambientTask?.cancel()
    }

    private func enqueueSample(_ sample: MovementSample) {
        // Coalesce movement UI updates while the player continues at its own cadence.
        pendingSample = sample
        guard samplePublicationTask == nil else { return }
        samplePublicationTask = Task { [weak self] in
            while !Task.isCancelled, await self?.publishPendingSample() == true {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    ParrotLog.failure(.route, "RouteModel.enqueueSample", error)
                    return
                }
            }
        }
    }

    private func publishPendingSample() async -> Bool {
        guard let latest = pendingSample else {
            samplePublicationTask = nil
            return false
        }
        pendingSample = nil
        let readout = if let hudContext { await SampleHUD.read(latest, in: hudContext) } else { nil as SampleHUD? }
        guard !Task.isCancelled else { return false }
        sampleHUD = readout
        sample = latest
        return true
    }

    private func resetSamplePublication() {
        samplePublicationTask?.cancel()
        samplePublicationTask = nil
        pendingSample = nil
        sampleHUD = nil
        sample = nil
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
        if case let .failed(error) = state {
            if case .phone? = target {
                failedPhoneRoute = true
                phoneFixIsUncertain = true
            }
            if error.code == "location_uncertain" {
                phoneFixIsUncertain = true
                if playbackState != state { onPhoneWriteUncertain?(error) }
            }
        } else {
            failedPhoneRoute = false
        }
        playbackState = state
        switch state {
        case .idle, .failed:
            pendingSettings = nil
            playingRoute = nil
            playingAmbient = nil
            ambientActivity = nil
            hudContext = nil
            target = nil
            resetSamplePublication()
        case .playing, .paused, .finished:
            break
        }
    }
}
