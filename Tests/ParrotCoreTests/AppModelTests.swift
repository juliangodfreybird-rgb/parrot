import Foundation
import Observation
@testable import ParrotCore
import Testing
@testable import ParrotAppModel

@MainActor
@Suite final class AppModelTests {
    private let first = PhoneSummary(udid: "first", name: "First iPhone", iosVersion: "18.6")
    private let second = PhoneSummary(udid: "second", name: "Second iPhone", iosVersion: "18.6")
    private let pin = MapPin(coordinate: Coordinate(latitude: 1, longitude: 2), name: "Test pin")
    private let placesFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".build")
        .appendingPathComponent(UUID().uuidString)

    private let libraryFile = FileManager.default.temporaryDirectory
        .appending(path: "ParrotAppModelLibrary-\(UUID().uuidString)", directoryHint: .isDirectory)
        .appending(path: "library.json")

    deinit {
        try? FileManager.default.removeItem(at: placesFile)
        try? FileManager.default.removeItem(at: libraryFile.deletingLastPathComponent())
    }

    @MainActor private func tempLibrary() -> LibraryModel { LibraryModel(file: libraryFile, gpx: GPX()) }

    @MainActor private func loadedAmbient(_ allowed: Bool = true) -> (AmbientModel, () -> String?) {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.loadAllowed = { allowed }
        nonisolated(unsafe) var message: String?
        ambient.onLoadMessage = { message = $0 }
        return (ambient, { message })
    }

    private func square(_ side: Double, at lat: Double = 10) -> [Coordinate] {
        let d = side / 111_320
        return [Coordinate(latitude: lat, longitude: 20), Coordinate(latitude: lat + d, longitude: 20),
                Coordinate(latitude: lat + d, longitude: 20 + d), Coordinate(latitude: lat, longitude: 20 + d)]
    }

    @MainActor @Test func savedLoadsAreBlockedWhenUnsafe() {
        let (ambient, message) = loadedAmbient(false)
        ambient.load(HouseArea(outline: square(20), bedroom: nil, activityLevel: 3))
        #expect(ambient.houseOutline.isEmpty && message() != nil)
        ambient.load(WanderArea(center: Coordinate(latitude: 1, longitude: 2), radiusMeters: 500,
                                favorites: [], mode: .walk, style: .town))
        #expect(ambient.wanderCenter == nil)
        let model = AppModel(locationService: TestLocationService(phones: []), tunnel: TestTunnelProvider(),
                             places: PlacesStore(file: placesFile), routeDefaults: MemoryDefaults(),
                             library: tempLibrary())
        #expect(model.canLoadSaved == model.route.canEdit)
        model.route.load(mode: .walk, points: [Coordinate(latitude: 1, longitude: 2)])
        #expect(model.route.waypoints.count == 1)
        model.route.loadAllowed = { false }
        model.route.load(mode: .walk, points: [])
        #expect(model.route.waypoints.count == 1)
    }

    @MainActor @Test func savedHouseIsValidatedOnLoad() {
        let (ambient, message) = loadedAmbient()
        var outline = square(20)
        outline.append(Coordinate(latitude: 999, longitude: 0))
        let inside = Coordinate(latitude: 10 + 0.00005, longitude: 20 + 0.00005)
        ambient.load(HouseArea(outline: outline, bedroom: inside, activityLevel: 3))
        #expect(ambient.houseOutline.count == 4 && ambient.bedroom == inside)
        ambient.load(HouseArea(outline: outline, bedroom: Coordinate(latitude: 50, longitude: 50), activityLevel: 3))
        #expect(ambient.bedroom == nil)
        ambient.load(HouseArea(outline: square(300), bedroom: nil, activityLevel: 3))
        #expect(message() == "This saved house is too big to load (max 200 m).")
        #expect(ambient.houseOutline.count == 4)
        ambient.load(HouseArea(outline: Array(square(20).prefix(2)), bedroom: nil, activityLevel: 3))
        #expect(ambient.houseOutline.count == 4)
    }

    @MainActor @Test func savedWanderIsValidatedOnLoad() {
        let (ambient, _) = loadedAmbient()
        let center = Coordinate(latitude: 10, longitude: 20)
        let near = FavoriteSpot(coordinate: Coordinate(latitude: 10.001, longitude: 20), name: "near")
        let far = FavoriteSpot(coordinate: Coordinate(latitude: 11, longitude: 20), name: "far")
        ambient.load(WanderArea(center: center, radiusMeters: 1_000_000, favorites: [near, far],
                                mode: .walk, style: .town))
        #expect(ambient.wanderRadius == WanderArea.radiusRange.upperBound)
        ambient.load(WanderArea(center: center, radiusMeters: 1, favorites: [near, far], mode: .walk, style: .town))
        #expect(ambient.wanderRadius == WanderArea.radiusRange.lowerBound)
        #expect(ambient.favorites.isEmpty)
        ambient.load(WanderArea(center: center, radiusMeters: 500, favorites: [near, far], mode: .walk, style: .town))
        #expect(ambient.favorites.map(\.name) == ["near"])
        let tooClose = [[Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: 10.001, longitude: 20)],
                        [Coordinate(latitude: 10, longitude: 20.00005), Coordinate(latitude: 10.001, longitude: 20.00005)]]
        ambient.load(WanderArea(center: center, radiusMeters: 500, favorites: [], mode: .walk,
                                style: .park(paths: tooClose)))
        #expect(ambient.parkPathWarning != nil)
        #expect(ambient.wanderStartHint == ambient.parkPathWarning)
    }

    @Test func routePreferencesPersistAndAdvancedOffForcesAutomaticSettings() {
        let suite = "ParrotRoutePreferences-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let route = RouteModel(planner: nil, player: nil, defaults: defaults)
        #expect(route.units == .forLocale(.current))
        #expect(!route.advancedControls)
        route.units = .miles
        route.advancedControls = true
        route.setSpeedPercent(Int.max)
        route.setSignal(.manual(.one))

        let reloaded = RouteModel(planner: nil, player: nil, defaults: defaults)
        #expect(reloaded.units == .miles)
        #expect(reloaded.advancedControls)
        #expect(reloaded.effectiveSettings.speedPercent == MovementSettings.speedPercentRange.upperBound)
        #expect(reloaded.effectiveSettings.signal == .manual(.one))

        reloaded.advancedControls = false
        reloaded.setSpeedPercent(Int.min)
        #expect(reloaded.effectiveSettings.speedPercent == 100)
        #expect(reloaded.effectiveSettings.signal == .auto)
        reloaded.advancedControls = true
        #expect(reloaded.effectiveSettings.speedPercent == MovementSettings.speedPercentRange.lowerBound)
        #expect(reloaded.effectiveSettings.signal == .manual(.one))
    }

    @Test func routeEditsUpdateVisibleWaypointsBeforePlanning() async throws {
        let planner = CountingRoadPlanner()
        let route = RouteModel(planner: planner, player: nil, defaults: MemoryDefaults())
        route.chooseRealRoads(true)
        let searchResult = MapPin(coordinate: Coordinate(latitude: 1.02, longitude: 2), name: "Search result")
        let dragged = Coordinate(latitude: 1.03, longitude: 2)
        route.add(pin)
        #expect(route.waypoints.map(\.pin) == [pin])
        #expect(!route.isPlanning)

        route.add(searchResult)
        #expect(route.waypoints.map(\.pin) == [pin, searchResult])
        #expect(route.isPlanning)
        #expect(route.displayedRoute == nil)
        await route.waitForPlanning()
        let original = try #require(route.plannedRoute)
        let id = try #require(route.waypoints.last?.id)

        route.relocate(id, to: dragged)
        #expect(route.waypoints.last?.id == id)
        #expect(route.waypoints.last?.pin.coordinate == dragged)
        #expect(route.plannedRoute == nil)
        #expect(route.displayedRoute == original)

        route.move(id, by: -1)
        #expect(route.waypoints.map(\.pin.coordinate) == [dragged, pin.coordinate])
        #expect(route.isPlanning)
        #expect(route.displayedRoute == original)
        await route.waitForPlanning()
        #expect(route.displayedRoute?.waypoints == [dragged, pin.coordinate])
        #expect(await planner.requests == 2)
    }

    @Test(.timeLimit(.minutes(1))) func routeUsesAnnotationsAndAppliesAdvancedChangesDuringPreview() async throws {
        let service = TestLocationService(phones: [])
        let (ticks, clock) = AsyncStream<@Sendable () async -> Bool>.makeStream()
        let player = RoutePlayer(locationService: service, seed: 1, previewClock: { tick in
            clock.yield(tick)
        })
        defer { clock.finish() }
        let route = RouteModel(planner: nil, player: player,
                               signalEstimator: TestSignalEstimator(), defaults: MemoryDefaults())
        route.startListening { _ in }
        route.chooseRealRoads(false)
        route.add(pin)
        route.add(MapPin(coordinate: Coordinate(latitude: 1.02, longitude: 2), name: "Destination"))
        await route.waitForPlanning()
        try #require(route.canStart)
        let planned = try #require(route.plannedRoute)
        #expect(planned.segments.allSatisfy { $0.signalEstimate == .two })

        func sampleChanges() -> AsyncStream<Void> {
            let (updates, observation) = AsyncStream<Void>.makeStream()
            withObservationTracking { _ = route.sample } onChange: {
                observation.yield(())
                observation.finish()
            }
            return updates
        }

        await route.start(target: .preview(timeScale: 20))
        if route.sample == nil {
            var updates = sampleChanges().makeAsyncIterator()
            _ = await updates.next()
        }
        #expect(route.sample?.signalLevel == .two)
        var clockTicks = ticks.makeAsyncIterator()
        let tick = try #require(await clockTicks.next())

        func advancePreview() async throws -> SignalLevel {
            var updates = sampleChanges().makeAsyncIterator()
            try #require(await tick())
            _ = await updates.next()
            return try #require(route.sample).signalLevel
        }

        route.advancedControls = true
        route.setSignal(.manual(.four))
        await route.waitForPlaybackSettings()
        #expect(try await advancePreview() == .four)
        route.advancedControls = false
        await route.waitForPlaybackSettings()
        // Auto moves one bar at a time after a stable estimate and a reporting opportunity.
        var automaticLevels: [SignalLevel] = []
        for _ in 0..<4 { automaticLevels.append(try await advancePreview()) }
        #expect(automaticLevels.contains(.three))
        #expect(automaticLevels.last == .two)
        await route.shutdown()
    }

    @Test func timedOutFirstSetRetainsTheCleanupPhoneAfterDisconnectAndSelectionChange() async throws {
        let (model, service, _) = try await makeModel()
        await service.queueSet(.failure(ParrotError(code: "timed_out", message: "Timed out.")))
        await model.teleport(to: pin.coordinate)
        #expect(model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)))
        #expect(model.phoneLocationMarker == nil)
        #expect(model.restoreUnavailable == nil)

        await service.setPhones([second])
        await model.checkAgain()
        #expect(model.selectedPhone == second)
        #expect(model.teleportUnavailable == "Restore the real location on First iPhone before using another iPhone.")

        await service.failNextClear()
        await model.restoreRealLocation()
        #expect(model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)))
        #expect(model.restoreUnavailable == nil)

        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid, first.udid])
        #expect(model.spoofState == .idle)
    }

    @Test func previousGenerationAndSetLossDoNotInvalidateTheReplacement() async throws {
        let (model, service, _) = try await makeModel()
        let old = LocationSessionID(generation: UUID(), requestID: 1)
        let current = LocationSessionID(generation: UUID(), requestID: 2)
        await service.queueSet(.success(current), emitting: [
            .engineStopped(generation: old.generation),
            .sessionLost(udid: first.udid, session: old, reason: "Previous channel closed."),
            .sessionLost(udid: first.udid, session: LocationSessionID(generation: current.generation, requestID: 1),
                         reason: "Previous set lost its channel."),
        ])
        await model.teleport(to: pin.coordinate)
        #expect(model.spoofState == .holding(HeldLocation(pin: pin, phone: first), current))
        #expect(model.restoreUnavailable == nil)

        await service.emit(.engineStopped(generation: current.generation))
        try await waitUntil { model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)) }
        #expect(model.phoneLocationMarker == PhoneLocationMarker(pin: pin, isConfirmed: false))
        #expect(model.restoreUnavailable == nil)
    }

    @Test func sessionLossForTheCompletedSetKeepsRestoreAvailable() async throws {
        let (model, service, _) = try await makeModel()
        let session = LocationSessionID(generation: UUID(), requestID: 1)
        await service.queueSet(.success(session), emitting: [
            .sessionLost(udid: first.udid, session: session, reason: "USB disconnected."),
        ])
        await model.teleport(to: pin.coordinate)
        try await waitUntil { model.spoofState == .possiblySimulating(HeldLocation(pin: pin, phone: first)) }
        #expect(model.phoneLocationMarker == PhoneLocationMarker(pin: pin, isConfirmed: false))
        #expect(model.restoreUnavailable == nil)
    }

    @Test func quittingPassesTheUnconfirmedTargetAndReportsFailedCleanup() async throws {
        let (model, service, _) = try await makeModel()
        await service.queueSet(.failure(ParrotError(code: "engine_crashed", message: "Helper stopped.")))
        await model.teleport(to: pin.coordinate)
        await service.failShutdown()
        let deadline = ContinuousClock.now + .seconds(8)
        #expect(await !model.shutdown(deadline: deadline))
        #expect(await service.shutdownTarget == first.udid)
        #expect(await service.shutdownDeadline == deadline)
        #expect(model.spoofState == .restoring(HeldLocation(pin: pin, phone: first)))
    }

    @Test func missingDeviceTunnelReconnectChecksAgainWithoutInstalling() async throws {
        let (model, service, tunnel) = try await makeModel()
        await service.setTunnelAvailable(false)
        await model.checkAgain()
        #expect(model.connectionNeedsReconnect)
        #expect(await tunnel.healthChecks == 1)
        await service.setTunnelAvailable(true)
        await model.reconnectPhone()
        #expect(await tunnel.starts == 0)
        #expect(!model.connectionNeedsReconnect)
        #expect(model.readiness?.isReady == true)
    }

    @Test func routeMarkerTracksAcknowledgementsEvenWhenTheLastOneArrivesDuringStop() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        #expect(model.confirmedLocation == nil)
        #expect(model.phoneLocationMarker == nil)
        #expect(model.restoreUnavailable == nil)
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)

        let initial = try #require(await service.routeWrites.first)
        await service.acknowledgeRouteWrite()
        try await waitUntil { model.confirmedLocation?.pin.coordinate == initial.coordinate }
        try await waitForRouteWrites(2, service: service)
        let second = try #require(await service.routeWrites.last)
        #expect(model.confirmedLocation?.pin.coordinate == initial.coordinate)
        #expect(second.coordinate != initial.coordinate)

        let stopping = Task { await model.stopRoute() }
        try await waitForFence(service)
        #expect(model.route.commandInProgress)
        await service.acknowledgeRouteWrite()
        await stopping.value
        #expect(model.route.playbackState == .idle)
        #expect(model.confirmedLocation?.pin.coordinate == second.coordinate)
        #expect(model.phoneLocationMarker?.pin.coordinate == second.coordinate)
        #expect(model.phoneLocationMarker?.isConfirmed == true)

        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid])
        #expect(model.confirmedLocation == nil)
        #expect(model.phoneLocationMarker == nil)
    }

    @Test func engineLossReachesTheRouteAndKeepsRestoreAvailable() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        let session = try #require(await service.routeWrites.first?.session)
        await model.toggleRoutePause()
        #expect(model.route.playbackState == .paused(.phone(udid: first.udid)))
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        await service.emit(.engineStopped(generation: session.generation))
        try await waitUntil {
            if case .failed = model.route.playbackState { return true }
            return false
        }
        #expect(!model.route.canPauseOrResume)
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        #expect(model.confirmedLocation == nil)
        #expect(model.restoreUnavailable == nil)
        await service.acknowledgeRouteWrite(success: false)
        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid])
    }

    @Test func autoFencedWriteFailureKeepsBothRouteActionsAvailable() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        await service.failNextFence()
        await service.acknowledgeRouteWrite(success: false)
        try await waitUntil { model.locationUncertainty?.code == "location_uncertain" }
        #expect(model.route.playingRoute == nil)
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        #expect(model.restoreUnavailable == nil)

        await model.stopRoute()
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        #expect(model.restoreUnavailable == nil)
        #expect(await service.clearTargets.isEmpty)

        await model.restoreRealLocation()
        #expect(model.locationUncertainty == AppModel.restoreUnconfirmed)
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid, first.udid])
        #expect(!model.showsPhoneRouteRecovery && !model.showsRouteStop)
    }

    @Test func finishedPhoneRouteKeepsBothRouteActionsAvailable() async throws {
        let (model, service, _) = try await makeModel()
        let end = MapPin(coordinate: Coordinate(latitude: 1.000_000_01, longitude: 2), name: "Nearby")
        try await startRoute(model, end: end)
        try await waitForRouteWrites(1, service: service)
        await service.acknowledgeRouteWrite()
        try await waitUntil { model.route.playbackState == .finished(.phone(udid: first.udid)) }
        #expect(model.showsPhoneRouteRecovery && model.canStopRoute)
        #expect(model.restoreUnavailable == nil)
        // Release any queued final fix before restoring.
        await service.failNextFence()
        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid])
    }

    @Test(arguments: [
        PlaybackState.playing(.phone(udid: "first")),
        .paused(.phone(udid: "first")),
        .finished(.phone(udid: "first"))
    ])
    func previewLeavesAnActivePhoneSessionAlone(_ state: PlaybackState) async throws {
        let (model, service, _) = try await makeModel()
        model.ambient.wanderStyle = .park
        model.ambient.wanderClick(pin)
        model.ambient.wanderClick(MapPin(coordinate: MovementGeodesy.offset(from: pin.coordinate, east: 100, north: 0), name: "p"))
        if case .finished = state {
            let end = MapPin(coordinate: Coordinate(latitude: 1.000_000_01, longitude: 2), name: "Nearby")
            try await startRoute(model, end: end)
        } else {
            try await startRoute(model)
            if case .paused = state { await model.toggleRoutePause() }
        }
        try await waitUntil { model.route.playbackState == state }
        let fences = await service.routeFences

        await model.previewAmbient(.wander)
        #expect(model.lastError == AppModel.stopBeforePreview)
        #expect(model.route.playbackState == state)
        #expect(model.route.playingAmbient == nil)

        await model.previewRoute()
        #expect(model.lastError == AppModel.stopBeforePreview)
        #expect(model.route.playbackState == state)
        #expect(await service.routeFences == fences)
        #expect(await service.clearTargets.isEmpty)
        await service.failNextFence()
        await model.stopRoute()
    }

    @Test func routeAndWanderPreviewsCanReplaceEachOther() async throws {
        let (model, service, _) = try await makeModel()
        model.route.chooseRealRoads(false)
        model.route.add(pin)
        model.route.add(MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "End"))
        model.ambient.wanderStyle = .park
        model.ambient.wanderClick(pin)
        model.ambient.wanderClick(MapPin(coordinate: MovementGeodesy.offset(from: pin.coordinate, east: 100, north: 0), name: "p"))
        try await waitUntil { model.route.canStart }
        await model.previewAmbient(.wander)
        #expect(model.route.playingAmbient != nil)

        await model.previewRoute()
        #expect(model.route.playingAmbient == nil)
        #expect(model.route.playingRoute != nil)

        await model.previewAmbient(.wander)
        #expect(model.route.playingAmbient != nil)
        #expect(model.route.playingRoute == nil)
        #expect(await service.routeBindings == 0)
        await model.stopRoute()
    }

    @Test func previewCannotCallTheRoadPlannerBeforeThePrivacyChoice() async throws {
        let planner = CountingRoadPlanner()
        let (model, service, _) = try await makeModel(planner: planner)
        model.route.add(pin)
        model.route.add(MapPin(coordinate: Coordinate(latitude: 1.01, longitude: 2), name: "End"))
        await model.previewRoute()
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.route.followRealRoads == nil)
        #expect(model.route.playbackState == .idle)
        #expect(await planner.requests == 0)
        model.route.chooseRealRoads(false)
        try await waitUntil { model.route.canStart }
        await model.previewRoute()
        #expect(model.route.playbackState == .playing(.preview(timeScale: 1)))
        #expect(await planner.requests == 0)
        #expect(await service.routeWrites.isEmpty)
        await model.stopRoute()
    }

    @Test func stopSignLookupRequiresTheRealRoadsChoice() async throws {
        let end = Coordinate(latitude: 1, longitude: 2.001)
        let shape = Polyline6.encode([pin.coordinate, end])
        let stub = PlannerStub(.http(200, """
            {"trip":{"legs":[{"shape":"\(shape)"}]}}
            """))
        let (model, _, _) = try await makeModel(planner: stub.planner)
        model.route.mode = .drive
        model.route.add(pin)
        model.route.add(MapPin(coordinate: end, name: "End"))
        #expect(model.route.followRealRoads == nil)
        #expect(stub.allRequests.isEmpty)

        model.route.chooseRealRoads(false)
        try await waitUntil { model.route.canStart }
        #expect(model.route.plannedRoute?.source == .straightLine)
        #expect(stub.allRequests.isEmpty)

        model.route.chooseRealRoads(true)
        try await waitUntil { model.route.plannedRoute?.source == .roads }
        #expect(stub.overpassRequests.count == 1)

        model.route.chooseRealRoads(false)
        try await waitUntil { model.route.plannedRoute?.source == .straightLine }
        #expect(stub.overpassRequests.count == 1)
    }

    @Test func uncertainFenceKeepsRestoreAvailableAfterTheRestoreWasSent() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        await service.acknowledgeRouteWrite()
        try await waitUntil { model.confirmedLocation != nil }
        await service.failNextFence()
        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid])
        #expect(model.locationUncertainty == AppModel.restoreUnconfirmed)
        #expect(model.confirmedLocation == nil)
        #expect(model.phoneLocationMarker?.isConfirmed == false)
        #expect(model.restoreUnavailable == nil)

        await model.restoreRealLocation()
        #expect(await service.clearTargets == [first.udid, first.udid])
        #expect(model.spoofState == .idle)
        #expect(model.locationUncertainty == nil)
        #expect(model.lastError == nil)
    }

    @Test func uncertainStopBlocksPreviewAndClearsBeforeAReplacementRoute() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        await service.failNextFence()
        await model.stopRoute()
        #expect(model.locationUncertainty?.code == "location_uncertain")
        #expect(await service.clearTargets.isEmpty)

        await model.previewRoute()
        #expect(model.route.playingRoute == nil)
        #expect(model.lastError == AppModel.restoreBeforePreview)
        #expect(model.locationUncertainty?.code == "location_uncertain")
        #expect(model.showsPhoneRouteRecovery)
        #expect(await service.clearTargets.isEmpty)

        await service.failNextClear()
        await model.startPhoneRoute()
        #expect(await service.clearTargets == [first.udid])
        #expect(model.route.playbackState == .idle)
        #expect(model.locationUncertainty?.code == "location_uncertain")

        await model.startPhoneRoute()
        #expect(await service.clearTargets == [first.udid, first.udid])
        #expect(model.route.playbackState == .playing(.phone(udid: first.udid)))
        #expect(model.locationUncertainty == AppModel.restoreUnconfirmed)
        try await waitForRouteWrites(2, service: service)
        let newFix = try #require(await service.routeWrites.last)
        await service.acknowledgeRouteWrite()
        try await waitUntil { model.confirmedLocation?.pin.coordinate == newFix.coordinate }
        #expect(model.locationUncertainty == nil)
        await model.stopRoute()
    }

    @Test func previewWaitsForRestoreWhileAConfirmedTeleportIsHeld() async throws {
        let (model, service, _) = try await makeModel()
        model.route.chooseRealRoads(false)
        model.route.add(pin)
        model.route.add(MapPin(coordinate: Coordinate(latitude: 1.01, longitude: 2), name: "End"))
        model.ambient.wanderStyle = .park
        model.ambient.wanderClick(pin)
        model.ambient.wanderClick(MapPin(coordinate: MovementGeodesy.offset(from: pin.coordinate, east: 100, north: 0), name: "p"))
        try await waitUntil { model.route.canBeginRoutePreview }
        try #require(model.ambient.plan(for: .wander) != nil)

        await service.queueSet(.success(LocationSessionID(generation: UUID(), requestID: 1)))
        await model.teleport(to: pin.coordinate)
        try #require(model.confirmedLocation?.pin == pin)
        let held = model.spoofState
        let message = "Restore your iPhone's real location first, then try Preview."

        await model.previewRoute()
        #expect(model.route.playingRoute == nil)
        #expect(model.lastError?.message == message)

        model.lastError = nil
        await model.previewAmbient(.wander)
        #expect(model.route.playingAmbient == nil)
        #expect(model.lastError?.message == message)
        #expect(model.spoofState == held)
        #expect(await service.clearTargets.isEmpty)

        await model.restoreRealLocation()
        await model.previewAmbient(.wander)
        #expect(model.route.playbackState == .playing(.preview(timeScale: 1)))
        await model.stopRoute()
    }

    @Test func previewWaitsForRestoreForBothRouteAndHouseWhileThePhoneMayBeFake() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        await service.failNextFence()
        await model.stopRoute()
        #expect(model.locationUncertainty?.code == "location_uncertain")
        let failedState = model.route.playbackState
        let fences = await service.routeFences

        for (lat, lon) in [(1.0, 2.0), (1.0, 2.001), (1.001, 2.001), (1.001, 2.0)] {
            model.ambient.houseClick(MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "Dropped pin"))
        }
        await model.previewAmbient(.house)
        #expect(model.route.playingAmbient == nil)
        #expect(model.lastError?.message == "Restore your iPhone's real location first, then try Preview.")
        #expect(model.locationUncertainty?.code == "location_uncertain")
        #expect(model.showsPhoneRouteRecovery)

        await model.previewRoute()
        #expect(model.route.playingRoute == nil)
        #expect(model.lastError == AppModel.restoreBeforePreview)
        #expect(model.route.playbackState == failedState)
        #expect(await service.routeFences == fences)
        #expect(await service.routeWrites.count == 1)
        #expect(await service.clearTargets.isEmpty)
    }

    @Test func quitInvalidatesAmbientStartWhileSignalEstimationIsSuspended() async throws {
        let estimator = SlowStartupEstimator()
        let (model, service, _) = try await makeModel(startupEstimator: estimator)
        model.ambient.wanderStyle = .park
        model.ambient.wanderClick(pin)
        model.ambient.wanderClick(MapPin(coordinate: MovementGeodesy.offset(from: pin.coordinate, east: 100, north: 0), name: "p"))
        let starting = Task { await model.startPhoneAmbient(.wander) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await !estimator.isEstimating && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await estimator.isEstimating)
        #expect(model.route.commandInProgress)

        #expect(await model.shutdown(deadline: .now + .seconds(8)))
        await starting.value

        #expect(model.route.playbackState == .idle)
        #expect(await service.routeBindings == 0)
        #expect(await service.routeWrites.isEmpty)
        #expect(await service.routeFences == 0)
        #expect(await service.shutdownTarget == first.udid)
    }

    @Test func quittingReportsUncertainFenceEvenAfterSendingTheRestore() async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        await service.failNextFence()
        #expect(await !model.shutdown(deadline: .now + .seconds(8)))
        #expect(await service.shutdownTarget == first.udid)
        #expect(model.lastError == AppModel.restoreUnconfirmed)
    }

    @Test(arguments: [false, true])
    func lossAfterStoppingMarksTheHeldRouteFixAsLastConfirmed(_ helperStopped: Bool) async throws {
        let (model, service, _) = try await makeModel()
        try await startRoute(model)
        try await waitForRouteWrites(1, service: service)
        let write = try #require(await service.routeWrites.first)
        await service.acknowledgeRouteWrite()
        try await waitUntil { model.confirmedLocation != nil }
        await model.stopRoute()
        #expect(model.confirmedLocation != nil)
        if helperStopped {
            await service.emit(.engineStopped(generation: write.session.generation))
        } else {
            await service.emit(.sessionLost(udid: first.udid, session: write.session, reason: "USB detached."))
        }
        try await waitUntil { model.confirmedLocation == nil }
        #expect(model.heldLocation?.pin.coordinate == write.coordinate)
        #expect(model.phoneLocationMarker?.pin.coordinate == write.coordinate)
        #expect(model.phoneLocationMarker?.isConfirmed == false)
        #expect(model.restoreUnavailable == nil)
    }

    private func startRoute(_ model: AppModel, end: MapPin? = nil) async throws {
        model.route.chooseRealRoads(false)
        model.route.add(pin)
        model.route.add(end ?? MapPin(coordinate: Coordinate(latitude: 1.01, longitude: 2), name: "End"))
        try await waitUntil { model.route.canStart }
        await model.startPhoneRoute()
    }

    private func waitForRouteWrites(_ count: Int, service: TestLocationService) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await service.routeWrites.count < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await service.routeWrites.count == count)
    }

    @Test(arguments: [TravelMode.walk, .bike])
    func wanderCenterTapsMoveTheCenterWithoutDroppingAPin(mode: TravelMode) {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderMode = mode

        for latitude in [1.0, 1.001, 1.002] {
            let coordinate = Coordinate(latitude: latitude, longitude: 2)
            #expect(ambient.wanderMapTap(at: coordinate) == nil)
            #expect(ambient.wanderCenter == coordinate)
            #expect(ambient.isPlacingWanderCenter)
            #expect(ambient.favorites.isEmpty)
            #expect(ambient.selectedFavoriteID == nil)
        }
    }

    @Test func parkMapTapsStillDropPinsAndAddPathPoints() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park

        #expect(ambient.wanderMapTap(at: pin.coordinate)?.coordinate == pin.coordinate)
        #expect(ambient.parkPaths == [[pin.coordinate]])
        #expect(ambient.wanderCenter == nil)
    }

    @Test func ambientSetupsPersistAndValidate() throws {
        let defaults = MemoryDefaults()
        let ambient = AmbientModel(defaults: defaults)
        #expect(ambient.wanderArea == nil)
        ambient.wanderClick(pin)
        ambient.setRadius(1)
        #expect(ambient.wanderRadius == WanderArea.radiusRange.lowerBound)
        ambient.setRadius(1_000_000)
        #expect(ambient.wanderRadius == WanderArea.radiusRange.upperBound)
        ambient.wanderMode = .drive
        #expect(ambient.wanderMode == .walk)
        ambient.wanderMode = .bike
        ambient.wanderTool = .addFavorite
        ambient.wanderClick(MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "Dropped pin"))
        #expect(ambient.wanderTool == .setCenter)
        let spot = try #require(ambient.favorites.first)
        ambient.renameFavorite(spot.id, to: "Café")
        ambient.setWeight(spot.id, to: 99)

        let square = [(0.0, 0.0), (0.0, 0.001), (0.001, 0.001), (0.001, 0.0)]
        for (lat, lon) in square {
            ambient.houseClick(MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "Dropped pin"))
        }
        ambient.houseTool = .bedroom
        ambient.houseClick(MapPin(coordinate: Coordinate(latitude: 0.0005, longitude: 0.0005), name: "Dropped pin"))
        #expect(!ambient.bedroomIsOutside)
        #expect(ambient.houseTool == .outline)

        let reloaded = AmbientModel(defaults: defaults)
        #expect(reloaded.wanderArea == ambient.wanderArea)
        #expect(reloaded.wanderMode == .bike)
        #expect(reloaded.favorites.first?.name == "Café")
        #expect(reloaded.favorites.first?.weight == 5)
        #expect(reloaded.houseArea == ambient.houseArea)
        #expect(reloaded.houseOutlineIsValid)

        reloaded.bedroom = Coordinate(latitude: 0.01, longitude: 0.01)
        #expect(reloaded.bedroomIsOutside)
        reloaded.undoCorner()
        reloaded.undoCorner()
        #expect(!reloaded.houseOutlineIsValid)
        #expect(reloaded.plan(for: .house) == nil)
    }

    @Test func parkPathsRejectHairpinsButAcceptOrdinaryCorners() {
        func clicks(_ points: [(Double, Double)]) -> [Bool] {
            let ambient = AmbientModel(defaults: MemoryDefaults())
            ambient.wanderStyle = .park
            return points.map {
                let c = MovementGeodesy.offset(from: pin.coordinate, east: $0.0, north: $0.1)
                return ambient.wanderClick(MapPin(coordinate: c, name: "p"))
            }
        }
        // Out 100 m north, then back at about 3 degrees.
        #expect(clicks([(0, 0), (0, 100), (5, 0)]) == [true, true, false])
        // 90 and 45 degree corners.
        #expect(clicks([(0, 0), (0, 100), (100, 100)]) == [true, true, true])
        #expect(clicks([(0, 0), (0, 100), (70.7, 170.7)]) == [true, true, true])
    }

    @Test func parkLoopClosesOnItsStartAndRejectsTooSmallLoops() {
        func point(_ e: Double, _ n: Double) -> MapPin {
            MapPin(coordinate: MovementGeodesy.offset(from: pin.coordinate, east: e, north: n), name: "p")
        }
        let defaults = MemoryDefaults()
        let ambient = AmbientModel(defaults: defaults)
        ambient.wanderStyle = .park
        for p in [point(0, 0), point(100, 0), point(100, 100), point(0, 100)] { #expect(ambient.wanderClick(p)) }
        #expect(ambient.canCloseParkLoop)
        #expect(ambient.wanderClick(point(6, 8)))
        let path = ambient.parkPaths[0]
        #expect(path.count > 5)
        #expect(path.last == path.first)
        #expect(!ambient.canFinishParkPath)
        #expect(AmbientModel(defaults: defaults).parkPaths == [path])

        let small = AmbientModel(defaults: MemoryDefaults())
        small.wanderStyle = .park
        for p in [point(0, 0), point(10, 0), point(10, 10)] { #expect(small.wanderClick(p)) }
        #expect(!small.canCloseParkLoop)
        #expect(!small.wanderClick(point(3, 3)))
        #expect(small.wanderEditMessage == "Make the loop a bit bigger before closing it.")
        #expect(small.canFinishParkPath)
    }

    @Test func wanderStyleAndParkPathsPersistWithTheExistingKey() {
        let defaults = MemoryDefaults()
        let legacy = Data(#"{"center":{"latitude":1,"longitude":2},"radiusMeters":500}"#.utf8)
        defaults.set(legacy, forKey: "ambient.wander.v1")

        let ambient = AmbientModel(defaults: defaults)
        #expect(ambient.wanderStyle == .town)
        #expect(ambient.wanderCenter == pin.coordinate)
        #expect(ambient.wanderArea?.style == .town)

        let second = MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "Dropped pin")
        let third = MapPin(coordinate: Coordinate(latitude: 1, longitude: 2.001), name: "Dropped pin")
        ambient.wanderStyle = .park
        #expect(ambient.wanderClick(pin))
        #expect(ambient.wanderClick(second))
        #expect(ambient.canFinishParkPath)
        ambient.finishParkPath()
        #expect(ambient.wanderClick(third))

        let reloaded = AmbientModel(defaults: defaults)
        let firstPath = [pin.coordinate, second.coordinate]
        #expect(reloaded.wanderStyle == .park)
        #expect(reloaded.parkPaths == [firstPath, [third.coordinate]])
        #expect(reloaded.wanderArea?.style == .park(paths: [firstPath]))
        #expect(reloaded.canFinishParkPath)

        reloaded.wanderStyle = .town
        let reopenedInTown = AmbientModel(defaults: defaults)
        #expect(reopenedInTown.wanderArea?.style == .town)
        reopenedInTown.wanderStyle = .park
        #expect(reopenedInTown.wanderClick(pin))
        #expect(reopenedInTown.parkPaths == [firstPath, [third.coordinate, pin.coordinate]])
        #expect(reopenedInTown.canFinishParkPath)
        reopenedInTown.undoParkPoint()
        #expect(reopenedInTown.parkPaths == [firstPath, [third.coordinate]])
        reopenedInTown.clearParkPaths()
        let cleared = AmbientModel(defaults: defaults)
        #expect(cleared.wanderStyle == .park)
        #expect(cleared.parkPaths.isEmpty)
    }

    @Test func parkPhonePlaybackRequiresAPathAndStartsWithoutACenter() async throws {
        let (model, service, _) = try await makeModel()
        let ambient = model.ambient
        try #require(model.route.canBeginAmbient && model.phoneRouteUnavailable == nil)

        ambient.wanderStyle = .park
        #expect(ambient.wanderStartHint == "Draw at least one path")
        #expect(ambient.wanderClick(pin))
        #expect(ambient.wanderCenter == nil)
        #expect(ambient.wanderStartHint == "Draw at least one path")
        #expect(ambient.plan(for: .wander) == nil)
        await model.previewAmbient(.wander)
        await model.startPhoneAmbient(.wander)
        #expect(model.route.playingAmbient == nil)
        #expect(model.heldLocation == nil)
        #expect(await service.routeWrites.isEmpty)

        let second = MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "Dropped pin")
        #expect(ambient.wanderClick(second))
        #expect(ambient.wanderStartHint == nil)
        let area = try #require(ambient.wanderArea)
        #expect(area.style == .park(paths: [[pin.coordinate, second.coordinate]]))
        #expect(ambient.plan(for: .wander) == .wander(area))
        #expect(ambient.wanderCenter == nil)
        #expect(ambient.anchor(for: .wander)?.coordinate == pin.coordinate)
        await model.startPhoneAmbient(.wander)
        try await waitForRouteWrites(1, service: service)
        let stopping = Task { await model.stopRoute() }
        try await waitForFence(service)
        await service.acknowledgeRouteWrite()
        await stopping.value

        ambient.undoParkPoint()
        #expect(ambient.wanderStartHint == "Draw at least one path")
        #expect(ambient.canFinishParkPath)
        ambient.finishParkPath()
        #expect(ambient.parkPaths.isEmpty)
        #expect(!ambient.canFinishParkPath)
    }

    @Test(arguments: [60.0, 41.0, 40.0, 30.0])
    func parkCrossingRequiresMoreThanFortyDegrees(angle: Double) {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        // Exercise an interior crossing both on a drawn vertex and between vertices.
        let base = angle == 41 ? [parkPin(-100, 0), parkPin(0, 0), parkPin(100, 0)] :
            [parkPin(-100, 0), parkPin(100, 0)]
        drawFinishedParkPath(base, in: ambient)

        let radians = angle * .pi / 180
        let east = 70 * cos(radians), north = 70 * sin(radians)
        #expect(ambient.wanderClick(parkPin(-east, -north)))
        #expect(ambient.wanderClick(parkPin(east, north)) == (angle > 40))
        #expect(ambient.wanderEditMessage == (angle > 40 ? nil :
            "Cross at a wider angle — paths must meet at more than 40 degrees."))
    }

    @Test(arguments: [90.0, 41.0, 35.0])
    func parkEndpointJoinRequiresMoreThanFortyDegrees(angle: Double) throws {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        drawFinishedParkPath([parkPin(-100, 0), parkPin(100, 0)], in: ambient)

        let radians = angle * .pi / 180
        #expect(ambient.wanderClick(parkPin(70 * cos(radians), 70 * sin(radians))))
        #expect(ambient.wanderClick(parkPin(0, 8)) == (angle > 40))
        #expect(ambient.wanderEditMessage == (angle > 40 ? nil :
            "Cross at a wider angle — paths must meet at more than 40 degrees."))
        if angle > 40 {
            let endpoint = try #require(ambient.parkPaths.last?.last)
            #expect(AmbientGeometry.meters(from: endpoint, to: parkPin(0, 0).coordinate) < 0.001)
        }
    }

    @Test func parkCrossingsMustBeFortyMetresApartAlongAPath() {
        let message = "Too many crossings here — keep crossings at least 40 m apart."
        for (gap, accepted) in [(25.0, false), (50.0, true)] {
            let ambient = AmbientModel(defaults: MemoryDefaults())
            ambient.wanderStyle = .park
            drawFinishedParkPath([parkPin(-100, 0), parkPin(100, 0)], in: ambient)
            drawFinishedParkPath([parkPin(-100, gap), parkPin(100, gap)], in: ambient)
            #expect(ambient.wanderClick(parkPin(0, -50)))
            #expect(ambient.wanderClick(parkPin(0, gap + 50)) == accepted)
            #expect(ambient.wanderEditMessage == (accepted ? nil : message))
        }
    }

    @Test func parkPathMayCrossItselfUnderTheSameSpacingRule() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        for point in [parkPin(-60, 0), parkPin(60, 0), parkPin(60, 80), parkPin(0, 80)] {
            #expect(ambient.wanderClick(point))
        }
        #expect(ambient.wanderClick(parkPin(0, -60)))
        #expect(ambient.parkPaths.last?.count == 5)
    }

    @Test func parkPathRejectsTenMetreParallelSegmentsAndAcceptsTwentyMetres() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        drawFinishedParkPath([parkPin(-40, 0), parkPin(40, 0)], in: ambient)

        // Place the clicks past the ends of the first path so neither click snaps.
        #expect(ambient.wanderClick(parkPin(-65, 10)))
        #expect(!ambient.wanderClick(parkPin(65, 10)))
        ambient.undoParkPoint()

        let start = parkPin(-65, 20)
        let end = parkPin(65, 20)
        #expect(ambient.wanderClick(start))
        #expect(ambient.wanderClick(end))
        #expect(ambient.parkPaths.last == [start.coordinate, end.coordinate])
    }

    @Test func parkPathSnapsBothKindsOfJunctionAndLimitsTheSpacingExemption() throws {
        let defaults = MemoryDefaults()
        let ambient = AmbientModel(defaults: defaults)
        ambient.wanderStyle = .park
        drawFinishedParkPath([parkPin(-80, 0), parkPin(80, 0)], in: ambient)

        #expect(ambient.wanderClick(parkPin(-20, 7)))
        let start = try #require(ambient.parkPaths.last?.first)
        #expect(AmbientGeometry.meters(from: start, to: parkPin(-20, 0).coordinate) < 0.001)
        #expect(!ambient.wanderClick(parkPin(40, 20)))
        #expect(!ambient.wanderClick(parkPin(-10, 1))) // Overlaps the existing path at the junction.
        #expect(ambient.wanderClick(parkPin(-20, 45)))
        ambient.finishParkPath()

        let otherStart = parkPin(25, -45)
        #expect(ambient.wanderClick(otherStart))
        #expect(ambient.wanderClick(parkPin(25, -8)))
        let end = try #require(ambient.parkPaths.last?.last)
        #expect(AmbientGeometry.meters(from: end, to: parkPin(25, 0).coordinate) < 0.001)

        let reloaded = AmbientModel(defaults: defaults)
        #expect(reloaded.parkPathWarning == nil)
        #expect(!reloaded.wanderClick(parkPin(25, 40)))
        #expect(reloaded.parkPaths.last == [otherStart.coordinate, end])
        reloaded.finishParkPath()
        #expect(!reloaded.canFinishParkPath)
        #expect(reloaded.parkPaths.last == [otherStart.coordinate, end])
        reloaded.undoParkPoint()
        #expect(reloaded.parkPaths.last == [otherStart.coordinate])
        let replacement = parkPin(25, -20)
        #expect(reloaded.wanderClick(replacement))
        reloaded.finishParkPath()
        #expect(reloaded.parkPaths.last == [otherStart.coordinate, replacement.coordinate])
    }

    @Test func finishingParkPathRoundsFreeCornersAndKeepsJunctionsFixed() throws {
        let defaults = MemoryDefaults()
        let ambient = AmbientModel(defaults: defaults)
        ambient.wanderStyle = .park
        drawFinishedParkPath([parkPin(-100, 0), parkPin(100, 0)], in: ambient)
        for point in [parkPin(-70, 30), parkPin(20, 30), parkPin(20, 7)] {
            #expect(ambient.wanderClick(point))
        }
        let original = try #require(ambient.parkPaths.last)
        ambient.finishParkPath()
        let rounded = try #require(ambient.parkPaths.last)
        #expect(rounded.count == 4)
        #expect(rounded.first == original.first)
        #expect(rounded.last == original.last)
        #expect(!rounded.contains(original[1]))

        let reloaded = AmbientModel(defaults: defaults)
        #expect(reloaded.parkPaths == ambient.parkPaths)
        #expect(reloaded.parkPathWarning == nil)
        let graph = try ParkStreetGraph.build(paths: reloaded.parkPaths, near: reloaded.parkPaths[0][0])
        let snappedEnd = try #require(rounded.last)
        let junction = try #require(graph.nearestNode(to: snappedEnd))
        #expect(graph.adjacent[junction].count == 3)
    }

    @Test func finishingParkPathSkipsACornerIfRoundingWouldMoveACrossing() throws {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        let protectedCorner = parkPin(0, 0)
        for point in [parkPin(-100, 0), protectedCorner, parkPin(0, 130), parkPin(120, 130),
                      parkPin(120, -110), parkPin(80, -83), parkPin(-83, 80)] {
            try #require(ambient.wanderClick(point))
        }
        ambient.finishParkPath()
        let path = try #require(ambient.parkPaths.last)
        #expect(path.contains(protectedCorner.coordinate))
        #expect(path.count > 7) // The other corners can still round.
        let graph = try ParkStreetGraph.build(paths: [path], near: path[0])
        let junction = try #require(graph.nearestNode(to: parkPin(-3, 0).coordinate))
        #expect(graph.adjacent[junction].count == 4)
        #expect(AmbientGeometry.meters(from: graph.nodes[junction], to: parkPin(-3, 0).coordinate) < 0.01)
    }

    @Test func parkPathCannotBacktrackOrApproachItsOwnNonAdjacentSegment() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park
        let start = parkPin(-40, 0)
        let corner = parkPin(40, 0)
        let next = parkPin(40, 50)
        #expect(ambient.wanderClick(start))
        #expect(ambient.wanderClick(corner))
        #expect(!ambient.wanderClick(parkPin(-20, 0))) // Backtracks over the adjacent segment.
        #expect(ambient.wanderClick(next))
        #expect(!ambient.wanderClick(parkPin(-40, 10))) // Runs 10 m from the first segment.
        #expect(ambient.parkPaths == [[start.coordinate, corner.coordinate, next.coordinate]])
        ambient.undoParkPoint()
        #expect(ambient.parkPaths == [[start.coordinate, corner.coordinate]])
        #expect(ambient.wanderEditMessage == nil)
        #expect(ambient.wanderClick(parkPin(40, 60)))
    }

    @Test func legacyParkPathsStayLoadedAndBlockPlaybackUntilRepaired() throws {
        let defaults = MemoryDefaults()
        let paths = [[parkPin(-50, 0).coordinate, parkPin(50, 0).coordinate],
                     [parkPin(-50, 10).coordinate, parkPin(50, 10).coordinate]]
        let legacy = WanderArea(center: paths[0][0], radiusMeters: 500, favorites: [],
                                mode: .walk, style: .park(paths: paths))
        defaults.set(try JSONEncoder().encode(legacy), forKey: "ambient.wander.v1")

        let ambient = AmbientModel(defaults: defaults)
        #expect(ambient.parkPaths == paths)
        #expect(ambient.parkPathWarning == "Some paths are too close or have crossings too near each other — redraw them")
        #expect(ambient.wanderStartHint == ambient.parkPathWarning)
        #expect(ambient.plan(for: .wander) == nil)

        ambient.undoParkPoint()
        #expect(ambient.parkPathWarning == nil)
        #expect(ambient.plan(for: .wander) != nil)
        ambient.clearParkPaths()
        #expect(ambient.parkPaths.isEmpty)
        #expect(ambient.wanderStartHint == "Draw at least one path")
    }

    private func drawFinishedParkPath(_ points: [MapPin], in ambient: AmbientModel) {
        for point in points { #expect(ambient.wanderClick(point)) }
        ambient.finishParkPath()
    }

    private func parkPin(_ east: Double, _ north: Double) -> MapPin {
        let degreesPerMeter = 180 / (Double.pi * 6_371_000)
        return MapPin(coordinate: Coordinate(latitude: north * degreesPerMeter, longitude: east * degreesPerMeter),
                      name: "Dropped pin")
    }

    @Test func parkPathEditingEnforcesPathAndPointLimits() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = .park

        for point in 0..<AmbientModel.maxParkPathPoints {
            #expect(ambient.wanderClick(parkPin(0, Double(point) * 20)))
        }
        let excess = parkPin(0, Double(AmbientModel.maxParkPathPoints) * 20)
        #expect(!ambient.wanderClick(excess))
        #expect(ambient.parkPaths.first?.count == AmbientModel.maxParkPathPoints)
        #expect(ambient.wanderEditMessage == "This path has 200 points. Finish it to start another.")
        ambient.finishParkPath()

        for path in 1..<AmbientModel.maxParkPaths {
            let east = Double(path) * 30
            drawFinishedParkPath([parkPin(east, 0), parkPin(east, 100)], in: ambient)
        }
        #expect(!ambient.wanderClick(pin))
        #expect(ambient.parkPaths.count == AmbientModel.maxParkPaths)
        #expect(ambient.wanderEditMessage == "You can draw up to 20 paths.")
    }

    @Test(arguments: [WanderStyleChoice.town, .park])
    func wanderFavouriteClickValidatesTheAreaAndSelectsTheSpot(style: WanderStyleChoice) throws {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        ambient.wanderStyle = style
        #expect(ambient.wanderClick(pin))
        ambient.setRadius(250)
        if style == .park {
            let endpoint = MapPin(coordinate: Coordinate(latitude: 1.002, longitude: 2), name: "Dropped pin")
            #expect(ambient.wanderClick(endpoint))
        }
        #expect(ambient.canAddWanderFavorite)
        ambient.wanderTool = .addFavorite

        let outside = MapPin(coordinate: Coordinate(latitude: 1.01, longitude: 2), name: "Dropped pin")
        #expect(!ambient.wanderClick(outside))
        #expect(ambient.favorites.isEmpty)
        let expectedMessage = style == .park ? "Place favourites near a drawn path."
            : "Favourites must be inside the circle."
        #expect(ambient.wanderEditMessage == expectedMessage)
        #expect(ambient.wanderTool == .addFavorite)
        #expect(ambient.wanderCenter == (style == .park ? nil : pin.coordinate))

        let inside = MapPin(coordinate: Coordinate(latitude: 1.001, longitude: 2), name: "Dropped pin")
        #expect(ambient.wanderClick(inside))
        let spot = try #require(ambient.favorites.first)
        #expect(spot.coordinate == inside.coordinate)
        #expect(ambient.wanderArea?.favorites == [spot])
        #expect(ambient.selectedFavoriteID == spot.id)
        #expect(ambient.wanderEditMessage == nil)
        #expect(ambient.wanderTool == (style == .park ? .drawPath : .setCenter))
        let request = ambient.favoriteSelectionRequest
        ambient.selectFavorite(spot.id)
        #expect(ambient.favoriteSelectionRequest == request + 1)
        ambient.removeFavorite(spot.id)
        #expect(ambient.selectedFavoriteID == nil)
        #expect(ambient.favorites.isEmpty)
    }

    @Test func houseStartsOnPhoneAndTeleportOrRestoreStopsIt() async throws {
        let (model, service, _) = try await makeModel()
        #expect(model.ambient.plan(for: .house) == nil)
        for (lat, lon) in [(1.0, 2.0), (1.0, 2.001), (1.001, 2.001), (1.001, 2.0)] {
            model.ambient.houseClick(MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "Dropped pin"))
        }
        await model.previewAmbient(.house)
        try await waitUntil { model.route.playingAmbient != nil }
        try await waitUntil { model.route.previewPosition != nil }
        #expect(await service.routeWrites.isEmpty)
        #expect(!model.route.canEdit)

        await model.startPhoneAmbient(.house)
        try await waitUntil { model.heldLocation != nil }
        try await waitUntil { model.route.sample != nil }
        #expect(model.route.playingAmbient != nil)
        #expect(model.showsRouteStop)

        await model.teleport(to: pin.coordinate)
        #expect(model.route.playingAmbient == nil)

        await model.startPhoneAmbient(.house)
        try await waitUntil { model.route.playingAmbient != nil }
        await model.restoreRealLocation()
        #expect(model.route.playingAmbient == nil)
        #expect(model.heldLocation == nil)
    }

    @Test func houseOutlineRejectsOutlinesTooBigForAHouse() {
        let ambient = AmbientModel(defaults: MemoryDefaults())
        func click(_ lat: Double, _ lon: Double) {
            ambient.houseClick(MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "Dropped pin"))
        }

        // About 111 m across: a normal house.
        for (lat, lon) in [(0.0, 0.0), (0.0, 0.001), (0.001, 0.001), (0.001, 0.0)] { click(lat, lon) }
        #expect(ambient.houseOutlineIsValid)
        #expect(!ambient.houseOutlineIsTooBig)
        #expect(ambient.plan(for: .house) != nil)

        // About 222 m tall: too big.
        ambient.clearHouse()
        for (lat, lon) in [(0.0, 0.0), (0.002, 0.0), (0.002, 0.0005)] { click(lat, lon) }
        #expect(ambient.houseOutlineIsTooBig)
        #expect(!ambient.houseOutlineIsValid)
        #expect(ambient.plan(for: .house) == nil)

        // Corner limit: 64 tiny steps are fine, 65 are not.
        ambient.clearHouse()
        for i in 0..<64 { click(0.0, Double(i) * 1e-7) }
        #expect(ambient.houseOutlineIsValid)
        click(0.0, 65 * 1e-7)
        #expect(ambient.houseOutlineIsTooBig)
        #expect(!ambient.houseOutlineIsValid)
    }

    @Test func houseActivityLevelPersistsClampsAndFeedsThePlan() throws {
        let defaults = MemoryDefaults()
        let ambient = AmbientModel(defaults: defaults)
        #expect(ambient.houseActivityLevel == 3)
        for (lat, lon) in [(0.0, 0.0), (0.0, 0.001), (0.001, 0.001), (0.001, 0.0)] {
            ambient.houseClick(MapPin(coordinate: Coordinate(latitude: lat, longitude: lon), name: "Dropped pin"))
        }
        ambient.setHouseActivity(5)
        #expect(ambient.houseArea?.activityLevel == 5)
        #expect(ambient.plan(for: .house) == .house(HouseArea(outline: ambient.houseOutline, activityLevel: 5)))
        ambient.setHouseActivity(9)
        #expect(ambient.houseActivityLevel == HouseArea.activityRange.upperBound)
        ambient.setHouseActivity(0)
        #expect(ambient.houseActivityLevel == HouseArea.activityRange.lowerBound)
        ambient.setHouseActivity(4)

        let reloaded = AmbientModel(defaults: defaults)
        #expect(reloaded.houseActivityLevel == 4)
        #expect(reloaded.houseArea?.activityLevel == 4)
    }

    @Test func houseSetupSavedBeforeActivityLevelLoadsAsNormal() throws {
        let defaults = MemoryDefaults()
        let square = [Coordinate(latitude: 0, longitude: 0), Coordinate(latitude: 0, longitude: 0.001),
                      Coordinate(latitude: 0.001, longitude: 0.001), Coordinate(latitude: 0.001, longitude: 0)]
        let data = try JSONEncoder().encode(HouseArea(outline: square))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["activityLevel"] = nil
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "ambient.house.v1")

        let ambient = AmbientModel(defaults: defaults)
        #expect(ambient.houseOutline == square)
        #expect(ambient.houseActivityLevel == 3)
        #expect(ambient.houseArea?.activityLevel == 3)
    }

    private func waitForFence(_ service: TestLocationService) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await !service.fenceIsWaiting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await service.fenceIsWaiting)
    }

    private func makeModel(planner: (any RoutePlanner)? = nil, startupEstimator: (any SignalEstimator)? = nil)
        async throws -> (AppModel, TestLocationService, TestTunnelProvider) {
        let service = TestLocationService(phones: [first])
        let tunnel = TestTunnelProvider()
        let model = AppModel(locationService: service, tunnel: tunnel, places: PlacesStore(file: placesFile),
                             routePlanner: planner, routePlayer: RoutePlayer(locationService: service, seed: 1,
                                                                            signalEstimator: startupEstimator),
                             routeDefaults: MemoryDefaults(), library: tempLibrary())
        model.startListening()
        try await waitUntil { model.connectionReady }
        await model.checkAgain()
        model.selectedPin = pin
        try #require(model.teleportUnavailable == nil)
        return (model, service, tunnel)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}

private struct TestSignalEstimator: SignalEstimator {
    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        var result = route
        for index in result.segments.indices { result.segments[index].signalEstimate = .two }
        return result
    }
}

private actor SlowStartupEstimator: SignalEstimator {
    private(set) var isEstimating = false

    func annotate(_ route: PlannedRoute) async -> PlannedRoute {
        isEstimating = true
        try? await Task.sleep(for: .milliseconds(300))
        isEstimating = false
        return route
    }
}

private actor TestLocationService: LocationService {
    struct RouteWrite: Sendable {
        let coordinate: Coordinate
        let session: LocationSessionID
    }

    nonisolated let events: AsyncStream<EngineEvent>
    private let routeGeneration = UUID()
    private(set) var routeWrites: [RouteWrite] = []
    private(set) var routeBindings = 0
    private(set) var routeFences = 0
    private var routeReply: CheckedContinuation<Bool, Never>?
    private var fenceReply: CheckedContinuation<Void, Never>?
    private var fenceFails = false
    var fenceIsWaiting: Bool { fenceReply != nil }
    private let feed: AsyncStream<EngineEvent>.Continuation
    private var phones: [PhoneSummary]
    private var tunnelAvailable = true
    private var setOutcome: Result<LocationSessionID, ParrotError>?
    private var setEvents: [EngineEvent] = []
    private var clearFails = false
    private var shutdownSucceeds = true
    private(set) var clearTargets: [String] = []
    private(set) var shutdownTarget: String?
    private(set) var shutdownDeadline: ContinuousClock.Instant?

    init(phones: [PhoneSummary]) {
        self.phones = phones
        (events, feed) = AsyncStream.makeStream()
    }

    func devices() -> [PhoneSummary] { phones }
    func setPhones(_ phones: [PhoneSummary]) { self.phones = phones }
    func setTunnelAvailable(_ available: Bool) { tunnelAvailable = available }

    func readiness(udid: String) throws(ParrotError) -> DeviceReadiness {
        guard let phone = phones.first(where: { $0.udid == udid }) else {
            throw ParrotError(code: "device_disconnected", message: "Phone disconnected.")
        }
        return DeviceReadiness(phone: phone, paired: true, developerModeEnabled: true,
                               developerToolsMounted: true, tunnelAvailable: tunnelAvailable)
    }

    func prepareDeveloperTools(udid: String, progress: @escaping @Sendable (Double?) -> Void) {}
    func revealDeveloperModeOption(udid: String) {}

    func queueSet(_ outcome: Result<LocationSessionID, ParrotError>, emitting events: [EngineEvent] = []) {
        setOutcome = outcome
        setEvents = events
    }

    func emit(_ event: EngineEvent) { feed.yield(event) }

    func setLocation(_ coordinate: Coordinate, udid: String) async throws(ParrotError) -> LocationSessionID {
        for event in setEvents { emit(event) }
        await Task.yield()
        guard let setOutcome else { throw ParrotError(code: "test", message: "Missing set result.") }
        return try setOutcome.get()
    }

    func failNextClear() { clearFails = true }
    func bindRouteLocation(udid: String) -> RouteLocationBinding {
        routeBindings += 1
        return RouteLocationBinding(session: LocationSessionID(generation: routeGeneration, requestID: 0), usbDeviceID: 7)
    }

    func setRouteLocation(
        _ coordinate: Coordinate, udid: String, binding: RouteLocationBinding,
        continuing previousSession: LocationSessionID?,
        onSubmit: @escaping @Sendable (LocationSessionID) -> Void
    ) async throws(ParrotError) -> LocationSessionID {
        let session = LocationSessionID(generation: routeGeneration, requestID: routeWrites.count + 1)
        routeWrites.append(RouteWrite(coordinate: coordinate, session: session))
        onSubmit(session)
        let acknowledged = await withCheckedContinuation { routeReply = $0 }
        fenceReply?.resume()
        fenceReply = nil
        guard acknowledged else {
            throw ParrotError(code: "device_disconnected", message: "Phone disconnected.")
        }
        return session
    }

    func acknowledgeRouteWrite(success: Bool = true) {
        routeReply?.resume(returning: success)
        routeReply = nil
    }

    func failNextFence() { fenceFails = true }

    func fenceLocationWrites(udid: String, binding: RouteLocationBinding) async -> LocationWriteFence {
        routeFences += 1
        if fenceFails {
            fenceFails = false
            acknowledgeRouteWrite(success: false)
            return .locationUncertain
        }
        if routeReply != nil { await withCheckedContinuation { fenceReply = $0 } }
        return .settled
    }

    func clearLocation(udid: String) throws(ParrotError) {
        clearTargets.append(udid)
        if clearFails {
            clearFails = false
            throw ParrotError(code: "device_disconnected", message: "Phone disconnected.")
        }
    }

    func failShutdown() { shutdownSucceeds = false }
    func shutdown(restoring udid: String?, deadline: ContinuousClock.Instant) -> Bool {
        shutdownTarget = udid
        shutdownDeadline = deadline
        feed.finish()
        return shutdownSucceeds
    }
}

private actor TestTunnelProvider: TunnelProvider {
    let status: TunnelStatus = .running
    nonisolated let statusUpdates = AsyncStream<TunnelStatus> { _ in }
    private(set) var healthChecks = 0
    private(set) var starts = 0

    func start() { starts += 1 }
    func recheckHealth() { healthChecks += 1 }
    func uninstall() {}
}
