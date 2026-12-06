import Foundation
import Observation

@Observable @MainActor
final class PhoneModel {
    enum GoHomePhase: Equatable { case idle, confirming, driving }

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

    init(control: PhoneLocationControl, startSpots: StartSpotStore, driver: DriveSimulator, settings: AppSettings) {
        self.control = control; self.startSpots = startSpots; self.driver = driver; self.settings = settings
    }

    var isConnected: Bool { control.status == .ready }
    var currentSpeed: Double {
        JoystickMath.speed(mode: mode, magnitude: magnitude,
                           sliderFraction: settings.advancedControls ? sliderFraction : nil)
    }
    var homeETAMinutes: Int {
        guard let cur = current, let home = startSpots.startSpot else { return 1 }
        return max(1, Int((driver.estimatedSeconds(from: cur, to: home) / 60).rounded(.up)))
    }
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
        driveTask?.cancel(); driveTask = nil
        stopMoveLoop(); magnitude = 0; isLocked = false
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
        magnitude = 0; stopMoveLoop()
    }

    func setLocked(_ on: Bool) {
        isLocked = on
        if !on && moveTask != nil { magnitude = 0; stopMoveLoop() }
    }

    /// Advance by `dt` seconds along the current stick vector.
    func tick(dt: Double = 1) async {
        let v = currentSpeed
        guard v > 0, goHomePhase != .driving else { return }
        if current == nil { await teleport(to: mapCenter, name: nil) }
        guard let cur = current else { return }
        let next = cur.moved(meters: v * dt, heading: heading)
        do { try await control.setLocation(next); current = next } catch { message = "Couldn't change location." }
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

    func requestGoHome() { if canGoHome && goHomePhase == .idle { goHomePhase = .confirming } }
    func cancelGoHomeDialog() { if goHomePhase == .confirming { goHomePhase = .idle } }

    func confirmGoHome() {
        guard goHomePhase == .confirming, let home = startSpots.startSpot, let from = current else { return }
        goHomePhase = .driving
        stopMoveLoop(); magnitude = 0; isLocked = false
        driveTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await driver.drive(from: from, to: home) { c in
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
