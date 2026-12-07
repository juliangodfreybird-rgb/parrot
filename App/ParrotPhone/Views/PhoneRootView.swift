import MapKit
import ParrotCore
import SwiftUI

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

    private static let compactHeaderTopPadding: CGFloat = 18
    private static let compactHeaderHeight: CGFloat = 50
    private static let expandedMapClearance: CGFloat = 110
    private static let initialCenter = Coordinate(latitude: 37.3349, longitude: -122.0090)

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var accessibleHeaderHeight = 50.0
    @Namespace private var tabSelection
    @State private var tab = PhoneTab.teleport
    @State private var detent = PresentationDetent.height(
        Self.compactHeaderTopPadding + Self.compactHeaderHeight + PhoneTabBar.bottomClearance
    )
    @State private var mapHeight: CGFloat = 800
    @State private var mapInsets = EdgeInsets()
    @State private var searchShowingResults = false
    @State private var searchReset = 0
    @State private var panelPresented = false
    @State private var modal: Modal?
    @State private var camera = MapCameraPosition.region(
        MKCoordinateRegion(center: Self.initialCenter.mapCoordinate,
                           latitudinalMeters: 5_000, longitudinalMeters: 5_000)
    )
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

    private enum Modal: String, Identifiable {
        case settings, setup, goHome
        var id: Self { self }
    }

    init(session: PhoneSession, search: any PlaceSearching) {
        self.session = session
        self.search = search
        _routeDraft = State(initialValue: RouteTab.makeDraft(for: session))
        #if DEBUG
        if ProcessInfo.processInfo.environment["PARROT_DEMO"] == "1" {
            _places = State(initialValue: PlacesStore(file: URL.temporaryDirectory
                .appending(path: "ParrotDemo-\(UUID())", directoryHint: .isDirectory).appending(path: "places.json")))
            return
        }
        #endif
        _places = State(initialValue: PlacesStore())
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
    // SwiftUI adds the bottom safe area to the requested detent height.
    private var compactHeaderHeight: CGFloat {
        typeSize.isAccessibilitySize ? max(Self.compactHeaderHeight, accessibleHeaderHeight) : Self.compactHeaderHeight
    }
    private var compactCoverage: CGFloat {
        Self.compactHeaderTopPadding + compactHeaderHeight + PhoneTabBar.bottomClearance
    }
    private var smallHeight: CGFloat { compactCoverage - mapInsets.bottom }
    private var small: PresentationDetent { .height(smallHeight) }
    private var expandedHeight: CGFloat {
        max(smallHeight, mapHeight - mapInsets.top - mapInsets.bottom - Self.expandedMapClearance)
    }
    private var expanded: PresentationDetent { .height(expandedHeight) }
    private var isCompact: Bool { detent == small }

    private var showsJoystick: Bool {
        session.isFaking && !session.isLocationUncertain && isCompact
            && !session.hasPlayback && session.goHomePhase == .idle && modal == nil
    }

    private var map: some View {
        ZStack {
            PhoneMap(camera: $camera, pin: pin, route: route, wander: wander, house: house,
                     favorites: places.favorites, current: session.current,
                     confirmed: session.isConnected && !session.isLocationUncertain,
                     onDrop: dropPin, onFavorite: chooseFavorite, coveredBottom: coveredBottom)
                .ignoresSafeArea()
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { height in
                    if mapHeight != height { mapHeight = height }
                }
        }
        // Measure the container while only the map extends under the safe area.
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets in
            mapInsets = insets
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    var body: some View {
        map
            .overlay(alignment: .topTrailing) { mapControls.padding(.top, 8).padding(.trailing, 16) }
            .overlay(alignment: .bottomLeading) {
                if showsJoystick {
                    FloatingJoystick(session: session)
                        .padding(.leading, 16)
                        .padding(.bottom, smallHeight + 14)
                }
            }
            .sensoryFeedback(.impact, trigger: pinHaptic)
            .sheet(isPresented: $panelPresented) {
                sheetWithBackground
                    .presentationDetents([small, .medium, expanded], selection: $detent)
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
                    .presentationBackgroundInteraction(.enabled(upThrough: expanded))
                    .interactiveDismissDisabled()
                    .sheet(item: $modal, onDismiss: session.cancelGoHomeDialog) { modal in
                        switch modal {
                        case .settings: SettingsView(model: session, settings: session.settings)
                        case .setup: NavigationStack { SetupView(model: session, showsDone: true) }
                        case .goHome:
                            GoHomeConfirmation(session: session)
                                .presentationDetents([.medium, .large])
                        }
                    }
            }
            .onChange(of: showsJoystick, initial: true) { _, visible in
                session.setJoystickActive(visible && scenePhase != .background)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                ParrotLog.write(.ui, "Scene phase: \(phase)")
                session.setBackgrounded(phase == .background)
                session.setJoystickActive(showsJoystick && phase != .background)
            }
            .onChange(of: session.goHomePhase) { _, phase in
                if phase == .planning || phase == .confirming {
                    modal = .goHome
                } else if (phase == .idle || phase == .driving), modal == .goHome {
                    modal = nil
                }
            }
            .onChange(of: session.current) { _, coordinate in
                if let coordinate, session.goHomePhase == .driving || session.magnitude > 0 {
                    center(on: coordinate, distance: 1_500)
                }
            }
            // Watched here (not in RouteTab) so a change made from any tab re-plans the draft.
            .onChange(of: session.settings.realRoadsChoice) { _, _ in routeDraft.replan() }
            .onChange(of: session.hasPlayback) { _, playing in
                if !playing { library.reportLoad(nil) }
            }
            .onChange(of: small) { previous, current in
                if detent == previous { detent = current }
            }
            .onChange(of: expanded) { previous, current in
                if detent == previous { detent = current }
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
    }

    @ViewBuilder private var sheetWithBackground: some View {
        if #available(iOS 26, *) {
            // The default sheet turns opaque at full height.
            sheet.presentationBackground {
                Color.clear
                    .glassEffect(.regular, in: Rectangle())
                    .ignoresSafeArea()
            }
        } else {
            sheet.presentationBackground(.regularMaterial)
        }
    }

    private var sheet: some View {
        VStack(spacing: 0) {
            if isCompact {
                compactHeader
                    .padding(.horizontal, 16)
                    .padding(.top, Self.compactHeaderTopPadding)
                    .padding(.bottom, PhoneTabBar.bottomClearance)
            } else {
                header
                    .padding(.horizontal, 16)
                    .padding(.top, 22)
                    .padding(.bottom, 12)

                PlaceSearchPanel(search: search, prompt: searchPrompt, onChoose: chooseSearchResult,
                                 onFocus: expandDetails, isShowingResults: $searchShowingResults)
                    .id("\(tab.rawValue)-\(searchReset)")
                    .padding(.bottom, searchShowingResults ? 0 : 14)

                if !searchShowingResults { tabContent }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            PhoneTabBar(tab: $tab, selection: tabSelection)
                .padding([.horizontal, .bottom], PhoneTabBar.edgeGap)
                .background {
                    if #unavailable(iOS 26), !isCompact {
                        let background = Color(uiColor: .systemGroupedBackground)
                        LinearGradient(stops: [
                            .init(color: background.opacity(0), location: 0),
                            .init(color: background, location: 0.25),
                            .init(color: background, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                    }
                }
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private var compactHeader: some View {
        HStack(spacing: 8) {
            Text(session.isConnected ? activityDescription : "No iPhone connected")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(session.isConnected && !session.isLocationUncertain && !session.hasPlayback
                                 ? ParrotPalette.accent : Color.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if session.hasPlayback { playbackButtons }
        }
        .frame(height: compactHeaderHeight)
    }

    @ViewBuilder private var tabContent: some View {
        switch tab {
        case .teleport:
            TeleportTab(session: session, places: places, pin: pin,
                        showsDetails: true, onChoose: selectPlace)
        case .route:
            RouteTab(session: session, library: library, draft: routeDraft)
        case .wander:
            WanderTab(session: session, ambient: ambient, library: library, area: $draftWander)
        case .house:
            HouseTab(session: session, ambient: ambient, library: library, area: $draftHouse)
        }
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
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
                if session.hasPlayback { playbackButtons }
            }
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

    private var activityDescription: String {
        if session.isRestoring { return "Restoring real location…" }
        if let destination = session.teleportDestination { return "Moving to \(destination)…" }
        if session.goHomePhase == .driving { return "Driving home…" }
        if session.isLocationUncertain {
            return "This iPhone may still be using a simulated location"
        }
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
        let layout = detent == expanded
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            roundButton("Settings", icon: "gearshape") { modal = .settings }
            roundButton("Go home", icon: "house") { session.requestGoHome() }
                .disabled(!session.canGoHome)
            roundButton("Restore real location", icon: "arrow.uturn.backward") {
                Task { await session.restore() }
            }
            .disabled((!session.isFaking && !session.hasPlayback && !session.isLocationUncertain) || session.isRestoring)
            roundButton("Center on current spot", icon: "location") {
                center(on: session.current ?? pin?.coordinate ?? Self.initialCenter)
            }
            connectionStatus
        }
    }

    private func roundButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .modifier(PhoneMapControlAppearance())
        }
        .buttonStyle(MapButtonStyle())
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
        if detent == small { detent = .medium }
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

    /// How much of the map the sheet hides, per resting size (not while dragging, so the map doesn't jitter).
    /// Like Apple Maps, a searched place then lands in the middle of the visible map.
    private var coveredBottom: CGFloat {
        guard panelPresented else { return 0 }
        if isCompact { return compactCoverage }
        if detent == .medium { return (mapHeight / 2).rounded() }
        return expandedHeight + mapInsets.bottom
    }

    private func center(on coordinate: Coordinate, distance: Double = 2_100) {
        withAnimation(.easeInOut(duration: 0.3)) {
            camera = .camera(MapCamera(centerCoordinate: coordinate.mapCoordinate, distance: distance))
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
        case "medium": detent = .medium
        case "large": detent = expanded
        case "settings":
            detent = .medium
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

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? ParrotPalette.accent : Color.secondary)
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
                    Text("Parrot will drive back to where you started, \(session.homeDistanceText) away. Estimated time \(session.homeETAText).")
                    if let note = session.homePlanNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                Button { Task { await session.confirmGoHome() } } label: {
                    Text("Drive home").frame(maxWidth: .infinity)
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
        Color(uiColor: .secondarySystemGroupedBackground).opacity(0.45)
    }
}
