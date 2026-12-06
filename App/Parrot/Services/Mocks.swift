import Foundation
import ParrotCore

actor MockTunnelProvider: TunnelProvider {
    private(set) var status: TunnelStatus = .notInstalled
    private(set) var connectedAt: ContinuousClock.Instant?
    nonisolated let statusUpdates: AsyncStream<TunnelStatus>
    private let updates: AsyncStream<TunnelStatus>.Continuation

    init() {
        (statusUpdates, updates) = AsyncStream.makeStream()
    }

    func start() async throws(ParrotError) {
        guard status == .notInstalled else { return }
        publish(.starting)
        try? await Task.sleep(for: .milliseconds(800))
        publish(.awaitingApproval)
    }

    nonisolated func openApprovalSettings() {
        Task { await simulateApproval() }
    }

    private func simulateApproval() async {
        guard status == .awaitingApproval else { return }
        publish(.starting)
        try? await Task.sleep(for: .milliseconds(750))
        connectedAt = .now
        publish(.running)
    }

    func recheckHealth() {}

    func stop() {
        connectedAt = nil
        publish(.notInstalled)
    }

    private func publish(_ value: TunnelStatus) {
        status = value
        updates.yield(value)
    }
}

actor MockLocationService: LocationService {
    nonisolated let events: AsyncStream<EngineEvent>
    private let eventFeed: AsyncStream<EngineEvent>.Continuation
    private let tunnel: MockTunnelProvider
    private let phone = PhoneSummary(udid: "demo-iphone", name: "Demo iPhone", iosVersion: "18.6")
    private var developerModeAvailableAt: ContinuousClock.Instant?
    private var toolsPrepared = false
    private var heldCoordinate: Coordinate?
    private let generation = UUID()
    private var requestID = 0
    private var closed = false

    init(tunnel: MockTunnelProvider) {
        self.tunnel = tunnel
        (events, eventFeed) = AsyncStream.makeStream()
    }

    func devices() async throws(ParrotError) -> [PhoneSummary] {
        guard let connectedAt = await tunnel.connectedAt,
              connectedAt.duration(to: .now) >= .seconds(2) else { return [] }
        return [phone]
    }

    func readiness(udid: String) async throws(ParrotError) -> DeviceReadiness {
        let connectedAt = await tunnel.connectedAt
        let paired = connectedAt.map { $0.duration(to: .now) >= .seconds(5) } ?? false
        let developerMode = developerModeAvailableAt.map { $0 <= .now } ?? false
        guard udid == phone.udid, try await !devices().isEmpty else {
            throw ParrotError(code: "no_device", message: "Connect your iPhone with a cable and unlock it.")
        }
        return DeviceReadiness(phone: phone, paired: paired,
                               developerModeEnabled: paired ? developerMode : nil,
                               developerToolsMounted: developerMode ? toolsPrepared : nil,
                               tunnelAvailable: connectedAt != nil)
    }

    func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        guard try await readiness(udid: udid).paired else {
            throw ParrotError(code: "not_trusted", message: "Tap Trust on your iPhone to continue.")
        }
        try? await Task.sleep(for: .milliseconds(500))
        if developerModeAvailableAt == nil {
            developerModeAvailableAt = .now.advanced(by: .seconds(5))
        }
    }

    func prepareDeveloperTools(udid: String,
                               progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        guard try await readiness(udid: udid).developerModeEnabled == true else {
            throw ParrotError(code: "developer_mode_off", message: "Turn on Developer Mode on your iPhone first.")
        }
        progress(nil)
        try? await Task.sleep(for: .milliseconds(450))
        for step in 1...10 {
            try? await Task.sleep(for: .milliseconds(230))
            progress(Double(step) / 10)
        }
        toolsPrepared = true
    }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        guard try await readiness(udid: udid).isReady else {
            throw ParrotError(code: "not_ready", message: "Finish setting up your iPhone first.")
        }
        try? await Task.sleep(for: .milliseconds(650))
        guard !Task.isCancelled else { throw ParrotError(code: "cancelled", message: "The request was cancelled.") }
        guard !closed else { throw ParrotError(code: "engine_crashed", message: "The demo helper stopped.") }
        heldCoordinate = coordinate
        requestID += 1
        return LocationSessionID(generation: generation, requestID: requestID)
    }

    func bindRouteLocation(udid: String) async throws(ParrotError) -> RouteLocationBinding {
        _ = try await readiness(udid: udid)
        requestID += 1
        return RouteLocationBinding(session: LocationSessionID(generation: generation, requestID: requestID), usbDeviceID: 1)
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID {
        let session = try await setLocation(coordinate, udid: udid)
        onSubmit(session)
        return session
    }

    func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence { .settled }

    func clearLocation(udid: String) async throws(ParrotError) {
        _ = try await readiness(udid: udid)
        try? await Task.sleep(for: .milliseconds(450))
        heldCoordinate = nil
    }

    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) -> Bool {
        closed = true
        heldCoordinate = nil
        eventFeed.finish()
        return true
    }
}

struct MockRoutePlanner: RoutePlanner {
    func plan(mode: TravelMode, waypoints: [Coordinate]) async throws(ParrotError) -> PlannedRoute {
        guard waypoints.count >= 2, waypoints.allSatisfy(\.isValid) else {
            throw ParrotError(code: "invalid_waypoints", message: "Add two valid points to plan a route.")
        }
        try? await Task.sleep(for: .milliseconds(180))
        let speed: Double = switch mode {
        case .walk: 4.8 / 3.6
        case .bike: 18 / 3.6
        case .drive: 50 / 3.6
        }
        var path = [waypoints[0]]
        for (start, end) in zip(waypoints, waypoints.dropFirst()) {
            for step in 1..<24 {
                path.append(start.interpolated(to: end, fraction: Double(step) / 24))
            }
            path.append(end)
        }
        let distance = MockRoutePath(path).distance
        return PlannedRoute(mode: mode, waypoints: waypoints, path: path,
                            segments: [RouteSegment(startIndex: 0, endIndex: path.count - 1,
                                                    typicalSpeedMps: speed)],
                            distanceMeters: distance, expectedDuration: distance / speed,
                            source: .straightLine)
    }
}

actor MockRoutePlayer: RoutePlaying {
    private(set) var state: PlaybackState = .idle
    nonisolated let samples: AsyncStream<MovementSample>
    nonisolated let stateUpdates: AsyncStream<PlaybackState>
    nonisolated let acknowledgedFixes: AsyncStream<AcknowledgedRouteFix>
    private(set) var lastAcknowledgedFix: AcknowledgedRouteFix?
    private let sampleFeed: AsyncStream<MovementSample>.Continuation
    private let stateFeed: AsyncStream<PlaybackState>.Continuation
    private let fixFeed: AsyncStream<AcknowledgedRouteFix>.Continuation
    private let locationService: any LocationService
    private var worker: Task<Void, Never>?
    private var elapsedBeforeResume: TimeInterval = 0
    private var resumedAt: ContinuousClock.Instant = .now

    init(locationService: any LocationService) {
        self.locationService = locationService
        (samples, sampleFeed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (stateUpdates, stateFeed) = AsyncStream.makeStream()
        (acknowledgedFixes, fixFeed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func start(route: PlannedRoute, settings: MovementSettings, target: PlaybackTarget) async {
        if worker != nil { await stop() }
        guard !route.path.isEmpty else {
            publish(.failed(ParrotError(code: "empty_route", message: "Add points to plan a route first.")))
            return
        }

        lastAcknowledgedFix = nil
        elapsedBeforeResume = 0
        resumedAt = .now
        publish(.playing(target))
        let path = MockRoutePath(route.path)
        worker = Task { [weak self] in
            let interval = Duration.seconds(1 / target.timeScale)
            let clock = ContinuousClock()
            var nextTick = clock.now
            while !Task.isCancelled {
                guard await self?.tick(path: path, route: route, settings: settings, target: target) == true else {
                    return
                }
                nextTick += interval
                if nextTick <= clock.now { nextTick = clock.now + interval }
                try? await clock.sleep(until: nextTick)
            }
        }
    }

    func handleEngineEvent(_ event: EngineEvent) {}

    func pause() {
        guard case let .playing(target) = state else { return }
        elapsedBeforeResume = elapsed(for: target)
        publish(.paused(target))
    }

    func resume() {
        guard case let .paused(target) = state else { return }
        resumedAt = .now
        publish(.playing(target))
    }

    func stop() async {
        let pending = worker
        pending?.cancel()
        publish(.idle)
        await pending?.value
        worker = nil
    }

    private func tick(path: MockRoutePath, route: PlannedRoute,
                      settings: MovementSettings, target: PlaybackTarget) async -> Bool {
        if case .paused = state { return true }
        guard state == .playing(target) else { return false }

        let elapsed = elapsed(for: target)
        let duration = route.expectedDuration
        let finished = duration <= 0 || (settings.repeatMode == .once && elapsed >= duration)
        let progress: Double
        let returning: Bool
        if finished {
            progress = 1
            returning = false
        } else if settings.repeatMode == .backAndForth {
            let cycle = elapsed.truncatingRemainder(dividingBy: duration * 2)
            returning = cycle >= duration
            progress = (returning ? cycle - duration : cycle) / duration
        } else {
            returning = false
            progress = elapsed.truncatingRemainder(dividingBy: duration) / duration
        }

        let position = path.position(at: returning ? 1 - progress : progress)
        let sampleElapsed = finished ? duration : elapsed
        var reported = position.coordinate
        if settings.gpsWobble {
            reported.latitude = min(90, max(-90, reported.latitude + sin(sampleElapsed / 6) * 0.000027))
            reported.longitude = wrappedLongitude(reported.longitude + cos(sampleElapsed / 8) * 0.000027)
        }
        if case let .phone(udid) = target {
            do {
                let session = try await locationService.setLocation(reported, udid: udid)
                let fix = AcknowledgedRouteFix(coordinate: reported, udid: udid, session: session)
                lastAcknowledgedFix = fix
                fixFeed.yield(fix)
            } catch {
                if !Task.isCancelled { publish(.failed(error)) }
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        sampleFeed.yield(MovementSample(onPath: position.coordinate, reported: reported,
                                        speedMps: finished ? 0 : path.distance / duration,
                                        headingDegrees: (position.heading + (returning ? 180 : 0))
                                            .truncatingRemainder(dividingBy: 360),
                                        progress: progress, distanceCoveredMeters: progress * path.distance,
                                        elapsed: sampleElapsed, finished: finished))
        if finished {
            publish(.finished(target))
            return false
        }
        return true
    }

    private func elapsed(for target: PlaybackTarget) -> TimeInterval {
        let time = resumedAt.duration(to: .now).components
        let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
        return elapsedBeforeResume + seconds * target.timeScale
    }

    private func publish(_ value: PlaybackState) {
        state = value
        stateFeed.yield(value)
    }
}

private extension PlaybackTarget {
    var timeScale: Double {
        if case let .preview(scale) = self { return max(1, scale) }
        return 1
    }
}

private struct MockRoutePath {
    let points: [Coordinate]
    let cumulativeDistances: [Double]

    init(_ points: [Coordinate]) {
        self.points = points
        var distances: [Double] = [0]
        var total = 0.0
        for (start, end) in zip(points, points.dropFirst()) {
            total += start.distance(to: end)
            distances.append(total)
        }
        cumulativeDistances = distances
    }

    var distance: Double { cumulativeDistances.last ?? 0 }

    func position(at fraction: Double) -> (coordinate: Coordinate, heading: Double) {
        guard distance > 0 else { return (points[0], 0) }
        let offset = distance * fraction
        let endIndex = cumulativeDistances.indices.dropFirst().first {
            cumulativeDistances[$0] >= offset && cumulativeDistances[$0] > cumulativeDistances[$0 - 1]
        } ?? points.count - 1
        let startIndex = endIndex - 1
        let legDistance = cumulativeDistances[endIndex] - cumulativeDistances[startIndex]
        let legFraction = (offset - cumulativeDistances[startIndex]) / legDistance
        let start = points[startIndex]
        let end = points[endIndex]
        let heading = start.heading(to: end)
        if fraction == 1 { return (points[endIndex], heading) }
        return (start.interpolated(to: end, fraction: legFraction), heading)
    }
}

private extension Coordinate {
    func interpolated(to end: Coordinate, fraction: Double) -> Coordinate {
        let longitudeDelta = wrappedLongitude(end.longitude - longitude)
        return Coordinate(latitude: latitude + (end.latitude - latitude) * fraction,
                          longitude: wrappedLongitude(longitude + longitudeDelta * fraction))
    }

    func distance(to end: Coordinate) -> Double {
        let radians = Double.pi / 180
        let latitudeDelta = (end.latitude - latitude) * radians
        let longitudeDelta = wrappedLongitude(end.longitude - longitude) * radians
        let chord = pow(sin(latitudeDelta / 2), 2)
            + cos(latitude * radians) * cos(end.latitude * radians) * pow(sin(longitudeDelta / 2), 2)
        return 12_742_000 * asin(sqrt(min(1, max(0, chord))))
    }

    func heading(to end: Coordinate) -> Double {
        let radians = Double.pi / 180
        let startLatitude = latitude * radians
        let endLatitude = end.latitude * radians
        let longitudeDelta = wrappedLongitude(end.longitude - longitude) * radians
        let east = sin(longitudeDelta) * cos(endLatitude)
        let north = cos(startLatitude) * sin(endLatitude)
            - sin(startLatitude) * cos(endLatitude) * cos(longitudeDelta)
        return (atan2(east, north) / radians + 360).truncatingRemainder(dividingBy: 360)
    }
}

private func wrappedLongitude(_ longitude: Double) -> Double {
    (longitude + 540).truncatingRemainder(dividingBy: 360) - 180
}
