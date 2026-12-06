import Foundation
import Observation
import ParrotCore

@Observable @MainActor
final class PhoneModel {
    enum GoHomePhase: Equatable { case idle, planning, confirming, driving }
    static let tooFarMeters = 300_000.0
    static let nearHomeMeters = 50.0

    let control: PhoneLocationControl
    let startSpots: StartSpotStore
    let driver: DriveSimulator
    let settings: AppSettings

    private(set) var isFaking = false
    private(set) var current: Coordinate?
    private(set) var placeName: String?
    private(set) var goHomePhase: GoHomePhase = .idle
    var message: String?

    var mapCenter = Coordinate(latitude: 37.3349, longitude: -122.0090)
    var mode: TravelMode = .walk
    var sliderFraction = 0.5
    var isLocked = false
    private(set) var heading = 0.0
    private(set) var magnitude = 0.0

    private var driveTask: Task<Void, Never>?
    private var moveTask: Task<Void, Never>?
    private var planTask: Task<Void, Never>?
    private(set) var pendingRoute: PlannedRoute?
    private(set) var actualSpeed = 0.0

    init(control: PhoneLocationControl, startSpots: StartSpotStore, driver: DriveSimulator, settings: AppSettings) {
        self.control = control; self.startSpots = startSpots; self.driver = driver; self.settings = settings
    }

    var isConnected: Bool { control.status == .ready }
    var currentSpeed: Double {
        JoystickMath.speed(mode: mode, magnitude: magnitude,
                           sliderFraction: settings.advancedControls ? sliderFraction : nil)
    }
    var homeETAText: String { pendingRoute.map { formatDuration($0.expectedDuration) } ?? "" }
    var homeDistanceText: String { pendingRoute.map { settings.unit.formatDistance(meters: $0.distanceMeters) } ?? "" }
    var canGoHome: Bool { isFaking && startSpots.startSpot != nil }

    // MARK: Teleport / restore

    func teleport(to c: Coordinate, name: String?) async {
        guard isConnected else { message = "Not connected. Open Setup first."; return }
        await startSpots.beginFake()
        do {
            try await control.setLocation(c)
            current = c; placeName = name ?? "Custom spot"; isFaking = true; message = nil
        } catch { message = "Couldn't change location." }
    }

    func restore() async {
        driveTask?.cancel(); driveTask = nil; planTask?.cancel(); planTask = nil; pendingRoute = nil
        stopMoveLoop(); magnitude = 0; actualSpeed = 0; isLocked = false
        goHomePhase = .idle
        try? await control.clear()
        startSpots.clear()
        isFaking = false; current = nil; placeName = nil
    }

    // MARK: Joystick

    func setStick(heading: Double, magnitude: Double) {
        guard goHomePhase != .driving else { return }
        self.heading = heading; self.magnitude = magnitude
        if magnitude > JoystickMath.deadZone { startMoveLoop() }
    }

    func releaseStick() {
        guard !isLocked else { return }
        magnitude = 0   // the loop keeps running until braking brings us to a stop
    }

    func setLocked(_ on: Bool) {
        isLocked = on
        if !on { magnitude = 0 }
    }

    /// Advance by `dt` seconds along the stick vector, limited by the mode's realistic acceleration.
    func tick(dt: Double = 1) async {
        guard goHomePhase != .driving else { return }
        let target = currentSpeed
        guard target > 0 || actualSpeed > 0 else { stopMoveLoop(); return }
        let before = actualSpeed
        if target > actualSpeed { actualSpeed = min(target, actualSpeed + mode.accelerationLimit * dt) }
        else { actualSpeed = max(target, actualSpeed - mode.decelerationLimit * dt) }
        if actualSpeed < 0.05 && target == 0 { actualSpeed = 0 }
        let v = (before + actualSpeed) / 2
        guard v > 0 else { if magnitude == 0 { stopMoveLoop() }; return }
        if current == nil { await teleport(to: mapCenter, name: nil) }
        guard let cur = current else { return }
        let next = cur.moved(meters: v * dt, heading: heading)
        do { try await control.setLocation(next); current = next } catch { message = "Couldn't change location." }
        if actualSpeed == 0 && magnitude == 0 { stopMoveLoop() }
    }

    private func startMoveLoop() {
        guard moveTask == nil else { return }
        moveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                await self?.tick(dt: 1)
            }
        }
    }
    private func stopMoveLoop() { moveTask?.cancel(); moveTask = nil }

    // MARK: Go home

    /// Starts "Go home": checks distance, plans the route, then asks for confirmation.
    func requestGoHome() async {
        guard canGoHome, goHomePhase == .idle, let from = current, let home = startSpots.startSpot else { return }
        let d = from.distance(to: home)
        if d < Self.nearHomeMeters { await restore(); return }
        if d > Self.tooFarMeters { message = "That's too far to drive. Use Restore to go back."; return }
        goHomePhase = .planning
        stopMoveLoop(); magnitude = 0; isLocked = false
        let useRoads = settings.followRealRoads
        let task = Task { [weak self] in
            guard let self else { return }
            let route = await driver.plan(from: from, to: home, useRoads: useRoads)
            guard !Task.isCancelled, goHomePhase == .planning else { return }
            pendingRoute = route
            goHomePhase = .confirming
        }
        planTask = task
        await task.value
    }

    func cancelGoHomeDialog() {
        guard goHomePhase == .confirming || goHomePhase == .planning else { return }
        planTask?.cancel(); planTask = nil; pendingRoute = nil; goHomePhase = .idle
    }

    func confirmGoHome() {
        guard goHomePhase == .confirming, let route = pendingRoute else { return }
        goHomePhase = .driving
        pendingRoute = nil
        let ms = MovementSettings(repeatMode: .once, gpsWobble: true, speedPercent: 100, signal: settings.signalSetting)
        driveTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await driver.play(route: route, settings: ms) { c in
                    try? await self.control.setLocation(c)
                    self.current = c
                }
                await self.restore()   // arrived: auto-Restore
            } catch {
                // Stopped: stay where we are, no restore.
            }
        }
    }

    /// Stop button: cancel the drive, keep faking at the current spot.
    func stopDrive() {
        guard goHomePhase == .driving else { return }
        driveTask?.cancel(); driveTask = nil
        goHomePhase = .idle
    }

    /// Test hook: wait for the drive to finish.
    func waitForDrive() async { await driveTask?.value }
}
