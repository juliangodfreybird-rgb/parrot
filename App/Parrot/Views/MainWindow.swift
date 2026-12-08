import AppKit
import SwiftUI
import ParrotCore

enum ParrotMode: String, CaseIterable, Identifiable {
    case teleport = "Teleport"
    case route = "Route"
    case wander = "Wander"
    case house = "House"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .teleport: "location.fill"
        case .route: "point.topleft.down.to.point.bottomright.curvepath"
        case .wander: "figure.walk.motion"
        case .house: "house.fill"
        }
    }
}

struct MapDestination: Equatable {
    var id = UUID()
    let pin: MapPin
    /// How much of the map to show around the pin, in metres.
    var meters: Double = 7_000
}

struct MainWindow: View {
    let model: AppModel
    @Bindable var installer: InstallerModel
    let windowReady: (@escaping () -> Void) -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var mode: ParrotMode = .teleport
    @State private var searchFocusRequest = 0
    @State private var mapDestination: MapDestination?
    @State private var showingSetup = false
    #if DEBUG
    @State private var showedInstallerDemo = false
    #endif
    @AppStorage("acceptedLocationNotice") private var acceptedLocationNotice = false

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                modeTabs
                Divider()
                switch mode {
                case .teleport:
                    TeleportSidebar(model: model, searchFocusRequest: searchFocusRequest,
                                    onChoose: choosePlace)
                case .route:
                    RouteSidebar(model: model, searchFocusRequest: searchFocusRequest,
                                 onChoose: addRoutePlace)
                case .wander:
                    WanderSidebar(model: model, searchFocusRequest: searchFocusRequest,
                                  onChoose: chooseWanderPlace)
                case .house:
                    HouseSidebar(model: model, searchFocusRequest: searchFocusRequest,
                                 onFind: findHouse)
                }
                Divider()
                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .navigationSplitViewColumnWidth(min: 290, ideal: 320, max: 390)
            .accessibilityIdentifier("Parrot sidebar")
        } detail: {
            VStack(spacing: 0) {
                if !showingSetup, let uncertainty = model.locationUncertainty {
                    ErrorBanner(message: uncertainty.message)
                }
                if !showingSetup, let error = model.lastError {
                    ErrorBanner(message: error.message) { model.lastError = nil }
                }
                locationMap
                Divider()
                MainWindowStatusBar(model: model)
            }
            .toolbar {
                ToolbarItem {
                    Button("Install on iPhone…", systemImage: "iphone.and.arrow.forward") { installer.show() }
                }
                ToolbarItem {
                    Button {
                        showingSetup = true
                    } label: {
                        Label("Setup", systemImage: "iphone")
                    }
                    .help("Open iPhone setup")
                }
            }
        }
        .frame(minWidth: 880, minHeight: 560)
        .tint(Color(.accent))
        .onAppear {
            let open = openWindow
            windowReady { open(id: "main") }
            #if DEBUG
            if !showedInstallerDemo, ProcessInfo.processInfo.environment["PARROT_DEMO_SHEET"] == "installer" {
                showedInstallerDemo = true
                installer.show()
            }
            #endif
        }
        .onChange(of: setupTrigger, initial: true) { _, trigger in
            if !acceptedLocationNotice || !trigger.ready { showingSetup = true }
        }
        .sheet(isPresented: Binding(
            get: { showingSetup || installer.presented },
            set: { if !$0 { showingSetup = false; installer.dismiss() } }
        )) {
            if installer.presented {
                InstallerSheet(installer: installer, hasUSBPhone: !ServiceFactory.isDemoMode && !model.phones.isEmpty)
            } else if acceptedLocationNotice {
                SetupWizard(model: model, installOnIPhone: { installer.show() }) { showingSetup = false }
                    .allowsQuitWhilePresented()
            } else {
                LocationNotice {
                    acceptedLocationNotice = true
                }
                .interactiveDismissDisabled()
                .allowsQuitWhilePresented()
            }
        }
        .background {
            RouteSpaceShortcut(model: model)
                .accessibilityHidden(true)
        }
        .focusedSceneValue(\.parrotSearch, {
            if ![.route, .wander, .house].contains(mode) { mode = .teleport }
            searchFocusRequest += 1
        })
    }

    private var setupTrigger: SetupTrigger {
        SetupTrigger(phoneID: model.selectedPhoneID,
                     ready: model.connectionReady && model.readiness?.isReady == true)
    }

    private var modeTabs: some View {
        HStack(spacing: 4) {
            ForEach(ParrotMode.allCases) { item in
                Button {
                    mode = item
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.symbol).font(.system(size: 16))
                        Text(item.rawValue).font(.caption.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 49)
                    .foregroundStyle(mode == item ? Color(.accent) : Color.primary)
                    .background {
                        if mode == item {
                            RoundedRectangle(cornerRadius: 9).fill(Color(.accent).opacity(0.13))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == item ? .isSelected : [])
            }
        }
        .padding(10)
    }

    private var locationMap: some View {
        let route = model.route
        let editingRoute = mode == .route
        let ambient = model.ambient
        let ambientContent: AmbientMapContent? = switch mode {
        case .wander:
            AmbientMapContent(wander: ambient.wanderCenter.map {
                                  .init(circle: .init(center: $0, radius: ambient.wanderRadius),
                                        mode: ambient.wanderMode, favorites: ambient.favorites)
                              },
                              parkPaths: ambient.wanderStyle == .park ? ambient.parkPaths : [],
                              selectedFavoriteID: ambient.selectedFavoriteID,
                              onSelectFavorite: route.canEdit ? { id in
                                  if route.canEdit { ambient.selectFavorite(id) }
                              } : nil,
                              canDragCenter: route.canEdit,
                              onDragCenter: { if route.canEdit { ambient.wanderCenter = $0 } })
        case .house:
            AmbientMapContent(houseOutline: ambient.houseOutline, bedroom: ambient.bedroom)
        default: nil
        }
        return LocationMap(pin: editingRoute ? nil : model.selectedPin,
                           model: model,
                           waypoints: editingRoute ? route.waypoints : [],
                           route: editingRoute ? route.displayedRoute : route.playingRoute,
                           isPlanning: editingRoute && route.isPlanning,
                           canDragWaypoints: editingRoute && route.canEdit,
                           onDragWaypoint: route.relocate(_:to:),
                           usesCellTowerData: route.usesCellTowerData,
                           travelMode: route.mode,
                           ambient: ambientContent,
                           destination: mapDestination, onDropPin: dropPin)
        .overlay(alignment: .bottomLeading) {
            MapRouteHUD(model: model)
        }
    }

    private func dropPin(_ pin: MapPin) {
        switch mode {
        case .route: model.route.add(pin)
        case .wander: if model.route.canEdit { model.ambient.wanderClick(pin) }
        case .house: if model.route.canEdit { model.ambient.houseClick(pin) }
        default: model.selectedPin = pin
        }
    }

    private func chooseWanderPlace(_ pin: MapPin) {
        guard model.route.canEdit else { return }
        let ambient = model.ambient
        let tool = ambient.wanderTool
        if tool != .drawPath, !ambient.wanderClick(pin) { return }
        mapDestination = MapDestination(pin: pin,
                                        meters: tool == .setCenter ? max(1_500, ambient.wanderRadius * 3) : 7_000)
    }

    private func findHouse(_ pin: MapPin) {
        mapDestination = MapDestination(pin: pin, meters: 150)
    }

    private func addRoutePlace(_ pin: MapPin) {
        guard model.route.canEdit else { return }
        model.route.add(pin)
        mapDestination = MapDestination(pin: pin)
    }

    private func choosePlace(_ pin: MapPin) {
        model.selectedPin = pin
        mapDestination = MapDestination(pin: pin)
    }

    private struct SetupTrigger: Equatable {
        var phoneID: String?
        var ready: Bool
    }
}

private struct MainWindowStatusBar: View {
    let model: AppModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                phoneStatus
                Divider().frame(height: 14)
                connectionStatus
                Divider().frame(height: 14)
                Label(model.activityDescription, systemImage: "location")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 14) {
                    phoneStatus
                    connectionStatus
                }
                Label(model.activityDescription, systemImage: "location")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var connectionStatus: some View {
        HStack(spacing: 6) {
            Label(model.connectionDescription, systemImage: "link")
            if model.connectionNeedsReconnect {
                Button("Reconnect") {
                    Task { await model.reconnectPhone() }
                }
                .controlSize(.small)
                .disabled(model.checkingPhones)
            }
        }
    }

    @ViewBuilder
    private var phoneStatus: some View {
        if model.phones.count > 1 {
            HStack(spacing: 5) {
                PhonePicker(model: model)
                if model.selectedPhone != nil {
                    Text(model.readiness?.isReady == true ? "Ready" : "Connected")
                }
            }
        } else {
            Label(model.phoneDescription, systemImage: "iphone")
        }
    }
}

private struct MapRouteHUD: View {
    let model: AppModel

    var body: some View {
        if model.showsRouteStop {
            RouteHUD(model: model, compact: true)
                .fixedSize()
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                .padding(.leading, 12)
                .padding(.bottom, 28)
        }
    }
}

struct ParrotSearchKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var parrotSearch: (() -> Void)? {
        get { self[ParrotSearchKey.self] }
        set { self[ParrotSearchKey.self] = newValue }
    }
}

struct PhonePicker: View {
    let model: AppModel

    var body: some View {
        Picker("iPhone", selection: Binding(get: { model.selectedPhoneID }, set: model.selectPhone)) {
            if model.selectedPhoneID == nil { Text("Choose an iPhone").tag(nil as String?) }
            ForEach(model.phones) { phone in
                Text(phone.name).tag(Optional(phone.id))
            }
        }
    }
}

struct ErrorBanner: View {
    let message: String
    var dismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss message")
                .help("Dismiss message")
            }
        }
        .padding(12)
        .background(.orange.opacity(0.13))
    }
}

extension AppModel {
    var phoneDescription: String {
        if let selectedPhone {
            return readiness?.isReady == true ? "\(selectedPhone.name) is ready" : "\(selectedPhone.name) is connected"
        }
        return phones.isEmpty ? "No iPhone connected" : "Choose an iPhone"
    }

    var connectionDescription: String {
        if connectionNeedsReconnect { return "iPhone tunnel unavailable" }
        return switch tunnelStatus {
        case .notInstalled: "Connection service needs setup"
        case .starting: "Connecting…"
        case .running: "Connection service running"
        case .installedNotResponding: "Connection service isn’t responding"
        case .development: "Development tunnel running"
        }
    }

    var activityDescription: String {
        if let routeActivityDescription { return routeActivityDescription }
        return switch spoofState {
        case .idle:
            if let heldLocation {
                "\(heldLocation.phone.name) may still be using a simulated route location"
            } else {
                "Using real location"
            }
        case let .moving(location): "Moving to \(location.pin.name)…"
        case let .holding(location, _): "At \(location.pin.name)"
        case let .possiblySimulating(location): "\(location.phone.name) may still be using a simulated location"
        case .restoring: "Restoring real location…"
        }
    }
}

extension Coordinate {
    var displayText: String {
        "\(latitude.formatted(.number.precision(.fractionLength(4)))), \(longitude.formatted(.number.precision(.fractionLength(4))))"
    }
}

private struct RouteSpaceShortcut: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> ShortcutView {
        ShortcutView(model: model)
    }

    func updateNSView(_ view: ShortcutView, context: Context) {}

    final class ShortcutView: NSView {
        private let model: AppModel
        private var monitor: Any?

        init(model: AppModel) {
            self.model = model
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      event.charactersIgnoringModifiers == " ",
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
                      model.route.canPauseOrResume, !model.spoofState.isBusy else { return event }
                if !event.isARepeat { Task { await self.model.toggleRoutePause() } }
                return nil
            }
        }
    }
}
