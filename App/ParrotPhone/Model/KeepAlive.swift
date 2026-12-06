import AVFoundation
import CoreLocation
import Foundation
import UserNotifications

@MainActor
protocol KeepAliveRuntime: AnyObject {
    func start(wake: @escaping @MainActor () -> Void, interrupted: @escaping @MainActor () -> Void)
    func stop()
    func requestNotifications()
    func scheduleInterruptionNotification(after seconds: TimeInterval?)
    func cancelScheduledNotification()
}

@MainActor
final class KeepAlive {
    static let interruptionMessage = "Parrot stopped faking — open Parrot to continue"
    private static let suspensionDelay: TimeInterval = 16

    private let runtime: KeepAliveRuntime
    private let interval: Duration = .seconds(4)
    private let now: @MainActor () -> ContinuousClock.Instant
    private var session: UUID?
    private var timer: Task<Void, Never>?
    private var resendTask: Task<Void, Never>?
    private var resend: (@MainActor () async throws -> Void)?
    private var interrupted: (@MainActor () -> Void)?
    private var nextTick: ContinuousClock.Instant?
    private var resendDeadline: ContinuousClock.Instant?
    private var watchdogExpiry: ContinuousClock.Instant?
    private var isBackgrounded = false
    private var requestedNotifications = false

    init(runtime: KeepAliveRuntime = SystemKeepAliveRuntime(),
         now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.runtime = runtime
        self.now = now
    }

    isolated deinit { stop() }

    func start(resend: @escaping @MainActor () async throws -> Void, interrupted: @escaping @MainActor () -> Void) {
        guard session == nil else { return }
        let id = UUID()
        session = id
        self.resend = resend
        self.interrupted = interrupted
        nextTick = now().advanced(by: interval)

        if !requestedNotifications {
            requestedNotifications = true
            runtime.requestNotifications()
        }
        runtime.start(wake: { [weak self] in
            self?.wake(session: id)
        }, interrupted: { [weak self] in
            self?.interrupt(session: id)
        })
        refreshWatchdog()
        timer = Task { [weak self, interval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval, tolerance: .milliseconds(150)) }
                catch { return }
                self?.wake(session: id)
            }
        }
    }

    func stop() {
        guard session != nil else { return }
        session = nil
        timer?.cancel()
        timer = nil
        resendTask?.cancel()
        resendTask = nil
        resend = nil
        interrupted = nil
        nextTick = nil
        resendDeadline = nil
        watchdogExpiry = nil
        runtime.cancelScheduledNotification()
        runtime.stop()
    }

    func setBackgrounded(_ backgrounded: Bool) {
        guard isBackgrounded != backgrounded else { return }
        isBackgrounded = backgrounded
        guard let session else { return }
        if backgrounded {
            refreshWatchdog()
        } else if let watchdogExpiry, now() >= watchdogExpiry {
            // The pending notification could already have fired while the process was suspended.
            interrupt(session: session, notify: false)
        } else {
            watchdogExpiry = nil
            runtime.cancelScheduledNotification()
        }
    }

    private func wake(session id: UUID) {
        guard session == id else { return }
        let now = now()
        if let watchdogExpiry, now >= watchdogExpiry {
            interrupt(session: id, notify: false)
            return
        }
        if let resendDeadline, now >= resendDeadline {
            interrupt(session: id)
            return
        }
        guard resendTask == nil, let nextTick, now >= nextTick - .milliseconds(150), let resend else { return }
        self.nextTick = now.advanced(by: interval)
        resendDeadline = now.advanced(by: .seconds(Self.suspensionDelay))
        resendTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await resend()
            } catch {
                if !Task.isCancelled { self?.interrupt(session: id) }
            }
            guard let self, session == id else { return }
            resendTask = nil
            resendDeadline = nil
            refreshWatchdog()
        }
    }

    private func refreshWatchdog() {
        // iOS doesn't call suspended code. A pending notification can still fire if
        // audio and location both stop waking Parrot and the heartbeat falls silent.
        guard session != nil, isBackgrounded else { return }
        if let watchdogExpiry, now() >= watchdogExpiry { return }
        watchdogExpiry = now().advanced(by: .seconds(Self.suspensionDelay))
        runtime.scheduleInterruptionNotification(after: Self.suspensionDelay)
    }

    private func interrupt(session id: UUID, notify: Bool = true) {
        guard session == id, let interrupted else { return }
        stop()
        if notify { runtime.scheduleInterruptionNotification(after: nil) }
        interrupted()
    }
}

@MainActor
private final class SystemKeepAliveRuntime: NSObject, KeepAliveRuntime, CLLocationManagerDelegate, UNUserNotificationCenterDelegate {
    private let notifications = UNUserNotificationCenter.current()
    private var watchdogID: String?
    private var manager: CLLocationManager?
    private var player: AVAudioPlayer?
    private var audioIsActive = false
    private var audioObservers: [any NSObjectProtocol] = []
    private var wake: (@MainActor () -> Void)?
    private var interrupted: (@MainActor () -> Void)?

    func requestNotifications() {
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert]) { _, _ in }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func start(wake: @escaping @MainActor () -> Void, interrupted: @escaping @MainActor () -> Void) {
        self.wake = wake
        self.interrupted = interrupted

        let manager = CLLocationManager()
        self.manager = manager
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        updateLocationAuthorization(manager)

        let audio = AVAudioSession.sharedInstance()
        do {
            let player = try AVAudioPlayer(data: Self.silentWave())
            player.numberOfLoops = -1
            try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audio.setActive(true)
            audioIsActive = true
            self.player = player
            _ = player.play()
        } catch {
            // The location manager can still provide background execution.
        }

        let center = NotificationCenter.default
        audioObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audio, queue: .main) { [weak self] event in
                guard event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.interrupted?() }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: audio, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.interrupted?() }
            },
        ]
    }

    func stop() {
        wake = nil
        interrupted = nil
        manager?.stopUpdatingLocation()
        manager?.allowsBackgroundLocationUpdates = false
        manager?.delegate = nil
        manager = nil

        audioObservers.forEach(NotificationCenter.default.removeObserver)
        audioObservers.removeAll()
        player?.stop()
        player = nil
        if audioIsActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioIsActive = false
        }
    }

    func scheduleInterruptionNotification(after seconds: TimeInterval?) {
        let content = UNMutableNotificationContent()
        content.body = KeepAlive.interruptionMessage
        let trigger = seconds.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        let id = UUID().uuidString
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        guard seconds != nil else {
            notifications.add(request, withCompletionHandler: nil)
            return
        }

        cancelScheduledNotification()
        watchdogID = id
        notifications.add(request) { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor in
                // An add can complete after Stop or after another heartbeat replaced it.
                if self?.watchdogID != id {
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
                }
            }
        }
    }

    func cancelScheduledNotification() {
        guard let watchdogID else { return }
        self.watchdogID = nil
        notifications.removePendingNotificationRequests(withIdentifiers: [watchdogID])
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Coordinates here are already simulated. Only the wake-up matters.
        let identifier = ObjectIdentifier(manager)
        Task { @MainActor [weak self] in
            guard let self, let manager = self.manager, ObjectIdentifier(manager) == identifier else { return }
            wake?()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let identifier = ObjectIdentifier(manager)
        Task { @MainActor [weak self] in
            guard let self, let manager = self.manager, ObjectIdentifier(manager) == identifier else { return }
            updateLocationAuthorization(manager)
        }
    }

    private func updateLocationAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        default:
            manager.stopUpdatingLocation()
        }
    }

    private static func silentWave() -> Data {
        // One second of 8 kHz, 16-bit mono PCM. Every sample is exactly zero.
        let sampleRate: UInt32 = 8_000
        let bytes = sampleRate * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36) + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(bytes)
        data.append(Data(count: Int(bytes)))
        return data
    }
}
