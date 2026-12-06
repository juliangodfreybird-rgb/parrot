import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ParrotCore

struct RouteSidebar: View {
    let model: AppModel
    let searchFocusRequest: Int
    let onChoose: (MapPin) -> Void

    private var route: RouteModel { model.route }
    @State private var gpxMessage: String?
    @State private var isImporting = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    routeEditor
                    routeLibrary
                    routePrivacy
                    routeSummary
                    routeSettings
                }
                .padding(14)
            }
            Divider()
            playbackControls
                .padding(14)
        }
    }

    private var routeEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            @Bindable var route = route
            Picker("Travel mode", selection: $route.mode) {
                ForEach(TravelMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("Click the map to add points")
                .font(.headline)

            PlaceSearchField(prompt: "Search for a place to add", focusRequest: searchFocusRequest,
                             onChoose: onChoose)
                .padding(-12)

            if route.waypoints.isEmpty {
                Text("Add a starting point and a destination. You can add stops along the way.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 4) {
                    ForEach(Array(route.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        waypointRow(waypoint, index: index)
                    }
                }
                Button("Clear points", role: .destructive) { route.clear() }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
        }
        .disabled(!route.canEdit)
    }

    private var routeLibrary: some View {
        VStack(alignment: .leading, spacing: 8) {
            SavedItemsView(
                library: model.library, kind: .route, canEdit: route.canEdit,
                current: route.waypoints.isEmpty ? nil
                    : .route(mode: route.mode, waypoints: route.waypoints.map(\.pin.coordinate)),
                defaultName: "\(route.mode.title) route, \(Date.now.formatted(date: .abbreviated, time: .omitted))"
            ) { item in
                if case let .route(mode, waypoints) = item.content {
                    gpxMessage = nil
                    route.load(mode: mode, points: waypoints)
                }
            }
            HStack {
                Button(isImporting ? "Importing…" : "Import GPX…") { importGPX() }
                    .disabled(!route.canLoadSaved || isImporting)
                Button("Export GPX…") { exportGPX() }
                    .disabled(exportPoints.count < 2)
            }
            if let gpxMessage {
                Text(gpxMessage).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var exportPoints: [Coordinate] {
        if let planned = route.plannedRoute { return planned.path }
        return route.waypoints.map(\.pin.coordinate)
    }

    private func importGPX() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "gpx") ?? .xml]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a GPX file to use as a route."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let maxPoints = LibraryModel.maxRoutePoints
        let notice = LibraryModel.simplifiedNotice
        isImporting = true
        gpxMessage = "Importing…"
        Task {
            // Read, parse and simplify off the main thread; GPX is Sendable.
            let outcome: Result<(points: [Coordinate], notice: String?), GPXError>? = await Task.detached { () -> Result<(points: [Coordinate], notice: String?), GPXError>? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                let gpx = GPX()
                do throws(GPXError) {
                    let contents = try gpx.parse(data)
                    let track = contents.tracks.first { $0.points.contains(where: \.isValid) }
                    var points = (track?.points ?? contents.waypoints.map(\.coordinate)).filter(\.isValid)
                    guard points.count >= 2 else {
                        return .failure(.invalid(message: "That GPX file needs at least two points to make a route."))
                    }
                    var note: String?
                    if points.count > maxPoints {
                        points = gpx.simplifyForRouting(points, maxWaypoints: maxPoints)
                        note = notice
                    }
                    return .success((points, note))
                } catch {
                    return .failure(error)
                }
            }.value
            isImporting = false
            switch outcome {
            case nil:
                gpxMessage = "Parrot couldn’t open that file."
            case let .success(result)?:
                guard route.canLoadSaved else {
                    gpxMessage = RouteModel.loadBlockedMessage
                    return
                }
                route.load(mode: route.mode, points: result.points)
                gpxMessage = result.notice ?? "Loaded \(result.points.count) points."
            case let .failure(error)?:
                switch error {
                case let .invalid(message), let .tooLarge(message): gpxMessage = message
                }
            }
        }
    }

    private func exportGPX() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "gpx") ?? .xml]
        let name = "\(route.mode.routeName)"
        panel.nameFieldStringValue = "\(name).gpx"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.library.exportGPX(name: name, points: exportPoints).write(to: url, options: .atomic)
            gpxMessage = "Saved \(url.lastPathComponent)."
        } catch {
            gpxMessage = "Parrot couldn’t write that file."
        }
    }

    private func waypointRow(_ waypoint: RouteWaypoint, index: Int) -> some View {
        HStack(spacing: 8) {
            WaypointBadge(number: index + 1, color: route.mode.color)
                .accessibilityLabel("Point \(index + 1)")
            VStack(alignment: .leading, spacing: 2) {
                Text(waypoint.pin.name).lineLimit(1)
                Text(waypoint.pin.coordinate.displayText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 24)
                .contentShape(Rectangle())
                .draggable(waypoint.id.uuidString)
                .help("Drag to move point \(index + 1)")
                .accessibilityHidden(true)
            Button {
                route.remove(waypoint.id)
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove point \(index + 1)")
            .help("Remove point \(index + 1)")
        }
        .padding(6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .dropDestination(for: String.self) { values, _ in
            guard let value = values.first, let id = UUID(uuidString: value),
                  let source = route.waypoints.firstIndex(where: { $0.id == id }), route.canEdit else {
                return false
            }
            route.move(id, by: index - source)
            return true
        }
        .contextMenu {
            Button("Move up") { route.move(waypoint.id, by: -1) }
                .disabled(index == 0)
            Button("Move down") { route.move(waypoint.id, by: 1) }
                .disabled(index == route.waypoints.count - 1)
        }
    }

    @ViewBuilder
    private var routePrivacy: some View {
        if route.followRealRoads != nil {
            Toggle("Follow real roads (uses OpenStreetMap)", isOn: Binding(
                get: { route.followRealRoads == true }, set: route.chooseRealRoads
            ))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("To follow real roads and paths, Parrot sends your route points and travel mode to the Valhalla server at valhalla1.openstreetmap.de. It sends the calculated route shape back to the same server for speed limits and traffic controls. OpenStreetMap’s Overpass service receives only the route’s rough area (a box around it) to look up stop signs. Choose straight lines to keep route planning on this Mac.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Use real roads") { route.chooseRealRoads(true) }
                    Button("Straight lines only") { route.chooseRealRoads(false) }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var routeSummary: some View {
        if let planned = route.plannedRoute {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label(RouteDisplay.distance(planned.distanceMeters, units: route.units), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    Spacer(minLength: 4)
                    Label(RouteDisplay.estimate(planned.expectedDuration), systemImage: "clock")
                        .accessibilityLabel("Estimated time \(RouteDisplay.estimate(planned.expectedDuration))")
                }
                .font(.callout.weight(.medium))
                if planned.source == .straightLine {
                    Text(route.followRealRoads == false ? "Straight lines (real roads off)"
                         : "Couldn't reach the route planner — using straight lines")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        } else if route.isPlanning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Planning your route…").foregroundStyle(.secondary)
            }
        } else if let error = route.planningError {
            Text(error.message).font(.callout).foregroundStyle(.secondary)
        } else if route.waypoints.count == 1 {
            Text("Add a destination to see your route.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var routeSettings: some View {
        @Bindable var route = route
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Repeat", selection: $route.settings.repeatMode) {
                Text("Once").tag(RepeatMode.once)
                Text("Loop").tag(RepeatMode.loop)
                Text("There and back").tag(RepeatMode.backAndForth)
            }
            Toggle("Realistic GPS wobble", isOn: $route.settings.gpsWobble)
        }
        .disabled(!route.canEdit)
    }

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            if route.playingRoute != nil {
                RouteHUD(model: model)
                playbackProgress
                HStack {
                    Button {
                        Task { await model.toggleRoutePause() }
                    } label: {
                        Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!route.canPauseOrResume)
                    RouteStopButton(model: model)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                if case let .failed(error) = route.playbackState {
                    Text(error.message).font(.callout).foregroundStyle(.secondary)
                }
                startControls
            }

            if route.playingRoute == nil && model.showsRouteStop {
                RouteStopButton(model: model)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
            if model.heldLocation != nil {
                RouteRestoreButton(model: model)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
    }

    private var startControls: some View {
        @Bindable var route = route
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    Task { await model.previewRoute() }
                } label: {
                    Label("Preview", systemImage: "play")
                        .frame(maxWidth: .infinity, minHeight: 20)
                }
                .buttonStyle(.bordered)
                .disabled(!route.canBeginRoutePreview || model.spoofState.isBusy)
                .help("See the route move on the map.")
                Picker("Preview speed", selection: $route.previewSpeed) {
                    ForEach(PreviewSpeed.allCases, id: \.self) { speed in
                        Text("\(speed.rawValue)×").tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            Button {
                Task { await model.startPhoneRoute() }
            } label: {
                Label("Start on iPhone", systemImage: "iphone")
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!route.canStart || model.phoneRouteUnavailable != nil)
            .accessibilityHint(model.phoneRouteUnavailable ?? "Play this route on your iPhone.")
            if route.canStart, let message = model.phoneRouteUnavailable {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.large)
    }

    private var playbackProgress: some View {
        let sample = route.sample
        let progress = min(1, max(0, sample?.progress ?? 0))
        let elapsed = sample?.elapsed ?? 0
        let remaining = (route.playingRoute?.expectedDuration ?? 0) * (1 - progress)
        return VStack(alignment: .leading, spacing: 5) {
            Text(model.routeActivityDescription ?? "Starting route…")
                .font(.headline)
            ProgressView(value: progress)
                .accessibilityLabel("Route progress")
            HStack(spacing: 4) {
                Text("\(RouteDisplay.clock(elapsed)) elapsed")
                Spacer(minLength: 0)
                Text("\(RouteDisplay.clock(remaining)) left\(route.settings.repeatMode == .once ? "" : " this leg")")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var isPaused: Bool {
        if case .paused = route.playbackState { return true }
        return false
    }
}

struct WaypointBadge: View {
    let number: Int
    let color: Color

    var body: some View {
        Text(number, format: .number)
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(4)
            .frame(minWidth: 22, minHeight: 22)
            .background(color, in: Circle())
    }
}

extension TravelMode {
    var title: String {
        switch self {
        case .walk: "Walk"
        case .bike: "Bike"
        case .drive: "Drive"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .bike: "bicycle"
        case .drive: "car.fill"
        }
    }

    var color: Color {
        switch self {
        case .walk: .teal
        case .bike: .indigo
        case .drive: .orange
        }
    }

    var routeName: String {
        switch self {
        case .walk: "Walking route"
        case .bike: "Biking route"
        case .drive: "Driving route"
        }
    }
}

private enum RouteDisplay {
    static func distance(_ meters: Double, units: RouteUnits) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .converted(to: units == .kilometers ? .kilometers : .miles)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                    numberFormatStyle: .number.precision(.fractionLength(0...2))))
    }

    static func speed(_ metersPerSecond: Double, units: RouteUnits) -> String {
        "\(units.speed(metersPerSecond).formatted(.number.precision(.fractionLength(0...1)))) \(units.speedLabel)"
    }

    static func estimate(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                              maximumUnitCount: 2))
    }

    static func clock(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.time(pattern: seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond))
    }
}

extension AppModel {
    var routeActivityDescription: String? {
        if let plan = route.playingAmbient, route.target != nil {
            let name: String = if case .wander = plan { "Wander" } else { "House" }
            let title = if case .preview? = route.target { "\(name) preview" } else { name }
            switch route.playbackState {
            case .paused: return "\(title) paused"
            case .failed: return nil
            default: return route.ambientActivity.map { "\(title) — \($0.description)" } ?? "\(title) starting…"
            }
        }
        guard let planned = route.playingRoute, let target = route.target else { return nil }
        let name = planned.mode.routeName
        let title = if case .preview = target { "\(name) preview" } else { name }
        return switch route.playbackState {
        case .playing: "\(title) — \(RouteDisplay.speed(route.sample?.speedMps ?? 0, units: route.units))"
        case .paused: "\(title) paused"
        case .finished: "\(title) finished"
        case .idle: "Starting route…"
        case .failed: nil
        }
    }
}

extension AppModel {
    /// "Stop route", "Stop Wander" or "Stop House" for buttons and menus.
    var stopTitle: String {
        switch route.playingAmbient {
        case .wander?: "Stop Wander"
        case .house?: "Stop House"
        case nil: "Stop route"
        }
    }
}
