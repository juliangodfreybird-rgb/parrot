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
        publish(.starting)
        await ParrotLog.optionalAsync(.ui, "Mocks.start", operation: { try await Task.sleep(for: .milliseconds(800)) })
        connectedAt = .now
        publish(.running)
    }

    func recheckHealth() {}

    func uninstall() {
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
            throw ParrotLog.recorded(.ui, code: "no_device", message: "Connect your iPhone with a cable and unlock it.")
        }
        return DeviceReadiness(phone: phone, paired: paired,
                               developerModeEnabled: paired ? developerMode : nil,
                               developerToolsMounted: developerMode ? toolsPrepared : nil,
                               tunnelAvailable: connectedAt != nil)
    }

    func revealDeveloperModeOption(udid: String) async throws(ParrotError) {
        guard try await readiness(udid: udid).paired else {
            throw ParrotLog.recorded(.ui, code: "not_trusted", message: "Tap Trust on your iPhone to continue.")
        }
        await ParrotLog.optionalAsync(.ui, "Mocks.revealDeveloperModeOption", operation: { try await Task.sleep(for: .milliseconds(500)) })
        if developerModeAvailableAt == nil {
            developerModeAvailableAt = .now.advanced(by: .seconds(5))
        }
    }

    func prepareDeveloperTools(udid: String,
                               progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        guard try await readiness(udid: udid).developerModeEnabled == true else {
            throw ParrotLog.recorded(.ui, code: "developer_mode_off", message: "Turn on Developer Mode on your iPhone first.")
        }
        progress(nil)
        await ParrotLog.optionalAsync(.ui, "Mocks.prepareDeveloperTools", operation: { try await Task.sleep(for: .milliseconds(450)) })
        for step in 1...10 {
            await ParrotLog.optionalAsync(.ui, "Mocks.prepareDeveloperTools", operation: { try await Task.sleep(for: .milliseconds(230)) })
            progress(Double(step) / 10)
        }
        toolsPrepared = true
    }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        guard try await readiness(udid: udid).isReady else {
            throw ParrotLog.recorded(.ui, code: "not_ready", message: "Finish setting up your iPhone first.")
        }
        await ParrotLog.optionalAsync(.ui, "Mocks.setLocation", operation: { try await Task.sleep(for: .milliseconds(650)) })
        guard !Task.isCancelled else { throw ParrotLog.recorded(.ui, code: "cancelled", message: "The request was cancelled.") }
        guard !closed else { throw ParrotLog.recorded(.ui, code: "engine_crashed", message: "The demo helper stopped.") }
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
        await ParrotLog.optionalAsync(.ui, "Mocks.clearLocation", operation: { try await Task.sleep(for: .milliseconds(450)) })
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
            throw ParrotLog.recorded(.ui, code: "invalid_waypoints", message: "Add two valid points to plan a route.")
        }
        await ParrotLog.optionalAsync(.ui, "Mocks.plan", operation: { try await Task.sleep(for: .milliseconds(180)) })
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
                                                    typicalSpeedMps: speed,
                                                    speedLimitMps: mode == .drive ? speed : nil)],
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
    nonisolated let ambientActivity: AsyncStream<AmbientActivity?>
    private let ambientFeed: AsyncStream<AmbientActivity?>.Continuation
    private var worker: Task<Void, Never>?
    private var shuttingDown = false
    private var settings = MovementSettings()
    private var movingTimeBeforeResume: TimeInterval = 0
    private var elapsedBeforeResume: TimeInterval = 0
    private var resumedAt: ContinuousClock.Instant = .now

    init(locationService: any LocationService) {
        self.locationService = locationService
        (samples, sampleFeed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (stateUpdates, stateFeed) = AsyncStream.makeStream()
        (acknowledgedFixes, fixFeed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (ambientActivity, ambientFeed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func start(route: PlannedRoute, settings: MovementSettings, target: PlaybackTarget) async {
        if worker != nil { await stop() }
        guard !shuttingDown else { return }
        guard !route.path.isEmpty else {
            publish(.failed(ParrotError(code: "empty_route", message: "Add points to plan a route first.")))
            return
        }

        lastAcknowledgedFix = nil
        self.settings = settings
        movingTimeBeforeResume = 0
        elapsedBeforeResume = 0
        resumedAt = .now
        publish(.playing(target))
        let path = MockRoutePath(route.path)
        worker = Task { [weak self] in
            let interval = Duration.seconds(1 / target.timeScale)
            let clock = ContinuousClock()
            var nextTick = clock.now
            while !Task.isCancelled {
                guard await self?.tick(path: path, route: route, target: target) == true else {
                    return
                }
                nextTick += interval
                if nextTick <= clock.now { nextTick = clock.now + interval }
                await ParrotLog.optionalAsync(.ui, "Mocks.start", operation: { try await clock.sleep(until: nextTick) })
            }
        }
    }

    func startAmbient(_ plan: AmbientPlan, settings: MovementSettings, target: PlaybackTarget) async {
        if worker != nil { await stop() }
        guard !shuttingDown else { return }
        lastAcknowledgedFix = nil
        self.settings = settings
        movingTimeBeforeResume = 0
        elapsedBeforeResume = 0
        resumedAt = .now
        publish(.playing(target))
        worker = Task { [weak self] in
            var wanderer = MockWanderer(plan: plan)
            let interval = Duration.seconds(1 / target.timeScale)
            let clock = ContinuousClock()
            var nextTick = clock.now
            while !Task.isCancelled {
                guard await self?.ambientTick(&wanderer, target: target) == true else { return }
                nextTick += interval
                if nextTick <= clock.now { nextTick = clock.now + interval }
                await ParrotLog.optionalAsync(.ui, "Mocks.startAmbient", operation: { try await clock.sleep(until: nextTick) })
            }
        }
    }

    private func ambientTick(_ wanderer: inout MockWanderer, target: PlaybackTarget) async -> Bool {
        if case .paused = state { return true }
        guard state == .playing(target) else { return false }
        let delta = timeSinceResume(for: target)
        let elapsed = elapsedBeforeResume + delta
        let step = wanderer.step(seconds: target.timeScale * speedMultiplier)
        var reported = step.position
        if settings.gpsWobble {
            reported.latitude = min(90, max(-90, reported.latitude + sin(elapsed / 6) * 0.000027))
            reported.longitude = wrappedLongitude(reported.longitude + cos(elapsed / 8) * 0.000027)
        }
        if case let .phone(udid) = target {
            do {
                let session = try await locationService.setLocation(reported, udid: udid)
                let fix = AcknowledgedRouteFix(coordinate: reported, udid: udid, session: session)
                lastAcknowledgedFix = fix
                fixFeed.yield(fix)
            } catch {
                ParrotLog.failure(.ui, "Mocks.ambientTick", error)
                if !Task.isCancelled { publish(.failed(error)) }
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        ambientFeed.yield(step.activity)
        sampleFeed.yield(MovementSample(onPath: step.position, reported: reported, speedMps: step.speed,
                                        headingDegrees: step.heading, progress: 0, distanceCoveredMeters: 0,
                                        elapsed: elapsed, finished: false, signalLevel: signalLevel()))
        return true
    }

    private func signalLevel() -> SignalLevel {
        if case let .manual(level) = settings.signal { return level }
        return .three
    }

    func handleEngineEvent(_ event: EngineEvent) {}

    func pause() {
        guard case let .playing(target) = state else { return }
        accumulateTime(for: target)
        publish(.paused(target))
    }

    func resume() {
        guard case let .paused(target) = state else { return }
        resumedAt = .now
        publish(.playing(target))
    }

    func update(settings: MovementSettings) {
        if case let .playing(target) = state { accumulateTime(for: target) }
        let range = MovementSettings.speedPercentRange
        self.settings.speedPercent = min(range.upperBound, max(range.lowerBound, settings.speedPercent))
        self.settings.signal = settings.signal
        self.settings.gpsWobble = settings.gpsWobble
    }

    func cancelRoadPlanning() {}

    func invalidateForShutdown() {
        shuttingDown = true
        worker?.cancel()
    }

    func stop() async {
        ambientFeed.yield(nil)
        let pending = worker
        pending?.cancel()
        publish(.idle)
        await pending?.value
        worker = nil
    }

    private func tick(path: MockRoutePath, route: PlannedRoute,
                      target: PlaybackTarget) async -> Bool {
        if case .paused = state { return true }
        guard state == .playing(target) else { return false }

        let delta = timeSinceResume(for: target)
        let elapsed = elapsedBeforeResume + delta
        let movingTime = movingTimeBeforeResume + delta * speedMultiplier
        let duration = route.expectedDuration
        let finished = duration <= 0 || (settings.repeatMode == .once && movingTime >= duration)
        let progress: Double
        let returning: Bool
        if finished {
            progress = 1
            returning = false
        } else if settings.repeatMode == .backAndForth {
            let cycle = movingTime.truncatingRemainder(dividingBy: duration * 2)
            returning = cycle >= duration
            progress = (returning ? cycle - duration : cycle) / duration
        } else {
            returning = false
            progress = movingTime.truncatingRemainder(dividingBy: duration) / duration
        }

        let position = path.position(at: returning ? 1 - progress : progress)
        let sampleElapsed = elapsed
        let segment = route.segments.first { $0.startIndex <= position.edge && position.edge < $0.endIndex }
        let signal: SignalLevel = switch settings.signal {
        case .auto: segment?.signalEstimate ?? .three
        case let .manual(level): level
        }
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
                ParrotLog.failure(.ui, "Mocks.tick", error)
                if !Task.isCancelled { publish(.failed(error)) }
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        sampleFeed.yield(MovementSample(onPath: position.coordinate, reported: reported,
                                        speedMps: finished ? 0 : path.distance / duration * speedMultiplier,
                                        headingDegrees: (position.heading + (returning ? 180 : 0))
                                            .truncatingRemainder(dividingBy: 360),
                                        progress: progress, distanceCoveredMeters: progress * path.distance,
                                        elapsed: sampleElapsed, finished: finished,
                                        speedLimitMps: segment?.speedLimitMps, signalLevel: signal))
        if finished {
            publish(.finished(target))
            return false
        }
        return true
    }

    private var speedMultiplier: Double { Double(settings.speedPercent) / 100 }

    private func accumulateTime(for target: PlaybackTarget) {
        let delta = timeSinceResume(for: target)
        elapsedBeforeResume += delta
        movingTimeBeforeResume += delta * speedMultiplier
        resumedAt = .now
    }

    private func timeSinceResume(for target: PlaybackTarget) -> TimeInterval {
        let time = resumedAt.duration(to: .now).components
        let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
        return seconds * target.timeScale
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

    func position(at fraction: Double) -> (coordinate: Coordinate, heading: Double, edge: Int) {
        guard distance > 0 else { return (points[0], 0, 0) }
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
        if fraction == 1 { return (points[endIndex], heading, startIndex) }
        return (start.interpolated(to: end, fraction: legFraction), heading, startIndex)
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

struct MockSignalEstimator: SignalEstimator {
    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        var annotated = route
        let pattern: [SignalLevel] = [.four, .three, .two, .three, .four, .three, .one, .two]
        if route.segments.count == 1, let segment = route.segments.first,
           segment.endIndex > segment.startIndex {
            let edges = segment.endIndex - segment.startIndex
            let parts = min(edges, pattern.count)
            annotated.segments = (0..<parts).map { part in
                var section = segment
                section.startIndex = segment.startIndex + edges * part / parts
                section.endIndex = segment.startIndex + edges * (part + 1) / parts
                return section
            }
        }
        for index in annotated.segments.indices {
            let level: SignalLevel = switch annotated.segments[index].roadKind {
            case .tunnel: .one
            case .ferry, .track: .two
            default: pattern[index % pattern.count]
            }
            annotated.segments[index].signalEstimate = level
        }
        return annotated
    }
}

actor MockCellTowerData: CellTowerData {
    nonisolated let availableCountries = [
        CellTowerCountry(isoCode: "AU", name: "Australia", mobileCountryCodes: [505]),
        CellTowerCountry(isoCode: "CA", name: "Canada", mobileCountryCodes: [302]),
        CellTowerCountry(isoCode: "FR", name: "France", mobileCountryCodes: [208]),
        CellTowerCountry(isoCode: "DE", name: "Germany", mobileCountryCodes: [262]),
        CellTowerCountry(isoCode: "GB", name: "United Kingdom", mobileCountryCodes: [234, 235]),
        CellTowerCountry(isoCode: "US", name: "United States", mobileCountryCodes: Array(310...316)),
    ]

    private var tokenSaved = false
    private var installed: [String: CellTowerCountry] = [:]

    func installedCountries() -> [CellTowerCountry] {
        availableCountries.compactMap { installed[$0.id] }
    }

    func hasToken() -> Bool { tokenSaved }

    func setToken(_ token: String?) {
        tokenSaved = token?.isEmpty == false
    }

    func download(countryCode: String, progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError) {
        guard tokenSaved else {
            throw ParrotLog.recorded(.ui, code: "missing_token", message: "Save your OpenCelliD token before downloading.")
        }
        guard var country = availableCountries.first(where: { $0.id == countryCode }) else {
            throw ParrotLog.recorded(.ui, code: "unknown_country", message: "Choose a country to download.")
        }

        progress(nil)
        for step in 1...20 {
            do {
                try await Task.sleep(for: .milliseconds(120))
                try Task.checkCancellation()
            } catch {
                ParrotLog.failure(.ui, "Mocks.download", error)
                throw ParrotLog.recorded(.ui, code: "cancelled", message: "Download cancelled.")
            }
            progress(Double(step) / 20)
        }
        country.towerCount = country.mobileCountryCodes.count * 18_426
        country.downloadedAt = .now
        installed[countryCode] = country
    }

    func remove(countryCode: String) {
        installed.removeValue(forKey: countryCode)
    }
}


/// Demo-mode stand-in for Wander and House: a dot drifting inside the area, lingering at favourites.
private struct MockWanderer {
    let plan: AmbientPlan
    var position: Coordinate
    var target: Coordinate
    var targetName: String?
    var lingerLeft: TimeInterval = 0
    var lingerName: String?
    var clock: TimeInterval = 0
    var heading: Double = 0
    var rng = SystemRandomNumberGenerator()

    init(plan: AmbientPlan) {
        self.plan = plan
        switch plan {
        case let .wander(area): position = area.center
        case let .house(area): position = area.outline.first ?? Coordinate(latitude: 0, longitude: 0)
        }
        if case let .house(area) = plan, !area.outline.isEmpty {
            position = Coordinate(latitude: area.outline.map(\.latitude).reduce(0, +) / Double(area.outline.count),
                                  longitude: area.outline.map(\.longitude).reduce(0, +) / Double(area.outline.count))
        }
        target = position
        pickTarget()
    }

    mutating func pickTarget() {
        switch plan {
        case let .wander(area):
            if let spot = area.favorites.randomElement(using: &rng), Bool.random(using: &rng) {
                target = spot.coordinate
                targetName = spot.name ?? "a favourite spot"
            } else {
                let angle = Double.random(in: 0..<(2 * .pi), using: &rng)
                let distance = area.radiusMeters * Double.random(in: 0.1...0.9, using: &rng).squareRoot()
                target = area.center.offset(meters: distance, angle: angle)
                targetName = nil
            }
        case let .house(area):
            guard let box = area.boundingBox else { return }
            for _ in 0..<30 {
                let candidate = Coordinate(latitude: Double.random(in: box.minLat...box.maxLat, using: &rng),
                                           longitude: Double.random(in: box.minLon...box.maxLon, using: &rng))
                if AmbientGeometry.contains(candidate, in: area.outline) { target = candidate; break }
            }
            targetName = nil
        }
    }

    mutating func step(seconds: TimeInterval) -> (position: Coordinate, speed: Double, heading: Double, activity: AmbientActivity?) {
        clock += seconds
        if lingerLeft > 0 {
            lingerLeft -= seconds
            let text = lingerName.map { "Hanging out at \($0)" } ?? "Taking a break"
            return (position, 0, heading, AmbientActivity(kind: .lingering, description: text,
                                                          until: Date().addingTimeInterval(max(0, lingerLeft))))
        }
        var speed: Double
        switch plan {
        case let .wander(area): speed = area.mode == .bike ? 4.5 : 1.4
        case .house: speed = 0.5
        }
        // Keep the demo lively when the area is large.
        if case let .wander(area) = plan { speed = max(speed, area.radiusMeters / 120) }
        let remaining = AmbientGeometry.meters(from: position, to: target)
        let travel = speed * seconds
        if remaining <= max(travel, 1) {
            position = target
            lingerLeft = Double.random(in: 20...60, using: &rng)
            lingerName = targetName
            pickTarget()
            return (position, 0, heading, AmbientActivity(
                kind: .lingering, description: lingerName.map { "Hanging out at \($0)" } ?? "Taking a break",
                until: Date().addingTimeInterval(lingerLeft)))
        }
        let fraction = travel / remaining
        heading = position.heading(to: target)
        position = Coordinate(latitude: position.latitude + (target.latitude - position.latitude) * fraction,
                              longitude: position.longitude + (target.longitude - position.longitude) * fraction)
        let text = targetName.map { "Walking to \($0)" } ?? "Wandering around"
        return (position, speed, heading, AmbientActivity(kind: .moving, description: text))
    }
}

private extension HouseArea {
    var boundingBox: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)? {
        guard let first = outline.first else { return nil }
        var box = (minLat: first.latitude, maxLat: first.latitude, minLon: first.longitude, maxLon: first.longitude)
        for point in outline {
            box.minLat = min(box.minLat, point.latitude); box.maxLat = max(box.maxLat, point.latitude)
            box.minLon = min(box.minLon, point.longitude); box.maxLon = max(box.maxLon, point.longitude)
        }
        return box
    }
}

private extension Coordinate {
    func offset(meters: Double, angle: Double) -> Coordinate {
        let dLat = meters * cos(angle) / 111_320
        let dLon = meters * sin(angle) / (111_320 * max(0.01, cos(latitude * .pi / 180)))
        return Coordinate(latitude: min(90, max(-90, latitude + dLat)), longitude: wrappedLongitude(longitude + dLon))
    }
}
