import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class PhoneModel {
    enum GoHomePhase: Equatable { case idle, planning, confirming, driving }
    static let tooFarMeters = 300_000.0

    let control: PhoneLocationControl
    let startSpots: StartSpotStore
    let driver: DriveSimulator
    let settings: AppSettings
    private let keepAlive: KeepAlive?

    private(set) var isFaking = false
    private(set) var current: Coordinate?
    private(set) var placeName: String?
    private(set) var goHomePhase: GoHomePhase = .idle
    private(set) var message: String?

    var mapCenter = Coordinate(latitude: 37.3349, longitude: -122.0090)
    var mode: TravelMode = .walk
    var sliderFraction = 0.5
    private(set) var isLocked = false
    private(set) var heading = 0.0
    private(set) var magnitude = 0.0

    @ObservationIgnored private(set) var driveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var moveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var planTask: Task<Void, Never>?
    private(set) var pendingRoute: PlannedRoute?
    private(set) var actualSpeed = 0.0
    private(set) var homePlanNote: String?

    private var joystickActive = true
    private var pendingLocationChanges = 0
    private var locationOperationInProgress = false
    private var locationWaiters: [CheckedContinuation<Void, Never>] = []
    private var keepAliveSession: UUID?

    init(control: PhoneLocationControl, startSpots: StartSpotStore, driver: DriveSimulator,
         settings: AppSettings, keepAlive: KeepAlive? = nil) {
        self.control = control
        self.startSpots = startSpots
        self.driver = driver
        self.settings = settings
        self.keepAlive = keepAlive
    }

    deinit {
        driveTask?.cancel()
        moveTask?.cancel()
        planTask?.cancel()
    }

    var isConnected: Bool { control.status == .ready }
    var currentSpeed: Double {
        JoystickMath.speed(mode: mode, magnitude: magnitude,
                           sliderFraction: settings.advancedControls ? sliderFraction : nil)
    }
    var homeETAText: String { pendingRoute.map { formatDuration($0.expectedDuration) } ?? "" }
    var homeDistanceText: String { pendingRoute.map { settings.unit.formatDistance(meters: $0.distanceMeters) } ?? "" }
    var canGoHome: Bool { isFaking && startSpots.startSpot != nil && pendingLocationChanges == 0 }

    // MARK: Teleport / restore

    func teleport(to coordinate: Coordinate, name: String?) async {
        guard isConnected else { message = "Not connected. Open Setup first."; return }
        interruptMovement()
        pendingLocationChanges += 1
        defer { pendingLocationChanges -= 1 }
        do {
            try await withLocationOperation { try await applyTeleport(to: coordinate, name: name) }
        } catch is CancellationError {
            return
        } catch {
            message = (error as? DeviceLinkError)?.localizedDescription ?? "Couldn't change location."
        }
    }

    private func applyTeleport(to coordinate: Coordinate, name: String?) async throws {
        try Task.checkCancellation()
        let startSpot = isFaking ? nil : await startSpots.readForFake()
        try Task.checkCancellation()
        try await writePosition(coordinate)
        startSpots.remember(startSpot)
        placeName = name ?? "Custom spot"
        isFaking = true
        message = nil
        guard let keepAlive, keepAliveSession == nil else { return }
        let session = UUID()
        keepAliveSession = session
        keepAlive.start(resend: { [weak self] in
            try await self?.resendTick()
        }, interrupted: { [weak self] in
            Task { [weak self] in await self?.handleKeepAliveInterruption(session: session) }
        })
    }

    func restore() async {
        interruptMovement()
        stopKeepAlive()
        pendingLocationChanges += 1
        defer { pendingLocationChanges -= 1 }
        await withLocationOperation { await restoreLocation() }
    }

    func reloadPairing(using control: IDevicePhoneLocationControl) async {
        pendingLocationChanges += 1
        defer { pendingLocationChanges -= 1 }
        await withLocationOperation {
            guard await control.reloadPairing() else { return }
            interruptMovement()
            finishRestore()
        }
    }

    private func stopKeepAlive() {
        keepAliveSession = nil
        keepAlive?.stop()
    }

    private func restoreLocation() async {
        stopKeepAlive()
        do {
            try await control.clear()
            finishRestore()
        } catch {
            message = "Couldn't restore your real location. Try Restore again."
        }
    }

    private func finishRestore() {
        stopKeepAlive()
        startSpots.clear()
        isFaking = false
        current = nil
        placeName = nil
        message = nil
    }

    func setBackgrounded(_ backgrounded: Bool) {
        keepAlive?.setBackgrounded(backgrounded)
    }

    private func resendTick() async throws {
        try await withLocationOperation {
            try Task.checkCancellation()
            guard isFaking, pendingLocationChanges == 0, let current else { return }
            try await control.resendTick(at: current)
        }
    }

    private func handleKeepAliveInterruption(session: UUID) async {
        pendingLocationChanges += 1
        defer { pendingLocationChanges -= 1 }
        await withLocationOperation {
            guard keepAliveSession == session else { return }
            interruptMovement()
            await restoreLocation()
            if !isFaking { message = KeepAlive.interruptionMessage }
        }
    }

    private func interruptMovement() {
        cancelGoHomeDialog()
        stopDrive()
        resetJoystick()
    }

    /// Location commands can suspend. Finish the previous command before starting another.
    private func withLocationOperation<Result>(_ operation: () async throws -> Result) async rethrows -> Result {
        if locationOperationInProgress {
            await withCheckedContinuation { locationWaiters.append($0) }
        } else {
            locationOperationInProgress = true
        }
        defer {
            if locationWaiters.isEmpty {
                locationOperationInProgress = false
            } else {
                locationWaiters.removeFirst().resume()
            }
        }
        return try await operation()
    }

    // MARK: Joystick

    private var canMoveStick: Bool {
        joystickActive && isConnected && goHomePhase == .idle && pendingLocationChanges == 0
    }

    func setJoystickActive(_ active: Bool) {
        joystickActive = active
        if !active { resetJoystick() }
    }

    func setStick(heading: Double, magnitude: Double) {
        guard canMoveStick else { return }
        self.heading = heading
        self.magnitude = magnitude
        if magnitude > JoystickMath.deadZone { startMoveLoop() }
    }

    func releaseStick() {
        guard !isLocked else { return }
        magnitude = 0
    }

    func setLocked(_ on: Bool) {
        guard canMoveStick else { return }
        isLocked = on
        if !on { magnitude = 0 }
    }

    /// Advance by `dt` seconds along the stick vector, limited by the mode's realistic acceleration.
    func tick(dt: Double = 1) async {
        await withLocationOperation {
            guard !Task.isCancelled else { return }
            guard canMoveStick else { stopMoveLoop(); return }
            let target = currentSpeed
            guard target > 0 || actualSpeed > 0 else { stopMoveLoop(); return }
            let before = actualSpeed
            if target > actualSpeed {
                actualSpeed = min(target, actualSpeed + mode.accelerationLimit * dt)
            } else {
                actualSpeed = max(target, actualSpeed - mode.decelerationLimit * dt)
            }
            if actualSpeed < 0.05 && target == 0 { actualSpeed = 0 }
            let speed = (before + actualSpeed) / 2
            do {
                if current == nil { try await applyTeleport(to: mapCenter, name: nil) }
                guard !Task.isCancelled, canMoveStick, let current else { return }
                try await writePosition(current.moved(meters: speed * dt, heading: heading))
            } catch is CancellationError {
                return
            } catch {
                message = (error as? DeviceLinkError)?.localizedDescription ?? "Couldn't change location."
                resetJoystick()
            }
            if !Task.isCancelled, actualSpeed == 0, magnitude <= JoystickMath.deadZone { stopMoveLoop() }
        }
    }

    private func writePosition(_ coordinate: Coordinate) async throws {
        do {
            try await control.setLocation(coordinate)
            current = coordinate
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            stopKeepAlive()
            throw error
        }
    }

    private func startMoveLoop() {
        guard moveTask == nil else { return }
        moveTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                await tick()
            }
        }
    }

    private func stopMoveLoop() {
        moveTask?.cancel()
        moveTask = nil
    }

    private func resetJoystick() {
        stopMoveLoop()
        magnitude = 0
        actualSpeed = 0
        isLocked = false
    }

    // MARK: Go home

    func requestGoHome() {
        guard canGoHome, goHomePhase == .idle else { return }
        if !locationOperationInProgress, let current, let home = startSpots.startSpot,
           isTooFarToDrive(from: current, to: home) { return }

        message = nil
        goHomePhase = .planning
        resetJoystick()
        planTask = Task { [weak self, driver, settings] in
            guard let (from, home) = await self?.planningEndpoints() else { return }
            let useRoads = settings.followRealRoads
            do {
                let route = try await driver.plan(from: from, to: home, useRoads: useRoads)
                try Task.checkCancellation()
                self?.finishPlanning(route, requestedRoads: useRoads)
            } catch {
                guard !Task.isCancelled else { return }
                self?.cancelGoHomeDialog()
                self?.message = "Couldn't plan the drive. Use Restore to go back."
            }
        }
    }

    private func isTooFarToDrive(from: Coordinate, to: Coordinate) -> Bool {
        guard from.distance(to: to) > Self.tooFarMeters else { return false }
        message = "That's too far to drive. Use Restore to go back."
        return true
    }

    private func planningEndpoints() async -> (Coordinate, Coordinate)? {
        await withLocationOperation {
            guard !Task.isCancelled, let current, let home = startSpots.startSpot else { return nil }
            if isTooFarToDrive(from: current, to: home) {
                cancelGoHomeDialog()
                return nil
            }
            return (current, home)
        }
    }

    private func finishPlanning(_ route: PlannedRoute, requestedRoads: Bool) {
        guard goHomePhase == .planning else { return }
        planTask = nil
        pendingRoute = route
        if route.source == .straightLine {
            homePlanNote = requestedRoads && settings.followRealRoads
                ? "Real roads were unavailable. This is a straight-line estimate."
                : "This is a straight-line estimate."
        }
        goHomePhase = .confirming
    }

    func cancelGoHomeDialog() {
        guard goHomePhase == .confirming || goHomePhase == .planning else { return }
        planTask?.cancel()
        planTask = nil
        pendingRoute = nil
        homePlanNote = nil
        goHomePhase = .idle
    }

    func confirmGoHome() {
        guard goHomePhase == .confirming, let route = pendingRoute else { return }
        goHomePhase = .driving
        pendingRoute = nil
        homePlanNote = nil
        let movement = MovementSettings(repeatMode: .once, gpsWobble: true, speedPercent: 100,
                                        signal: settings.signalSetting)
        driveTask = Task { [weak self, driver] in
            do {
                try Task.checkCancellation()
                try await driver.play(route: route, settings: movement) { coordinate in
                    try Task.checkCancellation()
                    guard let self else { throw CancellationError() }
                    try await self.withLocationOperation {
                        try Task.checkCancellation()
                        try await self.writePosition(coordinate)
                    }
                }
                try Task.checkCancellation()
                await self?.finishDrive()
            } catch {
                guard !Task.isCancelled else { return }
                self?.stopDrive()
                self?.message = "Couldn't continue the drive. You can try again or tap Restore."
            }
        }
    }

    private func finishDrive() async {
        guard !Task.isCancelled, goHomePhase == .driving else { return }
        driveTask = nil
        await restore()
    }

    /// Stop button: keep faking at the last location applied by the drive.
    func stopDrive() {
        guard goHomePhase == .driving else { return }
        driveTask?.cancel()
        driveTask = nil
        goHomePhase = .idle
    }
}
