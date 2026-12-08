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

    private static let grabberClearance: CGFloat = 20
    private static let playbackSpacing: CGFloat = 12
    private static let estimatedPlaybackHeaderHeight: CGFloat = 50
    private static let mapAttributionClearance: CGFloat = 28
    private static let expandedMapClearance: CGFloat = 110
    private static let initialCenter = Coordinate(latitude: 37.3349, longitude: -122.0090)

    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: ContinuousClock.Instant?
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("joystickVisible") private var joystickVisible = false
    @AppStorage("joystickExpanded") private var joystickExpanded = false
    @AppStorage("joystickTurbo") private var joystickTurbo = false
    @Namespace private var tabSelection
    @State private var tab = PhoneTab.teleport
    @State private var sheetSize = SheetSize.collapsed
    @State private var measuredCollapsedHeight: CGFloat?
    @State private var measuredPlaybackHeaderHeight: CGFloat?
    @State private var calibratedPlaybackHeight: CGFloat?
    @State private var playbackCalibration: PlaybackGapCalibration?
    @State private var calibratedIdleHeight: CGFloat?
    @State private var idleCalibration: IdleGapCalibration?
    @State private var idleDragMonitor = PlaybackDragMonitor.Attachment()
    @State private var playbackDragMonitor = PlaybackDragMonitor.Attachment()
    @State private var attributionCoverage: CGFloat?
    @State private var measuredSheetHeight: CGFloat?
    @State private var routePlaybackButtonsFrame: CGRect?
    @State private var routeListFrame: CGRect?
    @State private var tabBarTop: CGFloat?
    @State private var showsSheetDetails = false
    @State private var showsCompactPlayback = true
    @State private var mapHeight: CGFloat = 800
    @State private var mapWidth: CGFloat = 0
    @State private var mapScalePerCameraMeter: Double?
    @State private var mapCameraDistance: Double?
    @State private var lastRealFix: RestoreMapCenter.Fix?
    @State private var currentSpotDeadline: ContinuousClock.Instant?
    @State private var restoreCenter: RestoreMapCenter?
    @State private var restoreCommandPending = false
    @State private var restoreFallback: (restoredAt: Date, coordinate: Coordinate?)?
    @State private var rootInsets = EdgeInsets()
    @State private var searchShowingResults = false
    @State private var searchReset = 0
    @State private var panelPresented = false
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
    @State private var ambient = AmbientModel()
    @State private var routeDraft: PhoneRouteDraft

    private enum SheetSize {
        case collapsed, medium, expanded
    }

    private enum Modal: String, Identifiable {
        case settings, setup, goHome, routeHome
        var id: Self { self }
    }

    init(session: PhoneSession, search: any PlaceSearching) {
        self.session = session
        self.search = search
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
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1" {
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
                    catch { return }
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
    private var house: HouseArea? {
        if case let .house(area)? = session.playingAmbient { return area }
        return tab == .house ? draftHouse : nil
    }
    private var collapsedTopPadding: CGFloat {
        Self.grabberClearance + (session.hasPlayback ? Self.playbackSpacing : PhoneTabBar.edgeGap)
    }
    private var collapsedContentHeight: CGFloat {
        let baseHeight = collapsedTopPadding + PhoneTabBar.bottomClearance
        if session.hasPlayback {
            let headerHeight = measuredPlaybackHeaderHeight ?? Self.estimatedPlaybackHeaderHeight
            return baseHeight + headerHeight + Self.playbackSpacing
        }
        return measuredCollapsedHeight ?? baseHeight
    }
    private static let debugCollapsedAdjust: CGFloat = {
        #if DEBUG
        guard let rawValue = ProcessInfo.processInfo.environment["PARROT_DEBUG_COLLAPSED_ADJUST"],
              let points = Double(rawValue), points.isFinite else { return 0 }
        return CGFloat(points)
        #else
        return 0
        #endif
    }()

    private var smallHeight: CGFloat {
        if session.hasPlayback, let calibratedPlaybackHeight { return calibratedPlaybackHeight }
        if !session.hasPlayback, let calibratedIdleHeight { return calibratedIdleHeight }
        // Idle starts from the measured content height; the idle self-calibration refines it.
        let height = collapsedContentHeight - rootInsets.bottom
        return max(1, height + Self.debugCollapsedAdjust)
    }
    private var small: PresentationDetent { .height(smallHeight) }
    private var mediumHeight: CGFloat {
        max(smallHeight + 1, (mapHeight / 2).rounded() - rootInsets.bottom)
    }
    private var expandedHeight: CGFloat {
        max(mediumHeight + 1, mapHeight - rootInsets.top - rootInsets.bottom - Self.expandedMapClearance)
    }
    private var expanded: PresentationDetent { .height(expandedHeight) }
    private nonisolated static func detailOpacity(height: CGFloat, collapsed: CGFloat, medium: CGFloat) -> Double {
        let travel = max(1, 0.35 * (medium - collapsed))
        let progress = Double(min(1, max(0, (height - collapsed) / travel)))
        return progress * progress * (3 - 2 * progress)
    }

    private nonisolated static func compactPlaybackOpacity(height: CGFloat, collapsed: CGFloat, medium: CGFloat) -> Double {
        let fadeStart = collapsed + 4
        let progress = Double(max(0, (height - fadeStart) / max(1, medium - fadeStart)))
        return max(0, 1 - 2 * progress)
    }

    private var selectedDetent: Binding<PresentationDetent> {
        Binding {
            switch sheetSize {
            case .collapsed: small
            case .medium: .medium
            case .expanded: expanded
            }
        } set: { detent in
            switch detent {
            case small: sheetSize = .collapsed
            case .medium: sheetSize = .medium
            case expanded: sheetSize = .expanded
            default: break
            }
        }
    }
    private var isCompact: Bool { sheetSize == .collapsed }

    private var joystickInputActive: Bool {
        joystickRendered && modal == nil && scenePhase != .background
    }

    private var joystickCoveredBottom: CGFloat {
        guard panelPresented else { return 0 }
        let coverage = max(liveCoveredBottom, measuredSheetHeight ?? settledCoveredBottom)
        return sheetSize == .expanded ? max(coverage, settledCoveredBottom) : coverage
    }

    // Includes the top padding for the controls: each 46 pt button gets 8 pt of spacing.
    private var verticalControlsHeight: CGFloat { pin == nil ? 324 : 378 }

    private var usesHorizontalMapControls: Bool {
        sheetSize == .expanded || (pin != nil &&
            mapHeight - rootInsets.top - max(joystickCoveredBottom, settledCoveredBottom) < verticalControlsHeight + 6)
    }

    private var joystickExposedHeight: CGFloat {
        let topClearance: CGFloat = usesHorizontalMapControls ? 58 : 0
        return mapHeight - rootInsets.top - joystickCoveredBottom - topClearance
    }

    private var joystickBottomMargin: CGFloat { joystickExposedHeight >= 128 ? 14 : 6 }

    private var joystickBottomClearance: CGFloat {
        let sheetClearance = max(rootInsets.bottom, joystickCoveredBottom) + joystickBottomMargin
        // MapKit follows live coverage up to medium. Above medium the sheet can already clear the logo.
        let attributionClearance = max(rootInsets.bottom, liveCoveredBottom) + Self.mapAttributionClearance
        return max(sheetClearance, attributionClearance)
    }

    private var joystickSizing: FloatingJoystick.Sizing? {
        guard joystickVisible else { return nil }
        let availableHeight = joystickExposedHeight + joystickCoveredBottom - joystickBottomClearance
        // Leave room beside the map controls when the pad reaches their vertical span.
        let desiredDiameter = joystickExpanded ? FloatingJoystick.expandedDiameter : FloatingJoystick.regularDiameter
        let desiredHeight = desiredDiameter + 16
        let trailingMargin: CGFloat = !usesHorizontalMapControls
            && availableHeight - desiredHeight < verticalControlsHeight ? 70 : 16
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

    private var map: some View {
        ZStack {
            PhoneMap(camera: $camera, pin: pin, route: route, wander: wander, house: house,
                     favorites: places.favorites, current: isAwaitingRestoreLocation ? nil : session.current,
                     confirmed: session.isConnected && !session.isLocationUncertain, session: session,
                     onDrop: dropPin, onFavorite: chooseFavorite, onLaunchLocation: receivedLaunchLocation,
                     onRealLocation: receivedRealLocation,
                     isAwaitingRestoreLocation: isAwaitingRestoreLocation, restoreFallback: restoreFallback,
                     coveredBottom: liveCoveredBottom)
                .onMapCameraChange { context in
                    guard mapWidth > 0, context.camera.distance > 0, context.rect.width > 0 else { return }
                    mapCameraDistance = context.camera.distance
                    let metersPerMapPoint = MKMetersPerMapPointAtLatitude(context.camera.centerCoordinate.latitude)
                    mapScalePerCameraMeter = context.rect.width * metersPerMapPoint / (mapWidth * context.camera.distance)
                }
                .ignoresSafeArea()
                .onGeometryChange(for: CGSize.self) { geometry in
                    CGSize(width: geometry.size.width.rounded(), height: geometry.size.height.rounded())
                } action: { size in
                    mapWidth = size.width
                    mapHeight = size.height
                }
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
                catch { return }
                launchCenterFinished = true
            }
    }

    var body: some View {
        launchMap
            .task(id: restoreCenter) { [request = restoreCenter] in
                guard let request else { return }
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard restoreCenter == request else { return }
                finishRestoreCenter(request, at: request.target(fix: lastRealFix, timedOut: true), timedOut: true)
            }
            .overlay(alignment: .bottomLeading) { joystickOverlay }
            .overlay(alignment: .topTrailing) {
                mapControls.padding(.top, 8).padding(.trailing, usesHorizontalMapControls ? 8 : 16)
            }
            .sensoryFeedback(.impact, trigger: pinHaptic)
            .sheet(isPresented: $panelPresented) {
                sheetWithBackground
                    .presentationDetents([small, .medium, expanded], selection: selectedDetent)
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .presentationBackgroundInteraction(.enabled(upThrough: expanded))
                    .interactiveDismissDisabled()
                    // Presented from inside the always-open panel: a cover on the root would be blocked by it.
                    .overlay(alignment: .top) { installerPairingConfirmation }
                    .showsTutorialOnFirstLaunch { tutorialPresentation = $0 }
                    .alert("The Mac sent a new pairing file. Use it?", isPresented: installerPairingPrompt) {
                        Button("Use") { pairingStore.resolveInstallerPairing(use: true) }
                        Button("Keep current", role: .cancel) { pairingStore.resolveInstallerPairing(use: false) }
                    }
                    .sheet(item: $modal, onDismiss: session.cancelGoHomeDialog) { modal in
                        switch modal {
                        case .settings: SettingsView(model: session, settings: session.settings)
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
            .onChange(of: joystickTurbo, initial: true) { _, enabled in
                session.joystickTurbo = enabled
            }
            .onChange(of: joystickInputActive, initial: true) { _, active in
                session.setJoystickActive(active)
            }
            .onDisappear { session.setJoystickActive(false) }
            .onChange(of: scenePhase, initial: true) { _, phase in
                ParrotLog.write(.ui, "Scene phase: \(phase)")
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
            .onChange(of: isCompact) { _, compact in
                if !compact {
                    playbackCalibration?.settled = false
                    idleCalibration?.settled = false
                }
            }
            .onChange(of: session.hasPlayback) { _, playing in
                if !playing {
                    library.reportLoad(nil)
                    calibratedPlaybackHeight = nil
                    playbackCalibration = nil
                }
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
                panelPresented = true
            }
            // Observe the root proposal outside the map's coverage padding.
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets in
                rootInsets = insets
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    @ViewBuilder private var sheetWithBackground: some View {
        if #available(iOS 26, *) {
            // The default sheet turns opaque at full height.
            sheet.presentationBackground {
                Color.clear
                    .glassEffect(.regular, in: Rectangle())
                    .opacity(0.83)
                    .ignoresSafeArea()
            }
        } else {
            sheet.presentationBackground(.thinMaterial)
        }
    }

    private var sheet: some View {
        // This layout includes the bottom safe area outside the detent height.
        let collapsedDetent = smallHeight
        let collapsed = collapsedDetent + rootInsets.bottom
        let medium = attributionLimit
        let settled = settledCoveredBottom
        let tracksJoystick = joystickVisible
        let rootWidth = mapWidth
        let playbackHeaderHeight = measuredPlaybackHeaderHeight
        let bottomInset = rootInsets.bottom
        let sheetSpace = "PhoneRootView.sheet"

        return Color.clear
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 16)
                        .padding(.top, 22)
                        .padding(.bottom, 12)

                    PlaceSearchPanel(search: search, prompt: searchPrompt, onChoose: chooseSearchResult,
                                     currentLocation: currentLocationSource, home: homeRowSource, onFocus: expandDetails, isCompact: isCompact,
                                     showsSheetDetails: showsSheetDetails, isShowingResults: $searchShowingResults)
                        .id("\(tab.rawValue)-\(searchReset)")
                        .padding(.bottom, searchShowingResults ? 0 : 14)

                    if !searchShowingResults { tabContent }
                }
                .allowsHitTesting(showsSheetDetails)
                .accessibilityHidden(!showsSheetDetails)
            }
            .visualEffect { content, geometry in
                content.opacity(Self.detailOpacity(height: geometry.size.height, collapsed: collapsed, medium: medium))
            }
            .clipped()
            .overlay(alignment: .bottom) {
                VStack(spacing: Self.playbackSpacing) {
                    if session.hasPlayback {
                        statusHeader(showsPlaybackButtons: true, measuresPlaybackButtons: isCompact)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                measuredPlaybackHeaderHeight = PlaybackGapSample.quarterPoint(height)
                            }
                            .padding(.horizontal, PhoneTabBar.edgeGap)
                            .visualEffect { content, geometry in
                                let height = geometry.bounds(of: .named(sheetSpace))?.height ?? collapsed
                                return content.opacity(Self.compactPlaybackOpacity(height: height, collapsed: collapsed, medium: medium))
                            }
                            .allowsHitTesting(showsCompactPlayback)
                            .accessibilityHidden(!showsCompactPlayback)
                    }

                    PhoneTabBar(tab: $tab, selection: tabSelection)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
                            tabBarTop = top
                        }
                        .anchorPreference(key: PlaybackGapAnchors.self, value: .bounds) { bounds in
                            PlaybackGapAnchors(capsule: bounds)
                        }
                        .padding([.horizontal, .bottom], PhoneTabBar.edgeGap)
                        .background {
                            if #unavailable(iOS 26) {
                                let background = Color(uiColor: .systemGroupedBackground).opacity(0.83)
                                LinearGradient(stops: [
                                    .init(color: background.opacity(0), location: 0),
                                    .init(color: background, location: 0.25),
                                    .init(color: background, location: 1)
                                ], startPoint: .top, endPoint: .bottom)
                                .visualEffect { content, geometry in
                                    let height = geometry.bounds(of: .named(sheetSpace))?.height ?? collapsed
                                    return content.opacity(Self.detailOpacity(height: height, collapsed: collapsed, medium: medium))
                                }
                                .allowsHitTesting(false)
                            }
                        }
                }
                .padding(.top, collapsedTopPadding)
                .fixedSize(horizontal: false, vertical: true)
                // The fixed-size stack measures its content independently of the current detent.
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                    if !session.hasPlayback { measuredCollapsedHeight = height }
                }
            }
            .overlayPreferenceValue(PlaybackGapAnchors.self) { anchors in
                if isCompact, session.hasPlayback, let buttons = anchors.buttons, let capsule = anchors.capsule {
                    GeometryReader { geometry in
                        let buttonFrame = geometry[buttons]
                        let capsuleFrame = geometry[capsule]
                        let sample = PlaybackGapSample(
                            top: buttonFrame.minY,
                            mid: capsuleFrame.minY - buttonFrame.maxY,
                            detent: collapsedDetent,
                            presentedHeight: geometry.size.height,
                            context: .init(width: rootWidth,
                                           inset: bottomInset,
                                           headerHeight: playbackHeaderHeight,
                                           buttonHeight: PlaybackGapSample.quarterPoint(buttonFrame.height))
                        )
                        Color.clear
                            .background { PlaybackDragMonitor(attachment: playbackDragMonitor) }
                            .onChange(of: sample.context, initial: true) { _, context in
                                if playbackCalibration?.context != context {
                                    playbackCalibration = PlaybackGapCalibration(context: context)
                                }
                            }
                            .task(id: sample) {
                                // Wait for stable geometry and let a held pan finish, even
                                // when its release leaves the geometry at the same height.
                                repeat {
                                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                                    guard !Task.isCancelled else { return }
                                } while playbackDragMonitor.isDragging
                                settlePlaybackGap(sample)
                            }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlayPreferenceValue(PlaybackGapAnchors.self) { anchors in
                if isCompact, !session.hasPlayback, let capsule = anchors.capsule {
                    GeometryReader { geometry in
                        let capsuleFrame = geometry[capsule]
                        let sample = IdleGapSample(
                            top: capsuleFrame.minY,
                            bottom: geometry.size.height - capsuleFrame.maxY,
                            detent: collapsedDetent,
                            presentedHeight: geometry.size.height,
                            context: .init(width: rootWidth, inset: bottomInset,
                                           contentHeight: measuredCollapsedHeight)
                        )
                        Color.clear
                            .background { PlaybackDragMonitor(attachment: idleDragMonitor) }
                            .onChange(of: sample.context, initial: true) { _, context in
                                if idleCalibration?.context != context {
                                    idleCalibration = IdleGapCalibration(context: context)
                                }
                            }
                            .task(id: sample) {
                                repeat {
                                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                                    guard !Task.isCancelled else { return }
                                } while idleDragMonitor.isDragging
                                settleIdleGap(sample)
                            }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .coordinateSpace(.named(sheetSpace))
            .onGeometryChange(for: Bool.self) { geometry in
                Self.detailOpacity(height: geometry.size.height, collapsed: collapsed, medium: medium) > 0.01
            } action: { visible in
                showsSheetDetails = visible
            }
            .onGeometryChange(for: Bool.self) { geometry in
                Self.compactPlaybackOpacity(height: geometry.size.height, collapsed: collapsed, medium: medium) > 0
            } action: { visible in
                showsCompactPlayback = visible
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                // Anchor the steps at the collapsed detent and snap to the cap near medium.
                let step: CGFloat = 8
                let height = geometry.size.height
                if height >= medium - step / 2 && height > collapsed { return medium }
                let steps = (max(0, height - collapsed) / step).rounded()
                return min(collapsed + steps * step, medium)
            } action: { coverage in
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    attributionCoverage = coverage
                }
            }
            .onGeometryChange(for: CGFloat?.self) { geometry in
                guard tracksJoystick else { return nil }
                // Anchor the steps at the selected detent for exact placement when it settles.
                let step: CGFloat = 8
                let steps = ((geometry.size.height - settled) / step).rounded()
                return settled + steps * step
            } action: { height in
                if measuredSheetHeight != height { measuredSheetHeight = height }
            }
            .ignoresSafeArea(.container, edges: .bottom)
    }

    private func settleIdleGap(_ sample: IdleGapSample) {
        guard isCompact, !session.hasPlayback, sample.detent == smallHeight,
              sample.context.width > 0,
              CollapsedPlaybackDetent.acceptsIdleSample(
                  requestedHeight: sample.detent,
                  inset: sample.context.inset,
                  presentedHeight: sample.presentedHeight,
                  top: sample.top, bottom: sample.bottom,
                  isDragging: idleDragMonitor.isDragging
              ) else { return }
        var calibration = IdleGapCalibration(context: sample.context)
        if let previous = idleCalibration, previous.context == sample.context {
            calibration = previous
        }
        guard !calibration.settled else { return }

        // The stack is bottom-aligned, so the detent changes only the top gap.
        if calibration.corrections < 2,
           let height = CollapsedPlaybackDetent.idleCorrection(
               detent: sample.detent, top: sample.top, bottom: sample.bottom, adjustment: Self.debugCollapsedAdjust
           ) {
            calibration.corrections += 1
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                idleCalibration = calibration
                calibratedIdleHeight = height
            }
            return
        }

        calibration.settled = true
        idleCalibration = calibration
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1" {
            print(String(format: "PARROT_GAP state=idle top=%.2f bottom=%.2f detent=%.2f inset=%.2f",
                         Double(sample.top), Double(sample.bottom), Double(sample.detent), Double(sample.context.inset)))
        }
        #endif
    }

    private func settlePlaybackGap(_ sample: PlaybackGapSample) {
        guard isCompact, session.hasPlayback, sample.detent == smallHeight,
              sample.context.width > 0,
              CollapsedPlaybackDetent.acceptsSample(
                  requestedHeight: sample.detent + sample.context.inset,
                  presentedHeight: sample.presentedHeight,
                  top: sample.top, mid: sample.mid,
                  isDragging: playbackDragMonitor.isDragging
              ) else { return }
        var calibration = PlaybackGapCalibration(context: sample.context)
        if let previous = playbackCalibration, previous.context == sample.context {
            calibration = previous
        }
        guard !calibration.settled else { return }

        // The stack is bottom-aligned and fixed-height, so the detent changes only the top gap.
        // Bound corrections even if the system clamps or rounds the requested detent.
        if calibration.corrections < 2,
           let height = CollapsedPlaybackDetent.correction(
               detent: sample.detent, top: sample.top, mid: sample.mid, adjustment: Self.debugCollapsedAdjust
           ) {
            calibration.corrections += 1
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                playbackCalibration = calibration
                calibratedPlaybackHeight = height
            }
            return
        }

        calibration.settled = true
        playbackCalibration = calibration
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1" {
            print(String(format: "PARROT_GAP state=playback top=%.2f mid=%.2f detent=%.2f inset=%.2f",
                         Double(sample.top), Double(sample.mid), Double(sample.detent), Double(sample.context.inset)))
        }
        #endif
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
        let hasSeen = UserDefaults.standard.bool(forKey: TutorialPolicy.seenKey)
        let tutorialShowing = TutorialPolicy.shouldAutoShow(hasSeen: hasSeen, environment: ProcessInfo.processInfo.environment)
        let session = session
        return CurrentLocationSource(isFaking: session.isFaking, simulated: session.current,
                                     isUpdating: session.isRestoring || session.isSubmittingLocation
                                         || session.teleportDestination != nil,
                                     isUncertain: session.isLocationUncertain,
                                     canReadReal: session.showsRealLocation && !tutorialShowing && scenePhase == .active,
                                     readReal: { await session.startSpots.freshLocation() })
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

    private func statusHeader(showsPlaybackButtons: Bool, measuresPlaybackButtons: Bool = false) -> some View {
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
                playbackButtons.anchorPreference(key: PlaybackGapAnchors.self, value: .bounds) { bounds in
                    PlaybackGapAnchors(buttons: measuresPlaybackButtons ? bounds : nil)
                }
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
        let layout = usesHorizontalMapControls
            ? AnyLayout(HStackLayout(spacing: pin == nil ? 6 : 4))
            : AnyLayout(VStackLayout(spacing: 8))
        return layout {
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
            connectionStatus
            if pin != nil {
                roundButton("Remove dropped pin", icon: "xmark", iconTint: ParrotPalette.parrotOrange) {
                    clearPin()
                }
                .transition(.scale(scale: 0.75).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: pin != nil)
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
        lastRealFix = .init(coordinate: coordinate, timestamp: location.timestamp, restoredAt: restoredAt)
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
        pin = PlaceResult(name: "Dropped pin", subtitle: "", coordinate: coordinate)
        switch tab {
        case .teleport: expandDetails()
        case .route:
            if routeDraft.add(coordinate), routeDraft.waypoints.count >= 2, session.settings.realRoadsChoice == nil {
                expandDetails()
            }
        case .wander: AmbientGlue.route(pin: coordinate, kind: .wander, ambient: ambient, locked: AmbientGlue.isBusy(session))
        case .house: AmbientGlue.route(pin: coordinate, kind: .house, ambient: ambient, locked: AmbientGlue.isBusy(session))
        }
        pinHaptic += 1
    }

    private func expandDetails() {
        if isCompact { sheetSize = .medium }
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

    private var attributionLimit: CGFloat { mediumHeight + rootInsets.bottom }

    private var liveCoveredBottom: CGFloat {
        guard panelPresented else { return 0 }
        return min(attributionCoverage ?? settledCoveredBottom, attributionLimit)
    }

    private var settledCoveredBottom: CGFloat {
        guard panelPresented else { return 0 }
        if isCompact { return smallHeight + rootInsets.bottom }
        // SwiftUI adds the bottom safe area outside the requested detent height.
        if sheetSize == .medium { return mediumHeight + rootInsets.bottom }
        return expandedHeight + rootInsets.bottom
    }

    private func center(on coordinate: Coordinate, distance: Double = 2_100) {
        currentSpotDeadline = nil
        launchCenterFinished = true
        var target = MKMapPoint(coordinate.mapCoordinate)
        // Above the attribution limit, move the search target to the center of the
        // visible map using the resting detent and the map's current projection scale.
        let extraCoverage = max(0, settledCoveredBottom - attributionLimit)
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
        let crissy = place("Crissy Field", 37.8062, -122.4660)
        let fort = place("Fort Point", 37.8106, -122.4769)
        try? places.addFavorite(name: palace.name, coordinate: palace.coordinate)
        try? places.addFavorite(name: presidio.name, coordinate: presidio.coordinate)
        try? places.recordTeleport(name: fort.name, coordinate: fort.coordinate)
        try? places.recordTeleport(name: crissy.name, coordinate: crissy.coordinate)
        await session.teleport(to: crissy.coordinate, name: crissy.name)
        pin = palace
        center(on: Coordinate(latitude: 37.7992, longitude: -122.4568), distance: 6_900)
        switch environment["PARROT_DEMO_SCREEN"] {
        case "medium": sheetSize = .medium
        case "large": sheetSize = .expanded
        case "settings":
            sheetSize = .medium
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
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
            if let route = try? await session.planRoute(
                mode: .drive, waypoints: [crissy.coordinate, palace.coordinate]
            ) {
                await session.start(route: route, settings: routeDraft.movement)
            }
        case "search":
            try? await Task.sleep(for: .seconds(1))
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
}

private struct PlaybackGapAnchors: PreferenceKey {
    var buttons: Anchor<CGRect>?
    var capsule: Anchor<CGRect>?

    static var defaultValue: Self { Self() }

    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.buttons = next.buttons ?? value.buttons
        value.capsule = next.capsule ?? value.capsule
    }
}

// Inspect UIKit's existing pans without adding a competing gesture to the sheet.
private struct PlaybackDragMonitor: UIViewRepresentable {
    let attachment: Attachment

    @MainActor
    final class Attachment {
        weak var view: UIView?

        var isDragging: Bool {
            guard let window = view?.window else { return true }
            // UIKit can attach the pan to the grabber or presentation
            // container, outside the SwiftUI content's own view hierarchy.
            return PlaybackDragMonitor.hasActivePan(in: window)
        }
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        attachment.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        attachment.view = view
    }

    private static func hasActivePan(in view: UIView) -> Bool {
        if view.gestureRecognizers?.contains(where: { gesture in
            gesture is UIPanGestureRecognizer && (gesture.state == .began || gesture.state == .changed)
        }) == true {
            return true
        }
        return view.subviews.contains(where: { hasActivePan(in: $0) })
    }
}

private struct PlaybackGapSample: Equatable {
    struct Context: Equatable {
        let width: CGFloat
        let inset: CGFloat
        let headerHeight: CGFloat?
        let buttonHeight: CGFloat
    }

    let top: CGFloat
    let mid: CGFloat
    let detent: CGFloat
    let presentedHeight: CGFloat
    let context: Context

    private var hasPlausibleGaps: Bool {
        CollapsedPlaybackDetent.hasPlausibleGaps(top: top, mid: mid)
    }

    // Quantize the gap measurements in the task identity while keeping the measured gaps for correction and logging.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.detent == rhs.detent
            && lhs.presentedHeight == rhs.presentedHeight
            && lhs.hasPlausibleGaps == rhs.hasPlausibleGaps
            && quarterPoint(lhs.top) == quarterPoint(rhs.top)
            && quarterPoint(lhs.mid) == quarterPoint(rhs.mid)
    }

    static func quarterPoint(_ points: CGFloat) -> CGFloat {
        (points * 4).rounded() / 4
    }
}

private struct IdleGapSample: Equatable {
    struct Context: Equatable {
        let width: CGFloat
        let inset: CGFloat
        let contentHeight: CGFloat?
    }

    let top: CGFloat
    let bottom: CGFloat
    let detent: CGFloat
    let presentedHeight: CGFloat
    let context: Context

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.detent == rhs.detent
            && lhs.presentedHeight == rhs.presentedHeight
            && PlaybackGapSample.quarterPoint(lhs.top) == PlaybackGapSample.quarterPoint(rhs.top)
            && PlaybackGapSample.quarterPoint(lhs.bottom) == PlaybackGapSample.quarterPoint(rhs.bottom)
    }
}

private struct IdleGapCalibration {
    let context: IdleGapSample.Context
    var corrections = 0
    var settled = false
}

private struct PlaybackGapCalibration {
    let context: PlaybackGapSample.Context
    var corrections = 0
    var settled = false
}

private struct PhoneTabBar: View {
    private static let itemHeight: CGFloat = 48
    private static let padding: CGFloat = 5
    static let edgeGap: CGFloat = 16
    static let bottomClearance = itemHeight + 2 * padding + edgeGap

    @Binding var tab: PhoneTab
    let selection: Namespace.ID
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
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.itemHeight)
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
                } else {
                    Capsule().fill(.regularMaterial)
                }
            }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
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
        tabBarScrollEdge
            .contentMargins(.bottom, PhoneTabBar.bottomClearance, for: .scrollContent)
    }

    @ViewBuilder private var tabBarScrollEdge: some View {
        if #available(iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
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
