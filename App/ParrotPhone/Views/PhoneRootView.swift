import CoreLocation
import MapKit
import ParrotCore
import SwiftUI
import UIKit

enum PhoneTab: String, CaseIterable {
    case teleport = "Teleport"
    case route = "Route"
    case wander = "Wander"
    case house = "House"

    var symbol: String {
        switch self {
        case .teleport: "location.fill"
        case .route: "point.topleft.down.to.point.bottomright.curvepath"
        case .wander: "figure.walk.motion"
        case .house: "house.fill"
        }
    }
}

struct PhoneRootView: View {
    let session: PhoneSession
    let search: any PlaceSearching

    private static let collapsedGrabberHeight: CGFloat = 14
    private static let collapsedSideInset: CGFloat = 28
    private static let collapsedBottomInset: CGFloat = 29
    private static let collapsedTabSideInset: CGFloat = 13.5
    private static let collapsedTabBottomInset: CGFloat = 13
    private static let mapAttributionClearance: CGFloat = 28
    private static let expandedMapClearance: CGFloat = 110
    private static let initialCenter = Coordinate(latitude: 37.3349, longitude: -122.0090)

    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: ContinuousClock.Instant?
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("phoneMapAppearance") private var mapAppearance = MapAppearance.standard
    @AppStorage("joystickVisible") private var joystickVisible = false
    @AppStorage("joystickExpanded") private var joystickExpanded = false
    @AppStorage("joystickTurbo") private var joystickTurbo = false
    @Namespace private var tabSelection
    @State private var tab = PhoneTab.teleport
    @State private var panelPosition = PanelPosition.collapsed
    @State private var panelDrag: PanelDrag?
    @State private var panelDragCoverage: CGFloat = 0
    #if DEBUG
    @State private var attributionProbe = PanelAttributionProbe()
    #endif
    @State private var measuredPanelCoverage: CGFloat?
    @State private var routePlaybackButtonsFrame: CGRect?
    @State private var routeListFrame: CGRect?
    @State private var tabBarTop: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewport: MapViewport?
    private var mapHeight: CGFloat { viewport?.size.height ?? 800 }
    private var mapWidth: CGFloat { viewport?.size.width ?? 0 }
    private var rootInsets: EdgeInsets { viewport?.insets ?? EdgeInsets() }

    private struct MapViewport: Equatable {
        let size: CGSize
        let insets: EdgeInsets
        let bottom: CGFloat
    }
    @State private var mapScalePerCameraMeter: Double?
    @State private var mapCameraDistance: Double?
    private var lastRealFix: RestoreMapCenter.Fix? { session.lastRealFix }
    @State private var currentSpotDeadline: ContinuousClock.Instant?
    @State private var restoreCenter: RestoreMapCenter?
    @State private var restoreCommandPending = false
    @State private var restoreFallback: (restoredAt: Date, coordinate: Coordinate?)?
    @State private var assistant = GeminiConversation()
    @State private var assistantSearchCenter = Self.initialCenter
    @State private var searchShowingResults = false
    @State private var searchReset = 0
    @State private var modal: Modal?
    @State private var tutorialPresentation: Bool?
    private let pairingStore = PairingStore.shared
    @AppStorage(TutorialPolicy.seenKey) private var hasSeenTutorial = false
    @State private var launchLocation: CoreLocationOneShot
    @State private var launchCenterFinished: Bool
    @State private var launchDeadline: ContinuousClock.Instant?
    @State private var earlyLaunchFix: CLLocation?
    @State private var camera: MapCameraPosition
    @State private var pin: PlaceResult?
    @State private var pinHaptic = 0
    @State private var places: PlacesStore
    // Drafts belong to the sheet tabs. The map also displays plans from the active session.
    @State private var draftWander: WanderArea?
    @State private var draftHouse: HouseArea?
    // Shared with the Mac app's code: Saved items (Route/Wander/House) and the Wander/House editors.
    @State private var library = LibraryModel(gpx: GPX())
    @State private var ambient: AmbientModel
    @State private var routeDraft: PhoneRouteDraft

    private enum PanelPosition: CaseIterable {
        case collapsed, medium, expanded
    }

    private enum Modal: String, Identifiable {
        case settings, setup, goHome, routeHome
        var id: Self { self }
    }

    init(session: PhoneSession, search: any PlaceSearching) {
        self.session = session
        self.search = search
        _ambient = State(initialValue: AmbientModel(townCache: session.townCache))
        _routeDraft = State(initialValue: RouteTab.makeDraft(for: session))
        let locator = session.startSpots.coreLocation ?? CoreLocationOneShot()
        _launchLocation = State(initialValue: locator)
        let environment = ProcessInfo.processInfo.environment
        let tutorialPending = TutorialPolicy.shouldAutoShow(
            hasSeen: UserDefaults.standard.bool(forKey: TutorialPolicy.seenKey), environment: environment
        )
        let target = Self.allowsLaunchCenter ? LaunchMapCenter.target(
            isFaking: session.isFaking, simulated: session.current,
            realFix: session.showsRealLocation && !tutorialPending ? locator.cachedRealLocation() : nil,
            authorized: locator.isAuthorized, tutorialPending: tutorialPending, userMoved: false
        ) : nil
        _camera = State(initialValue: Self.launchRegion(at: target))
        _launchCenterFinished = State(initialValue: !Self.allowsLaunchCenter || target != nil)
        #if DEBUG
        if environment["PARROT_DEMO"] == "1" {
            if ["park", "park-reject"].contains(environment["PARROT_DEMO_TAB"] ?? ""),
               let demoDefaults = UserDefaults(suiteName: "ParrotParkDemo") {
                _ambient = State(initialValue: AmbientModel(defaults: demoDefaults, townCache: session.townCache))
            }
            _places = State(initialValue: PlacesStore(file: URL.temporaryDirectory
                .appending(path: "ParrotDemo-\(UUID())", directoryHint: .isDirectory).appending(path: "places.json")))
            return
        }
        #endif
        _places = State(initialValue: PlacesStore())
    }

    private static var allowsLaunchCenter: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["PARROT_DEMO"] != "1" || environment["PARROT_DEMO_LAUNCH_CENTER"] == "1"
        #else
        return true
        #endif
    }

    private static func launchRegion(at target: Coordinate?) -> MapCameraPosition {
        let span: CLLocationDistance = target == nil ? 5_000 : 1_000
        return .region(MKCoordinateRegion(center: (target ?? initialCenter).mapCoordinate,
                                          latitudinalMeters: span, longitudinalMeters: span))
    }

    private var tutorialPending: Bool {
        TutorialPolicy.shouldAutoShow(hasSeen: hasSeenTutorial, environment: ProcessInfo.processInfo.environment)
    }

    private var isAwaitingRestoreLocation: Bool { restoreCommandPending || restoreCenter != nil }
    private var canShowInstallerPairingUI: Bool {
        !(tutorialPresentation ?? tutorialPending) && modal == nil
    }

    private var installerPairingPrompt: Binding<Bool> {
        let isPresented = canShowInstallerPairingUI && pairingStore.hasStagedReplacement
        return Binding(get: { isPresented }, set: { _ in })
    }

    @ViewBuilder private var installerPairingConfirmation: some View {
        if canShowInstallerPairingUI && scenePhase == .active && pairingStore.installerImportConfirmationPending {
            Label("Paired by your Mac", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 16)
                .allowsHitTesting(false)
                .task {
                    do { try await Task.sleep(for: .seconds(3)) }
                    catch {
                        ParrotLog.failure(.ui, "PhoneRootView", error)
                        return
                    }
                    pairingStore.dismissInstallerImportConfirmation()
                }
        }
    }

    private var canAwaitLaunchFix: Bool {
        !launchCenterFinished && !camera.positionedByUser && !tutorialPending && !isAwaitingRestoreLocation &&
            launchLocation.isAuthorized && session.showsRealLocation && scenePhase == .active
    }

    private func receivedLaunchLocation(_ location: CLLocation) {
        guard !launchCenterFinished, !camera.positionedByUser, !isAwaitingRestoreLocation else { return }
        guard let deadline = launchDeadline else {
            // The marker may deliver a fix before SwiftUI observes the authorization change.
            earlyLaunchFix = location
            return
        }
        guard canAwaitLaunchFix, ContinuousClock.now < deadline,
              let coordinate = CoreLocationOneShot.recentCoordinate(of: location) else { return }
        let simulated = location.sourceInformation?.isSimulatedBySoftware == true
        finishLaunchCenter(LaunchMapCenter.target(
            isFaking: simulated, simulated: simulated ? coordinate : nil, realFix: coordinate,
            authorized: launchLocation.isAuthorized, tutorialPending: tutorialPending,
            userMoved: camera.positionedByUser
        ))
    }

    private func finishLaunchCenter(_ target: Coordinate?) {
        guard !launchCenterFinished, !camera.positionedByUser, let target else { return }
        launchCenterFinished = true
        withAnimation(.easeInOut(duration: 0.3)) { camera = Self.launchRegion(at: target) }
    }

    private var route: PlannedRoute? { session.pendingRoute ?? session.playingRoute ?? (tab == .route ? routeDraft.plannedRoute : nil) }
    private var wander: WanderArea? {
        if case let .wander(area)? = session.playingAmbient { return area }
        return tab == .wander ? draftWander : nil
    }
    private var wanderParkPaths: [[Coordinate]] {
        if case let .wander(area)? = session.playingAmbient {
            if case let .park(paths) = area.style { return paths }
            return []
        }
        return tab == .wander && ambient.wanderStyle == .park ? ambient.parkPaths : []
    }

    private var house: HouseArea? {
        if case let .house(area)? = session.playingAmbient { return area }
        return tab == .house ? draftHouse : nil
    }
    private var collapsedPanelHeight: CGFloat {
        Self.collapsedGrabberHeight + PhoneTabBar.collapsedHeight + Self.collapsedTabBottomInset
    }

    private var collapsedCoverage: CGFloat {
        collapsedPanelHeight + Self.collapsedBottomInset
    }

    private var mediumCoverage: CGFloat {
        max(collapsedCoverage + 1, (mapHeight / 2).rounded())
    }

    private var expandedCoverage: CGFloat {
        max(mediumCoverage + 1, mapHeight - rootInsets.top - Self.expandedMapClearance)
    }

    private func coverage(for position: PanelPosition) -> CGFloat {
        switch position {
        case .collapsed: collapsedCoverage
        case .medium: mediumCoverage
        case .expanded: expandedCoverage
        }
    }

    @GestureState private var grabberDragging = false

    private var isCompact: Bool { panelPosition == .collapsed }
    private var panelTarget: CGFloat { panelDrag?.coverage ?? settledCoveredBottom }
    private var panelSpring: Animation? {
        reduceMotion ? nil : .interactiveSpring(response: 0.35, dampingFraction: 0.85)
    }

    private struct PanelDrag {
        let start: CGFloat
        let coverage: CGFloat
    }

    private func changePanelDrag(translation: CGFloat) {
        let start = panelDrag?.start ?? measuredPanelCoverage ?? settledCoveredBottom
        let raw = start - translation
        let limit = min(expandedCoverage, max(collapsedCoverage, raw))
        let excess = raw - limit
        let resisted = excess * 0.35 / (1 + abs(excess) / 100)
        let coverage = max(collapsedCoverage, limit + resisted)
        // Keep the last drag coverage as the origin for the release spring.
        withTransaction(Transaction(animation: nil)) {
            panelDragCoverage = coverage
            panelDrag = PanelDrag(start: start, coverage: coverage)
        }
    }

    private func endPanelDrag(projectedTranslation: CGFloat?) {
        guard let drag = panelDrag else { return }
        let projection = projectedTranslation.map { drag.start - $0 } ?? settledCoveredBottom
        let destination = PanelPosition.allCases.min {
            abs(coverage(for: $0) - projection) < abs(coverage(for: $1) - projection)
        } ?? panelPosition
        movePanel(to: destination)
    }

    private func movePanel(to position: PanelPosition) {
        withAnimation(panelSpring) {
            panelPosition = position
            panelDrag = nil
        }
    }

    private func cyclePanel() {
        switch panelPosition {
        case .collapsed: movePanel(to: .medium)
        case .medium: movePanel(to: .expanded)
        case .expanded: movePanel(to: .collapsed)
        }
    }

    private var joystickInputActive: Bool {
        joystickRendered && modal == nil && scenePhase != .background
    }

    private var joystickCoveredBottom: CGFloat {
        max(MapAttributionLayout.cameraCoverage(livePanelCoverage, collapsed: collapsedCoverage,
                                                medium: mediumCoverage), livePanelCoverage)
    }

    private var canClearParkPathsFromMap: Bool {
        tab == .wander && ambient.wanderStyle == .park && ambient.wanderTool == .drawPath &&
            !ambient.parkPaths.isEmpty && !AmbientGlue.isBusy(session)
    }

    private var showsMapClearButton: Bool { pin != nil || canClearParkPathsFromMap }

    private static let mapControlSize: CGFloat = 46
    private static let mapControlSpacing: CGFloat = 8
    private static let mapControlsTopPadding: CGFloat = 8
    // Two buttons plus top padding leave 2 pt above the expanded panel.
    private static let mapControlsPanelGap: CGFloat = 2

    private var mapControlCount: Int { showsMapClearButton ? 8 : 7 }

    private var mapControlColumnCount: Int {
        // Use the detent so the controls keep their layout during a drag.
        let controlsCoverage = settledCoveredBottom
        let height = mapHeight - rootInsets.top - max(rootInsets.bottom, controlsCoverage)
            - Self.mapControlsTopPadding - Self.mapControlsPanelGap
        let stride = Self.mapControlSize + Self.mapControlSpacing
        let fits = Int(((height + Self.mapControlSpacing) / stride).rounded(.down))
        return min(mapControlCount, max(1, fits))
    }

    private var verticalControlsHeight: CGFloat {
        Self.mapControlsTopPadding + CGFloat(mapControlColumnCount) * Self.mapControlSize
            + CGFloat(mapControlColumnCount - 1) * Self.mapControlSpacing
    }

    private var usesHorizontalMapControls: Bool { mapControlColumnCount < mapControlCount }

    private var mapControlsTrailingPadding: CGFloat {
        let overflow = mapControlCount - mapControlColumnCount
        let rowWidth = Self.mapControlSize + CGFloat(overflow) * (Self.mapControlSize + Self.mapControlSpacing)
        let safeWidth = mapWidth - rootInsets.leading - rootInsets.trailing
        return min(16, max(0, safeWidth - rowWidth))
    }

    private var joystickExposedHeight: CGFloat {
        let topClearance: CGFloat = usesHorizontalMapControls ? 58 : 0
        return mapHeight - rootInsets.top - joystickCoveredBottom - topClearance
    }

    private var joystickBottomMargin: CGFloat { joystickExposedHeight >= 128 ? 14 : 6 }

    private var joystickBottomClearance: CGFloat {
        let sheetClearance = max(rootInsets.bottom, joystickCoveredBottom) + joystickBottomMargin
        // Leave space for the attribution above the current sheet edge.
        let attributionClearance = max(rootInsets.bottom, livePanelCoverage) + Self.mapAttributionClearance
        return max(sheetClearance, attributionClearance)
    }

    private var joystickSizing: FloatingJoystick.Sizing? {
        guard joystickVisible else { return nil }
        let availableHeight = joystickExposedHeight + joystickCoveredBottom - joystickBottomClearance
        // Leave room beside the map controls when the pad reaches their vertical span.
        let desiredDiameter = joystickExpanded ? FloatingJoystick.expandedDiameter : FloatingJoystick.regularDiameter
        let desiredHeight = desiredDiameter + 16
        let topClearance: CGFloat = usesHorizontalMapControls ? 58 : 0
        let trailingMargin: CGFloat = availableHeight - desiredHeight + topClearance < verticalControlsHeight ? 70 : 16
        let availableWidth = mapWidth - rootInsets.leading - rootInsets.trailing - 16 - trailingMargin

        let advanced = session.settings.advancedControls
        let controlWidth: CGFloat = availableHeight < 109 ? 128 : 70
        let speedWidth = advanced ? FloatingJoystick.speedColumnWidth + 10 : 0
        let desiredWidth = desiredDiameter + controlWidth + speedWidth
        return FloatingJoystick.Sizing(width: min(desiredWidth, availableWidth), height: availableHeight,
                                       expanded: joystickExpanded, advanced: advanced)
    }

    private var joystickRendered: Bool { joystickSizing != nil }

    @ViewBuilder private var joystickOverlay: some View {
        if let sizing = joystickSizing {
            FloatingJoystick(session: session, expanded: $joystickExpanded, turbo: $joystickTurbo, sizing: sizing)
                .padding(.leading, 16)
                .padding(.bottom, joystickBottomClearance - rootInsets.bottom)
        }
    }

    private var isPlacingWanderPoint: Bool {
        tab == .wander && !AmbientGlue.isBusy(session) &&
            (ambient.isPlacingWanderCenter || ambient.isPlacingWanderStartPoint)
    }

    private var showsWanderStartZone: Bool {
        isPlacingWanderPoint && ambient.isPlacingWanderStartPoint
    }

    private var map: some View {
        ZStack {
            PhoneMap(camera: $camera, appearance: mapAppearance, pin: pin, route: route, wander: wander,
                     parkCoordinates: wanderParkPaths, house: house,
                     favorites: places.favorites, current: isAwaitingRestoreLocation ? nil : session.current,
                     confirmed: session.isConnected && !session.isLocationUncertain, session: session,
                     isPlacingWanderPoint: isPlacingWanderPoint, showsWanderStartZone: showsWanderStartZone,
                     onDrop: dropPin, onFavorite: chooseFavorite, onLaunchLocation: receivedLaunchLocation,
                     onRealLocation: receivedRealLocation,
                     isAwaitingRestoreLocation: isAwaitingRestoreLocation, restoreFallback: restoreFallback,
                     coveredBottom: collapsedCoverage)
                .onMapCameraChange { context in
                    guard mapWidth > 0, context.camera.distance > 0, context.rect.width > 0 else { return }
                    assistantSearchCenter = Coordinate(latitude: context.camera.centerCoordinate.latitude,
                                                       longitude: context.camera.centerCoordinate.longitude)
                    mapCameraDistance = context.camera.distance
                    let metersPerMapPoint = MKMetersPerMapPointAtLatitude(context.camera.centerCoordinate.latitude)
                    mapScalePerCameraMeter = context.rect.width * metersPerMapPoint / (mapWidth * context.camera.distance)
                }
                .ignoresSafeArea()
        }
    }

    private var launchMap: some View {
        map
            .onChange(of: camera.positionedByUser) { _, moved in
                if moved {
                    launchCenterFinished = true
                    currentSpotDeadline = nil
                }
            }
            .onChange(of: session.isFaking, initial: true) { _, faking in
                guard faking, launchDeadline.map({ ContinuousClock.now < $0 }) ?? true else { return }
                finishLaunchCenter(LaunchMapCenter.target(
                    isFaking: true, simulated: session.current, realFix: nil,
                    authorized: launchLocation.isAuthorized, tutorialPending: tutorialPending,
                    userMoved: camera.positionedByUser
                ))
            }
            .onChange(of: canAwaitLaunchFix, initial: true) { _, canAwait in
                guard canAwait, launchDeadline == nil else { return }
                launchDeadline = ContinuousClock.now + .seconds(5)
                if let fix = earlyLaunchFix {
                    earlyLaunchFix = nil
                    receivedLaunchLocation(fix)
                }
                guard !launchCenterFinished else { return }
                finishLaunchCenter(LaunchMapCenter.target(
                    isFaking: false, simulated: nil, realFix: launchLocation.cachedRealLocation(),
                    authorized: true, tutorialPending: false, userMoved: camera.positionedByUser
                ))
            }
            .task(id: launchDeadline) { [deadline = launchDeadline] in
                guard let deadline, !launchCenterFinished else { return }
                do { try await ContinuousClock().sleep(until: deadline) }
                catch {
                    ParrotLog.failure(.ui, "PhoneRootView", error)
                    return
                }
                launchCenterFinished = true
            }
    }

    var body: some View {
        ZStack {
            mapLayer
                .onGeometryChange(for: MapViewport.self) { geometry in
                    let insets = geometry.safeAreaInsets
                    return MapViewport(
                        size: CGSize(width: geometry.size.width + insets.leading + insets.trailing,
                                     height: geometry.size.height + insets.top + insets.bottom),
                        insets: insets,
                        bottom: geometry.frame(in: .global).maxY + insets.bottom
                    )
                } action: { viewport = $0 }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            GeometryReader { geometry in
                let bottom = geometry.frame(in: .global).maxY
                let keyboardClearance = max(0, (viewport?.bottom ?? bottom) - bottom)
                panel(in: geometry.size, keyboardClearance: keyboardClearance)
            }
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        }
        .overlay(alignment: .top) { installerPairingConfirmation }
        .showsTutorialOnFirstLaunch { tutorialPresentation = $0 }
        .alert("The Mac sent a new pairing file. Use it?", isPresented: installerPairingPrompt) {
            Button("Use") { pairingStore.resolveInstallerPairing(use: true) }
            Button("Keep current", role: .cancel) { pairingStore.resolveInstallerPairing(use: false) }
        }
        .sheet(item: $modal, onDismiss: session.cancelGoHomeDialog) { modal in
            switch modal {
            case .settings: SettingsView(model: session, settings: session.settings, ambient: ambient)
            case .setup: NavigationStack { SetupView(model: session, showsDone: true) }
            case .routeHome:
                HomeSetupSheet(session: session, settings: session.settings, search: search,
                               onSaved: addSavedHomeAsStop)
            case .goHome:
                GoHomeConfirmation(session: session)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var mapLayer: some View {
        launchMap
            .task(id: restoreCenter) { [request = restoreCenter] in
                guard let request else { return }
                do { try await Task.sleep(for: .seconds(5)) }
                catch {
                    ParrotLog.failure(.ui, "PhoneRootView", error)
                    return
                }
                guard restoreCenter == request else { return }
                finishRestoreCenter(request, at: request.target(fix: lastRealFix, timedOut: true), timedOut: true)
            }
            .overlay(alignment: .bottomLeading) { joystickOverlay }
            .overlay(alignment: .topTrailing) {
                mapControls
                    .padding(.top, Self.mapControlsTopPadding)
                    .padding(.trailing, mapControlsTrailingPadding)
            }
            .sensoryFeedback(.impact, trigger: pinHaptic)
            .onChange(of: joystickTurbo, initial: true) { _, enabled in
                session.joystickTurbo = enabled
            }
            .onChange(of: joystickInputActive, initial: true) { _, active in
                session.setJoystickActive(active)
            }
            .onDisappear { session.setJoystickActive(false) }
            .onChange(of: mapAppearance) { _, value in ParrotLog.write(.settings, "phoneMapAppearance=\(value)") }
            .onChange(of: joystickVisible) { _, value in ParrotLog.write(.settings, "joystickVisible=\(value)") }
            .onChange(of: joystickExpanded) { _, value in ParrotLog.write(.settings, "joystickExpanded=\(value)") }
            .onChange(of: joystickTurbo) { _, value in ParrotLog.write(.settings, "joystickTurbo=\(value)") }
            .onChange(of: scenePhase, initial: true) { _, phase in
                ParrotLog.write(.lifecycle, "Scene phase: \(phase)")
                session.setBackgrounded(phase == .background)
                if phase == .active { pairingStore.checkInstallerPairing() }
                if phase == .background {
                    currentSpotDeadline = nil
                    backgroundedAt = .now
                } else if phase == .active, let backgroundedAt {
                    self.backgroundedAt = nil
                    if ContinuousClock.now - backgroundedAt > .seconds(60),
                       let control = session.control as? IDevicePhoneLocationControl {
                        Task { await control.refreshLocationConnectionAfterBackground() }
                    }
                }
            }
            .onChange(of: session.goHomePhase) { _, phase in
                if phase == .planning || phase == .confirming {
                    modal = .goHome
                } else if (phase == .idle || phase == .driving), modal == .goHome {
                    modal = nil
                }
            }
            .onChange(of: pin?.coordinate) { _, _ in currentSpotDeadline = nil }
            .onChange(of: session.current) { _, coordinate in
                currentSpotDeadline = nil
                if let coordinate, session.goHomePhase == .driving || session.magnitude > 0 {
                    center(on: coordinate, distance: 1_500)
                }
            }
            // Watched here (not in RouteTab) so a change made from any tab re-plans the draft.
            .onChange(of: session.settings.realRoadsChoice) { _, _ in routeDraft.replan() }
            .onChange(of: showsAssistant) { _, visible in
                if !visible { assistant.reset() }
            }
            .onChange(of: session.hasPlayback) { _, playing in
                if !playing { library.reportLoad(nil) }
            }
            .onOpenURL { url in
                guard url.isFileURL else { return }
                PairingStore.shared.importFile(at: url)
                if modal != .settings {
                    session.cancelGoHomeDialog()
                    modal = .setup
                }
            }
            .task {
                await configureDemo()
                if typeSize.isAccessibilitySize { expandDetails() }
            }
    }

    private func panel(in size: CGSize, keyboardClearance: CGFloat) -> some View {
        // The drag origin follows the finger, and the offset animates to the selected detent.
        PanelMotion(coverageOffset: panelTarget - panelDragCoverage) { coverageOffset in
            let coverage = max(collapsedCoverage, panelDragCoverage + coverageOffset)
            let mix = min(1, max(0, (coverage - collapsedCoverage) / (mediumCoverage - collapsedCoverage)))
            let detailProgress = min(1, mix / 0.35)
            let detailOpacity = detailProgress * detailProgress * (3 - 2 * detailProgress)
            let compact = 1 - mix
            // Coverage increases as the top rises, so compact is 1 at the collapsed top.
            let sideInset = 8 + (Self.collapsedSideInset - 8) * compact
            let bottomInset = 10 + (Self.collapsedBottomInset - 10) * compact
            let tabBottomGap = Self.collapsedBottomInset + Self.collapsedTabBottomInset
            let tabBottom = tabBottomGap - bottomInset
            let compactHeight = Self.collapsedGrabberHeight + PhoneTabBar.collapsedHeight + tabBottom
            let height = max(32, compactHeight * compact, coverage - keyboardClearance - bottomInset)
            // Place the surface from one rectangle in viewport coordinates.
            let panelFrame = CGRect(x: sideInset, y: size.height - bottomInset - height,
                                    width: max(0, size.width - 2 * sideInset), height: height)
            let tabSideGap = Self.collapsedSideInset + Self.collapsedTabSideInset
            let detailBottom = (collapsedPanelHeight - Self.collapsedGrabberHeight) * compact
            let collapsedRadius = collapsedPanelHeight / 2
            let shape = RoundedRectangle(cornerRadius: collapsedRadius, style: .continuous) // Same pill corners at every height.
            let grabberHeight = Self.collapsedGrabberHeight

            let panelBody = VStack(spacing: 0) {
                Color.clear.frame(height: grabberHeight)
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)

                    placeSearchPanel(detailsVisible: detailOpacity > 0.01)

                    if !searchShowingResults { tabContent }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 8 * mix)
                .environment(\.phoneTabBarClearance, max(0, PhoneTabBar.collapsedHeight + tabBottom - detailBottom))
                .opacity(detailOpacity)
                .allowsHitTesting(detailOpacity > 0.01)
                .accessibilityHidden(detailOpacity <= 0.01)
            }
            .frame(height: max(grabberHeight, height - detailBottom), alignment: .top)
            .clipped()
            .frame(width: panelFrame.width, height: panelFrame.height, alignment: .top)
            .clipShape(shape)
            .background {
                if #available(iOS 26, *) {
                    // The open panel is 17% more solid than the bare glass; the pill is unchanged.
                    shape.fill(Color(.systemBackground).opacity(0.17 * mix))
                    Color.clear.glassEffect(.regular, in: shape)
                        .opacity(1 - 0.17 * mix)
                        .overlay { shape.fill(Color.white.opacity(0.12 * compact)) }
                } else {
                    shape.fill(.thinMaterial)
                }
            }
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.10 * (1 - mix)), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.23), radius: 24, y: 3)
            .contentShape(shape)
            .modifier(PanelPanGesture(isExpanded: panelPosition == .expanded, grabberHeight: grabberHeight,
                                      move: changePanelDrag, end: endPanelDrag))
            .overlay(alignment: .top) { grabber(height: grabberHeight, mix: mix) }
            #if DEBUG
            .overlay(alignment: .top) {
                if attributionProbe.enabled {
                    PanelAttributionProbe.Marker(probe: attributionProbe)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
            }
            #endif
            let attributionHeight = MapAttributionLayout.hostHeight
            let attributionY = panelFrame.minY - MapAttributionLayout.defaultGap - attributionHeight / 2
            let actualCoverage = ((size.height - panelFrame.minY + keyboardClearance) * 4).rounded() / 4

            ZStack {
                attributionHost(coverage: coverage)
                    .frame(width: MapAttributionLayout.hostWidth, height: attributionHeight)
                    .padding(.leading, rootInsets.leading + MapAttributionLayout.leadingInset)
                    .frame(width: size.width, alignment: .leading)
                    .position(x: size.width / 2, y: attributionY)

                panelBody
                    .position(x: panelFrame.midX, y: panelFrame.midY)

                // Anchor the pill to the viewport so the moving surface cannot shift it.
                PhoneTabBar(tab: $tab, selection: tabSelection, glassOpacity: 1, mix: mix)
                    .frame(width: max(0, size.width - 2 * tabSideGap))
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { tabBarTop = $0 }
                    .position(x: size.width / 2, y: size.height - tabBottomGap - PhoneTabBar.collapsedHeight / 2)
            }
            .frame(width: size.width, height: size.height)
            .onChange(of: actualCoverage, initial: true) { _, coverage in
                measuredPanelCoverage = coverage
            }
        }
    }

    private func attributionHost(coverage: CGFloat) -> some View {
        #if DEBUG
        MapAttributionPlacement(probe: attributionProbe, sampleCoverage: coverage, dragging: panelDrag != nil)
        #else
        MapAttributionPlacement()
        #endif
    }

    private func grabber(height: CGFloat, mix: CGFloat) -> some View {
        Button(action: cyclePanel) {
            Capsule()
                .fill(.white.opacity(0.45 * (1 - mix)))
                .overlay { Capsule().fill(.secondary.opacity(0.55 * mix)) }
                .frame(width: 52, height: 3.5)
                .padding(.top, 5)
                .frame(maxWidth: .infinity)
                .frame(height: height, alignment: .top)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .highPriorityGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($grabberDragging) { _, dragging, _ in dragging = true }
                .onChanged { changePanelDrag(translation: $0.translation.height) }
                .onEnded { endPanelDrag(projectedTranslation: $0.predictedEndTranslation.height) }
        )
        .onChange(of: grabberDragging) { _, dragging in
            if !dragging { endPanelDrag(projectedTranslation: nil) }
        }
        .accessibilityLabel("Panel grabber")
        .accessibilityIdentifier("phone-panel-grabber")
        .accessibilityValue(panelPosition == .expanded ? "Large" : panelPosition == .medium ? "Medium" : "Collapsed")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: movePanel(to: isCompact ? .medium : .expanded)
            case .decrement: movePanel(to: panelPosition == .expanded ? .medium : .collapsed)
            @unknown default: break
            }
        }
    }

    @ViewBuilder private var tabContent: some View {
        switch tab {
        case .teleport:
            TeleportTab(session: session, places: places, pin: pin,
                        showsDetails: true, onChoose: selectPlace)
        case .route:
            RouteTab(session: session, library: library, draft: routeDraft) { frame in
                routePlaybackButtonsFrame = frame
            } onListFrameChange: { frame in
                routeListFrame = frame
            }
        case .wander:
            WanderTab(session: session, ambient: ambient, library: library, area: $draftWander)
        case .house:
            HouseTab(session: session, ambient: ambient, library: library, area: $draftHouse)
        }
    }

    /// "Current Location" is offered only for adding a route stop; Teleport/Wander/House gain nothing from it.
    private var currentLocationSource: CurrentLocationSource? {
        guard tab == .route else { return nil }
        return CurrentLocationSource(session: session, isActive: scenePhase == .active)
    }

    /// The "Home" row under "Current Location" on the Route tab.
    private var homeRowSource: HomeRowSource? {
        guard tab == .route else { return nil }
        return HomeRowSource(saved: session.settings.home, onAdd: { modal = .routeHome })
    }

    private func addSavedHomeAsStop(_ home: SavedHome) {
        searchShowingResults = false
        searchReset += 1
        chooseSearchResult(PlaceResult(name: "Home", subtitle: home.name, coordinate: home.coordinate))
    }

    private var searchPrompt: String {
        switch tab {
        case .teleport: "Search places or enter coordinates"
        case .route: "Search to add a stop"
        case .wander:
            switch ambient.wanderTool {
            case .setCenter: "Search for the middle of the area"
            case .setStartPoint: "Search for the start point"
            case .addFavorite: "Search to add a favourite spot"
            case .drawPath: "Search to add a path point"
            }
        case .house: "Search for the house"
        }
    }

    /// A search result does what a touch-and-hold would do in that tab, using the place's real name.
    private func chooseSearchResult(_ place: PlaceResult) {
        switch tab {
        case .teleport:
            selectPlace(place)
            return
        case .route:
            routeDraft.add(place.coordinate, name: place.name)
        case .wander:
            AmbientGlue.route(pin: place.coordinate, name: place.name, kind: .wander, ambient: ambient,
                              locked: AmbientGlue.isBusy(session))
        case .house:
            break  // just show the place; the outline is drawn by touching and holding around it
        }
        center(on: place.coordinate, distance: tab == .house ? 600 : 2_100)
    }

    private func placeSearchPanel(detailsVisible: Bool) -> some View {
        let bar: ((CGFloat) -> GeminiAskBar)? = showsAssistant ? { assistantBar($0) } : nil
        return PlaceSearchPanel(search: search, prompt: searchPrompt, onChoose: chooseSearchResult,
                                currentLocation: currentLocationSource, home: homeRowSource,
                                onFocus: { movePanel(to: .expanded) }, isCompact: isCompact,
                                showsSheetDetails: detailsVisible,
                                isAtSearchHeight: panelPosition == .expanded,
                                isShowingResults: $searchShowingResults, assistant: bar)
            .id("\(tab.rawValue)-\(searchReset)")
            .padding(.bottom, searchShowingResults ? 0 : 14)
    }

    private var showsAssistant: Bool {
        session.settings.advancedControls && session.settings.assistantEnabled
    }

    private var assistantApp: PhoneAssistantApp {
        PhoneAssistantApp(session: session, places: places, library: library,
                          center: assistantSearchCenter, prepareDraft: prepareAssistantDraft)
    }

    private func assistantBar(_ height: CGFloat) -> GeminiAskBar {
        GeminiAskBar(conversation: assistant, height: height, isAtSearchHeight: panelPosition == .expanded,
                     canStart: session.isConnected && assistantApp.canMakeChanges,
                     canUndo: assistantApp.canMakeChanges,
                     onFocus: { movePanel(to: .expanded) },
                     onAsk: { assistant.submit(app: assistantApp) },
                     onStart: { Task { await startAssistantStep() } },
                     onUndo: { assistant.undo(app: assistantApp) })
    }

    private func prepareAssistantDraft(_ setup: AssistantSetup) throws {
        guard PhoneAssistantApp.locationIsIdle(session) else {
            throw AssistantToolError("Wait until playback or location changes finish.")
        }
        switch setup {
        case let .teleport(place):
            tab = .teleport
            selectPlace(PlaceResult(name: place.name, subtitle: place.address ?? "", coordinate: place.coordinate))
        case let .route(stops, mode, speed):
            let waypoints = stops.map { PhoneRouteWaypoint(coordinate: $0.coordinate, name: $0.name) }
            guard routeDraft.load(mode: mode, waypoints: waypoints) else {
                throw AssistantToolError(SavedLoad.blockedMessage)
            }
            if let speed { routeDraft.speedPercent = speed }
            tab = .route
            if let first = stops.first { center(on: first.coordinate) }
        case let .wander(area):
            library.reportLoad(nil)
            ambient.load(area)
            if let message = library.loadMessage { throw AssistantToolError(message) }
            tab = .wander
            center(on: ambient.wanderArea?.center ?? area.center)
        case let .house(area):
            library.reportLoad(nil)
            ambient.load(area)
            if let message = library.loadMessage { throw AssistantToolError(message) }
            tab = .house
            if let first = area.outline.first { center(on: first, distance: 600) }
        }
        searchReset += 1
        expandDetails()
    }

    private func startAssistantStep() async {
        guard assistantApp.canMakeChanges, session.isConnected, !assistant.isStarting,
              !assistant.startedFirstStep, let step = assistant.steps.first else { return }
        assistant.isStarting = true
        assistant.startIssue = nil
        defer { assistant.isStarting = false }
        do {
            try prepareAssistantDraft(step.setup)
            // TODO: Phase 2 should hand the full plan to a user-started sequencer and honor step durations.
            switch step.setup {
            case let .teleport(place):
                guard await session.teleport(to: place.coordinate, name: place.name) else { return }
                assistant.startedFirstStep = true
                try places.recordTeleport(name: place.name, coordinate: place.coordinate)
            case let .route(stops, mode, _):
                guard session.settings.realRoadsChoice != nil else {
                    throw AssistantToolError("Choose a road preference in Route, then tap Start again.")
                }
                let waypointIDs = routeDraft.waypoints.map(\.id)
                await routeDraft.waitForPlanning()
                guard assistantApp.canMakeChanges, session.isConnected, !routeDraft.isPlanning,
                      routeDraft.waypoints.map(\.id) == waypointIDs, routeDraft.mode == mode,
                      routeDraft.points == stops.map(\.coordinate), let route = routeDraft.plannedRoute else {
                    throw AssistantToolError("The route isn’t ready. Check the Route tab and try again.")
                }
                var settings = routeDraft.movement
                settings.speedPercent = routeDraft.speedPercent
                settings.repeatMode = .once
                settings.signal = session.settings.preferredSignal
                await session.start(route: route, settings: settings)
            case .wander:
                guard await AmbientGlue.start(.wander, ambient: ambient, session: session) else {
                    throw AssistantToolError("Check the Wander tab for what this setup needs.")
                }
            case .house:
                guard await AmbientGlue.start(.house, ambient: ambient, session: session) else {
                    throw AssistantToolError("Check the House tab for what this setup needs.")
                }
            }
            assistant.startedFirstStep = true
        } catch {
            assistant.startIssue = error.localizedDescription
        }
    }

    private var connectionStatus: some View {
        PhoneConnectionIndicator(
            status: PhoneConnectionIndicatorStatus(
                isConnected: session.isConnected,
                isLocationUncertain: session.isLocationUncertain,
                isFaking: session.isFaking
            ),
            onSetup: { modal = .setup }
        )
    }

    private var tabShowsPlayback: Bool {
        guard !searchShowingResults else { return false }
        switch tab {
        case .route:
            guard session.playingRoute != nil, let frame = routePlaybackButtonsFrame,
                  let routeListFrame, let tabBarTop else { return false }
            return routeListFrame.contains(frame) && frame.maxY <= tabBarTop
        case .wander, .house: return session.playingAmbient != nil
        case .teleport: return false
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            statusHeader(showsPlaybackButtons: session.hasPlayback && !tabShowsPlayback)
            if let message = session.message {
                HStack(alignment: .firstTextBaseline) {
                    Label(message, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                    Spacer(minLength: 4)
                    Button("Dismiss message", systemImage: "xmark") { session.dismissMessage() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                .foregroundStyle(ParrotPalette.warning)
            }
        }
    }

    private func statusHeader(showsPlaybackButtons: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 35, height: 35)
                .foregroundStyle(session.isConnected ? ParrotPalette.accent : ParrotPalette.warning)
                .background(.quaternary, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.isConnected ? "This iPhone is ready" : "No iPhone connected")
                    .font(.subheadline.weight(.semibold))
                Text(activityDescription)
                    .font(.caption)
                    .foregroundStyle(session.isConnected && !session.isLocationUncertain
                                     ? ParrotPalette.accent : Color.secondary)
            }
            Spacer(minLength: 0)
            if !session.isConnected {
                Button("Setup") { modal = .setup }
                    .font(.subheadline.weight(.semibold))
            }
            if showsPlaybackButtons {
                playbackButtons
            }
        }
    }

    private var playbackButtons: some View {
        HStack(spacing: 8) {
            switch session.state {
            case .paused:
                Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
            case .playing:
                Button("Pause", systemImage: "pause.fill") { Task { await session.pause() } }
            default:
                EmptyView()
            }
            Button("Stop", systemImage: "stop.fill") { Task { await session.stop() } }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(ParrotPrimaryButtonStyle(iconOnly: true))
    }

    private var overridingActivityDescription: String? {
        if session.isRestoring { return "Restoring real location…" }
        if let destination = session.teleportDestination { return "Moving to \(destination)…" }
        if session.goHomePhase == .driving { return "Driving home…" }
        if session.isLocationUncertain {
            return "This iPhone may still be using a simulated location"
        }
        return nil
    }

    private var activityDescription: String {
        if let overridingActivityDescription { return overridingActivityDescription }
        if session.hasPlayback, let plan = session.playingAmbient {
            let title = if case .wander = plan { "Wander" } else { "House" }
            if case .paused = session.state { return "\(title) paused" }
            return session.ambientActivity.map { "\(title) — \($0.description)" } ?? "\(title) starting…"
        }
        if session.hasPlayback, let route = session.playingRoute {
            switch session.state {
            case .playing:
                return "\(route.mode.routeName) — \(session.settings.unit.format(metersPerSecond: session.sample?.speedMps ?? 0))"
            case .paused: return "\(route.mode.routeName) paused"
            case .finished: return "\(route.mode.routeName) finished"
            default: break
            }
        }
        return session.isFaking ? "At \(session.placeName ?? "Custom spot")" : "Using real location"
    }

    private var mapControls: some View {
        MapControlsLayout(columnCount: mapControlColumnCount, size: Self.mapControlSize,
                          spacing: Self.mapControlSpacing) {
            roundButton("Settings", icon: "gearshape") { modal = .settings }
            roundButton("Go home", icon: "house", iconTint: ParrotPalette.parrotOrange) { session.requestGoHome() }
                .disabled(!session.canGoHome)
            roundButton("Restore real location", icon: "arrow.uturn.backward") {
                currentSpotDeadline = nil
                restoreCommandPending = true
                Task { await restoreAndRecenter() }
            }
            .disabled((!session.isFaking && !session.hasPlayback && !session.isLocationUncertain) || session.isRestoring || restoreCommandPending)
            roundButton("Center on current spot", icon: "location") {
                centerOnCurrentSpot()
            }
            roundButton("Joystick", icon: "gamecontroller", selected: joystickVisible) {
                joystickVisible.toggle()
            }
            .accessibilityValue(joystickVisible ? "On" : "Off")
            mapAppearanceMenu
            connectionStatus
            if showsMapClearButton {
                roundButton(canClearParkPathsFromMap ? "Clear park paths" : "Remove dropped pin",
                            icon: "xmark", iconTint: ParrotPalette.parrotOrange) {
                    if canClearParkPathsFromMap {
                        ambient.clearParkPaths()
                    } else {
                        clearPin()
                    }
                }
                .transition(.scale(scale: 0.75).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showsMapClearButton)
    }

    private struct MapControlsLayout: Layout {
        let columnCount: Int
        let size: CGFloat
        let spacing: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let rows = min(columnCount, subviews.count)
            let columns = subviews.count - rows + 1
            return CGSize(width: size + CGFloat(columns - 1) * (size + spacing),
                          height: size + CGFloat(rows - 1) * (size + spacing))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let stride = size + spacing
            let buttonProposal = ProposedViewSize(width: size, height: size)
            for (index, subview) in subviews.enumerated() {
                let row = index < columnCount ? index : 0
                let column = max(0, index - columnCount + 1)
                subview.place(at: CGPoint(x: bounds.maxX - CGFloat(column) * stride,
                                          y: bounds.minY + CGFloat(row) * stride),
                              anchor: .topTrailing, proposal: buttonProposal)
            }
        }
    }

    private var mapAppearanceMenu: some View {
        Menu {
            Picker("Map style", selection: $mapAppearance) {
                ForEach(MapAppearance.allCases, id: \.self) { appearance in
                    Label(appearance.rawValue, systemImage: appearance.symbol).tag(appearance)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "map")
                .modifier(PhoneMapControlAppearance())
        }
        .buttonStyle(MapButtonStyle())
        .accessibilityLabel("Map style")
        .accessibilityValue(mapAppearance.rawValue)
    }

    private func clearPin() {
        pin = nil
    }

    private var canCenterOnRealLocation: Bool {
        launchLocation.isAuthorized && session.showsRealLocation && !isAwaitingRestoreLocation &&
            scenePhase == .active && !tutorialPending
    }

    private func centerOnCurrentSpot() {
        currentSpotDeadline = nil
        let simulated = session.current
        let droppedPin = pin?.coordinate
        let canUseReal = simulated == nil && droppedPin == nil && canCenterOnRealLocation
        let realFix = canUseReal ? cachedCurrentSpotFix : nil
        if let target = CurrentSpotMapCenter.target(simulated: simulated, pin: droppedPin, realFix: realFix) {
            if canUseReal {
                center(on: target, distance: realLocationCameraDistance)
            } else {
                center(on: target)
            }
        } else if canUseReal {
            // PhoneMap is already requesting updates from Core Location.
            currentSpotDeadline = ContinuousClock.now + .seconds(5)
        }
    }

    private var cachedCurrentSpotFix: Coordinate? {
        if let fix = lastRealFix, fix.restoredAt == session.realLocationRestoredAt,
           fix.coordinate.isValid, abs(fix.timestamp.timeIntervalSinceNow) <= 5 {
            return fix.coordinate
        }
        let cached = launchLocation.cachedRealLocation()
        return cached == session.lastSimulatedLocationBeforeRestore ? nil : cached
    }

    private var realLocationCameraDistance: Double {
        let metersPerCameraMeter = mapScalePerCameraMeter.map { $0 * mapWidth }
        return RestoreMapCenter.cameraDistance(current: mapCameraDistance, metersPerCameraMeter: metersPerCameraMeter)
    }

    private func restoreAndRecenter() async {
        defer { restoreCommandPending = false }
        let startSpot = session.startSpots.startSpot
        guard await session.restore(), let restoredAt = session.realLocationRestoredAt else { return }
        clearPin()
        let request = RestoreMapCenter(restoredAt: restoredAt, startSpot: startSpot,
                                       simulated: session.lastSimulatedLocationBeforeRestore)
        restoreCenter = request
        centerOnFreshFix()
    }

    private func receivedRealLocation(_ location: CLLocation, restoredAt: Date?) {
        if let lastRealFix, lastRealFix.restoredAt == restoredAt, lastRealFix.timestamp > location.timestamp {
            return
        }
        let coordinate = Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        session.lastRealFix = .init(coordinate: coordinate, timestamp: location.timestamp, restoredAt: restoredAt)
        centerOnFreshFix()

        guard let deadline = currentSpotDeadline else { return }
        if ContinuousClock.now >= deadline {
            currentSpotDeadline = nil
            return
        }
        guard canCenterOnRealLocation, pin == nil, session.current == nil,
              restoredAt == session.realLocationRestoredAt,
              let coordinate = CoreLocationOneShot.recentCoordinate(of: location) else { return }
        center(on: coordinate, distance: realLocationCameraDistance)
    }

    private func centerOnFreshFix() {
        guard let request = restoreCenter, let target = request.target(fix: lastRealFix, timedOut: false) else { return }
        finishRestoreCenter(request, at: target, timedOut: false)
    }

    private func finishRestoreCenter(_ request: RestoreMapCenter, at coordinate: Coordinate?, timedOut: Bool) {
        withAnimation(.easeInOut(duration: 0.3)) {
            if timedOut { restoreFallback = (request.restoredAt, coordinate) }
            restoreCenter = nil
            guard pin == nil, session.showsRealLocation, session.realLocationRestoredAt == request.restoredAt,
                  scenePhase == .active, let coordinate else { return }
            center(on: coordinate, distance: realLocationCameraDistance)
        }
    }

    private func roundButton(_ title: String, icon: String, iconTint: Color? = nil, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .modifier(PhoneMapControlAppearance(fill: selected ? ParrotPalette.accent : nil))
        }
        .buttonStyle(MapButtonStyle(selected: selected, tint: iconTint))
        .accessibilityLabel(title)
    }

    private func dropPin(_ coordinate: Coordinate) {
        if searchShowingResults {
            searchShowingResults = false
            searchReset += 1
        }
        defer { pinHaptic += 1 }
        if tab == .wander, !AmbientGlue.isBusy(session), ambient.wanderMapTap(at: coordinate) == nil {
            if showsWanderStartZone, ambient.wanderEditMessage != nil { expandDetails() }
            return
        }
        pin = PlaceResult(name: "Dropped pin", subtitle: "", coordinate: coordinate)
        switch tab {
        case .teleport: expandDetails()
        case .route:
            if routeDraft.add(coordinate), routeDraft.waypoints.count >= 2, session.settings.realRoadsChoice == nil {
                expandDetails()
            }
        case .wander: break
        case .house: AmbientGlue.route(pin: coordinate, kind: .house, ambient: ambient, locked: AmbientGlue.isBusy(session))
        }
    }

    private func expandDetails() {
        if isCompact { movePanel(to: .medium) }
    }

    private func chooseFavorite(_ place: Place) {
        tab = .teleport
        selectPlace(PlaceResult(name: place.name, subtitle: "", coordinate: place.coordinate))
    }

    private func selectPlace(_ place: PlaceResult) {
        pin = place
        expandDetails()
        center(on: place.coordinate)
    }

    private var livePanelCoverage: CGFloat { measuredPanelCoverage ?? panelTarget }

    private var settledCoveredBottom: CGFloat { coverage(for: panelPosition) }

    private func center(on coordinate: Coordinate, distance: Double = 2_100) {
        currentSpotDeadline = nil
        launchCenterFinished = true
        var target = MKMapPoint(coordinate.mapCoordinate)
        // Account for coverage beyond the map's fixed bottom padding when centering explicitly.
        let extraCoverage = max(0, settledCoveredBottom - collapsedCoverage)
        if extraCoverage > 0, let mapScalePerCameraMeter {
            let meters = extraCoverage / 2 * mapScalePerCameraMeter * distance
            target.y += meters * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        }
        withAnimation(.easeInOut(duration: 0.3)) {
            camera = .camera(MapCamera(centerCoordinate: target.coordinate, distance: distance))
        }
    }

    private func configureDemo() async {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        // Hosted XCTest uses the simulated control but should start with an empty session.
        guard environment["PARROT_DEMO"] == "1", environment["XCTestConfigurationFilePath"] == nil,
              environment["PARROT_DEMO_SCREEN"] != nil || environment["PARROT_DEMO_TAB"] != nil else { return }
        func place(_ name: String, _ latitude: Double, _ longitude: Double) -> PlaceResult {
            PlaceResult(name: name, subtitle: "", coordinate: Coordinate(latitude: latitude, longitude: longitude))
        }
        let palace = place("Palace of Fine Arts", 37.8029, -122.4484)
        let presidio = place("Presidio Tunnel Tops", 37.8010, -122.4558)
        if let demoTab = environment["PARROT_DEMO_TAB"], ["park", "park-reject"].contains(demoTab) {
            await configureParkDemo(at: presidio.coordinate, reject: demoTab == "park-reject")
            return
        }
        let crissy = place("Crissy Field", 37.8062, -122.4660)
        let fort = place("Fort Point", 37.8106, -122.4769)
        ParrotLog.optional(.ui, "PhoneRootView.configureDemo", operation: { try places.addFavorite(name: palace.name, coordinate: palace.coordinate) })
        ParrotLog.optional(.ui, "PhoneRootView.configureDemo", operation: { try places.addFavorite(name: presidio.name, coordinate: presidio.coordinate) })
        ParrotLog.optional(.ui, "PhoneRootView.configureDemo", operation: { try places.recordTeleport(name: fort.name, coordinate: fort.coordinate) })
        ParrotLog.optional(.ui, "PhoneRootView.configureDemo", operation: { try places.recordTeleport(name: crissy.name, coordinate: crissy.coordinate) })
        await session.teleport(to: crissy.coordinate, name: crissy.name)
        pin = palace
        center(on: Coordinate(latitude: 37.7992, longitude: -122.4568), distance: 6_900)
        switch environment["PARROT_DEMO_SCREEN"] {
        case "medium": panelPosition = .medium
        case "large": panelPosition = .expanded
        case "settings":
            panelPosition = .medium
            Task { @MainActor in
                await ParrotLog.optionalAsync(.ui, "PhoneRootView.configureDemo", operation: { try await Task.sleep(for: .seconds(1)) })
                modal = .settings
            }
        default: break
        }
        // Select a tab or seed playback for debug screenshots.
        switch environment["PARROT_DEMO_TAB"] {
        case "playing":
            tab = .route
            session.settings.advancedControls = true
            session.settings.followRealRoads = false
            routeDraft.mode = .drive
            routeDraft.add(crissy.coordinate, name: crissy.name)
            routeDraft.add(palace.coordinate, name: palace.name)
            // Use a deterministic route for playback even if the draft replans after
            // the road preference changes or the simulator has no network.
            if let route = await ParrotLog.optionalAsync(.ui, "PhoneRootView.configureDemo", operation: {
                try await session.planRoute(mode: .drive, waypoints: [crissy.coordinate, palace.coordinate])
            }) {
                await session.start(route: route, settings: routeDraft.movement)
            }
        case "search":
            await ParrotLog.optionalAsync(.ui, "PhoneRootView.configureDemo", operation: { try await Task.sleep(for: .seconds(1)) })
            center(on: palace.coordinate)
        case "route":
            tab = .route
            routeDraft.add(crissy.coordinate)
            routeDraft.add(palace.coordinate)
        case "wander":
            tab = .wander
            _ = ambient.wanderClick(MapPin(coordinate: presidio.coordinate, name: presidio.name))
        case "house":
            tab = .house
            ambient.clearHouse()
            for (dLat, dLon) in [(0.0, 0.0), (0.0003, 0.0), (0.0003, 0.0004), (0.0, 0.0004)] {
                ambient.houseClick(MapPin(coordinate: Coordinate(latitude: 37.8045 + dLat, longitude: -122.4600 + dLon),
                                          name: "Corner"))
            }
        default: break
        }
        #endif
    }
    #if DEBUG
    private func configureParkDemo(at origin: Coordinate, reject: Bool) async {
        tab = .wander
        panelPosition = .medium
        ambient.clearWander()
        ambient.wanderStyle = .park
        ambient.wanderMode = .walk
        ambient.resetWanderTool()
        pin = nil
        center(on: origin, distance: 620)

        let mapOrigin = MKMapPoint(origin.mapCoordinate)
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(origin.latitude)
        func draw(_ points: [(Double, Double)], finish: Bool = true) {
            for (east, north) in points {
                let point = MKMapPoint(x: mapOrigin.x + east * pointsPerMeter, y: mapOrigin.y - north * pointsPerMeter)
                let coordinate = Coordinate(latitude: point.coordinate.latitude, longitude: point.coordinate.longitude)
                ambient.wanderClick(MapPin(coordinate: coordinate, name: "Dropped pin"))
            }
            if finish { ambient.finishParkPath() }
        }

        draw([(-110, 0), (110, 0), (145, 38), (145, 88)])
        if reject {
            let rise = 65 * tan(25 * Double.pi / 180)
            draw([(-65, -rise), (65, rise)], finish: false)
        } else {
            draw([(-65, -60.62), (5, 60.62), (45, 85)])
            draw([(100, -90), (65, -65), (65, -6)])
        }
        draftWander = ambient.wanderArea
        if !reject { await AmbientGlue.start(.wander, ambient: ambient, session: session) }
    }
    #endif

}

private struct PhoneTabBar: View {
    private static let itemHeight: CGFloat = 48
    private static let padding: CGFloat = 5
    static let collapsedHeight: CGFloat = 50
    static let edgeGap: CGFloat = 16
    static func height(at mix: CGFloat) -> CGFloat {
        collapsedHeight + (itemHeight + 2 * padding - collapsedHeight) * mix
    }

    @Binding var tab: PhoneTab
    let selection: Namespace.ID
    let glassOpacity: Double
    let mix: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 3) {
            ForEach(PhoneTab.allCases, id: \.self) { item in
                Button {
                    guard tab != item else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)) {
                        tab = item
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.system(size: 17, weight: .semibold))
                        Text(item.rawValue).font(.caption2.weight(.semibold))
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .scaleEffect(0.865)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.collapsedHeight - 2 * Self.padding)
                    .foregroundStyle(tab == item ? ParrotPalette.accent : Color.primary)
                    .matchedGeometryEffect(id: item, in: selection)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.rawValue)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
        .background {
            Capsule()
                .fill(Color.gray.opacity(0.23))
                .matchedGeometryEffect(id: tab, in: selection, isSource: false)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .padding(Self.padding)
        .background {
            Group {
                if #available(iOS 26, *) {
                    Capsule()
                        .fill(.clear)
                        .glassEffect(.regular, in: Capsule())
                        .overlay { Capsule().fill(Color.white.opacity(0.05 * (1 - mix))) }
                } else {
                    Capsule().fill(.regularMaterial)
                }
            }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .opacity(glassOpacity)
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.10 * glassOpacity), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Location mode")
    }
}

extension View {
    func phonePlaybackListRow() -> some View {
        // Clear the inset-grouped section's rounded top corners while preserving leading alignment.
        padding(.top, 16)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    func phoneTabBarScrollClearance() -> some View {
        modifier(PhoneTabBarScrollClearance())
    }
}

private struct PhoneTabBarClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private extension EnvironmentValues {
    var phoneTabBarClearance: CGFloat? {
        get { self[PhoneTabBarClearanceKey.self] }
        set { self[PhoneTabBarClearanceKey.self] = newValue }
    }
}

private struct PhoneTabBarScrollClearance: ViewModifier {
    @Environment(\.phoneTabBarClearance) private var clearance

    func body(content: Content) -> some View {
        Group {
            if #available(iOS 26, *) {
                content.scrollEdgeEffectStyle(.soft, for: .bottom)
            } else {
                content
            }
        }
        .contentMargins(.bottom, clearance ?? PhoneTabBar.height(at: 1) + PhoneTabBar.edgeGap, for: .scrollContent)
    }
}

struct PhoneMapControlAppearance: ViewModifier {
    var fill: Color? = nil

    func body(content: Content) -> some View {
        content
            .font(.system(size: 19, weight: .semibold))
            .frame(width: 46, height: 46)
            .background {
                if let fill {
                    Circle().fill(fill)
                } else {
                    Circle().fill(.regularMaterial)
                }
            }
            .overlay { Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1) }
            .shadow(color: .black.opacity(0.13), radius: 6, y: 2)
            .contentShape(Circle())
    }
}

struct ParrotPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .padding(.horizontal, iconOnly ? 0 : 16)
            .padding(.vertical, 8)
            .frame(minWidth: iconOnly ? 50 : nil, minHeight: 50)
            .background(isEnabled ? ParrotPalette.accent : Color.primary.opacity(0.08), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed && isEnabled ? 0.85 : 1)
    }
}

private struct MapButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var selected = false
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? (selected ? Color.white : tint ?? ParrotPalette.accent) : Color.secondary)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private struct GoHomeConfirmation: View {
    let session: PhoneSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Drive home?")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if session.goHomePhase == .planning {
                    ProgressView("Planning the drive…")
                } else if session.pendingRoute != nil {
                    if session.goHomeIsSavedHome {
                        Text("Home is \(session.homeDistanceText) away. Estimated time \(session.homeETAText).")
                    } else {
                        Text("Parrot will drive back to where you started, \(session.homeDistanceText) away. Estimated time \(session.homeETAText).")
                    }
                    if let note = session.homePlanNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                Button { Task { await session.confirmGoHome() } } label: {
                    Text(session.goHomeIsSavedHome ? "Drive to Home and stay there" : "Drive home")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ParrotPrimaryButtonStyle())
                .disabled(session.goHomePhase != .confirming)
                Button(role: .destructive) { Task { await session.restore() } } label: {
                    Text("Restore now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { session.cancelGoHomeDialog() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
            .padding(24)
        }
    }
}

extension Color {
    static var phoneSheetCard: Color {
        Color(uiColor: .secondarySystemGroupedBackground).opacity(0.38)
    }
}

/// Drive panel geometry from the interpolated value without animating child layout again.
private struct PanelMotion<Content: View>: View, Animatable {
    nonisolated var animatableData: CGFloat
    let content: (CGFloat) -> Content

    init(coverageOffset: CGFloat, @ViewBuilder content: @escaping (CGFloat) -> Content) {
        animatableData = coverageOffset
        self.content = content
    }

    var body: some View {
        content(animatableData)
            .transaction(value: animatableData) { $0.animation = nil }
    }
}

private struct PanelPanGesture: ViewModifier {
    let isExpanded: Bool
    let grabberHeight: CGFloat
    let move: (CGFloat) -> Void
    let end: (CGFloat?) -> Void

    func body(content: Content) -> some View {
        content.background {
            PanelPanSurface(configuration: self)
                .allowsHitTesting(false)
        }
    }
}

/// A window pan scoped to the panel body cooperates with its scroll views.
private struct PanelPanSurface: UIViewRepresentable {
    let configuration: PanelPanGesture

    func makeCoordinator() -> PanelPanCoordinator { PanelPanCoordinator() }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.coordinator = context.coordinator
        context.coordinator.marker = marker
        return marker
    }

    func updateUIView(_ view: Marker, context: Context) {
        context.coordinator.configuration = configuration
    }

    static func dismantleUIView(_ view: Marker, coordinator: PanelPanCoordinator) {
        coordinator.pan.view?.removeGestureRecognizer(coordinator.pan)
        coordinator.reset()
    }

    final class Marker: UIView {
        weak var coordinator: PanelPanCoordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let coordinator else { return }
            let pan = coordinator.pan
            guard pan.view !== window else { return }
            pan.view?.removeGestureRecognizer(pan)
            coordinator.reset()
            window?.addGestureRecognizer(pan)
        }
    }
}

@MainActor
private final class PanelPanCoordinator: NSObject, UIGestureRecognizerDelegate {
    var configuration: PanelPanGesture?
    weak var marker: UIView?
    private weak var scroll: UIScrollView?
    private var takeover: CGFloat?
    private var scrollWasBouncing: Bool?

    lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        return pan
    }()

    @objc func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let configuration else { return }
        let translation = pan.translation(in: pan.view?.window).y
        let velocity = pan.velocity(in: pan.view?.window).y
        switch pan.state {
        case .began, .changed:
            if takeover == nil {
                if let scroll {
                    let top = -scroll.adjustedContentInset.top
                    guard scroll.contentOffset.y <= top + 0.5, velocity > 0 || !configuration.isExpanded else { return }
                    // Start at the handoff point if this pan first scrolled the list.
                    takeover = pan.state == .began ? 0 : translation
                    scrollWasBouncing = scroll.bounces
                    scroll.bounces = false
                } else {
                    takeover = 0
                }
            }
            if let start = takeover {
                if let scroll { scroll.contentOffset.y = -scroll.adjustedContentInset.top }
                configuration.move(translation - start)
            }
        case .ended, .cancelled, .failed:
            if let start = takeover {
                let projected = translation - start + velocity * 0.20
                configuration.end(pan.state == .ended ? projected : nil)
            }
            reset()
        default: break
        }
    }

    func reset() {
        if let scroll, let scrollWasBouncing { scroll.bounces = scrollWasBouncing }
        scroll = nil
        takeover = nil
        scrollWasBouncing = nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let marker, let configuration,
              marker.window?.rootViewController?.presentedViewController == nil else { return false }
        let point = touch.location(in: marker)
        guard marker.bounds.contains(point),
              point.y >= marker.bounds.minY + configuration.grabberHeight else { return false }
        // A second finger must never reset the scroll handoff for the active pan.
        guard gestureRecognizer.state == .possible else { return false }
        reset()
        var view = touch.view
        while let current = view {
            if let candidate = current as? UIScrollView {
                scroll = candidate
                break
            }
            view = current.superview
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let recognizer = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = recognizer.velocity(in: recognizer.view?.window)
        return abs(velocity.y) > abs(velocity.x)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === scroll?.panGestureRecognizer
    }
}
