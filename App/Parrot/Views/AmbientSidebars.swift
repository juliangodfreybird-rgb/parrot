import SwiftUI
import ParrotCore

// MARK: - Wander

struct WanderSidebar: View {
    let model: AppModel
    let searchFocusRequest: Int
    let onChoose: (MapPin) -> Void

    private var ambient: AmbientModel { model.ambient }
    private var route: RouteModel { model.route }

    /// Without a town cache, Town requires permission to fetch streets.
    private var townRoadsHint: String? {
        ambient.wanderStyle == .town && ambient.townCache == nil && route.followRealRoads != true
            ? "Town needs \"Use real roads\" — turn it on in the Route tab or Settings, or use Park." : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    editor
                        .disabled(!route.canEdit)
                        .padding(14)
                }
                .onChange(of: ambient.favoriteSelectionRequest) {
                    if let id = ambient.selectedFavoriteID { proxy.scrollTo(id, anchor: .center) }
                }
            }
            Divider()
            AmbientPlaybackControls(model: model, kind: .wander, startHint: ambient.wanderStartHint ?? townRoadsHint)
                .padding(14)
        }
    }

    private var editor: some View {
        @Bindable var ambient = ambient
        return VStack(alignment: .leading, spacing: 12) {
            Picker("Wander style", selection: $ambient.wanderStyle) {
                ForEach(WanderStyleChoice.allCases, id: \.self) { style in
                    Text(style.rawValue).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(ambient.wanderStyle == .town
                 ? "Explores the streets like someone out for a walk — uses real roads when allowed."
                 : "Click to draw a path. Click near another path to join it at either end, then use Finish path to start another.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if ambient.wanderStyle == .town, ambient.wanderTool == .setCenter {
                Text(ambient.wanderCenter == nil ? "Click the map to set the middle of the area"
                     : "Click the map to move the middle of the area")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("How they get around", selection: $ambient.wanderMode) {
                ForEach([TravelMode.walk, .bike], id: \.self) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            PlaceSearchField(prompt: ambient.wanderTool == .addFavorite ? "Search for a favourite spot"
                                : "Search for a place", focusRequest: searchFocusRequest, onChoose: onChoose)
                .padding(-12)

            SavedItemsView(library: model.library, kind: .wander, canEdit: route.canEdit,
                           current: ambient.wanderArea.map(SavedItem.Content.wander),
                           defaultName: "Wander, \(Date.now.formatted(date: .abbreviated, time: .omitted))") { item in
                if case let .wander(area) = item.content { ambient.load(area) }
            }

            if ambient.wanderStyle == .park {
                parkPathsSection
            } else {
                radiusSection
                startPointControls
            }
            favoritesSection

            if ambient.canClearWander {
                Button("Clear area", role: .destructive) { ambient.clearWander() }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
        }
    }

    private var startPointControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            if ambient.isPlacingWanderStartPoint {
                Text(ambient.wanderStartPoint == nil ? "Click the map to set the start point"
                     : "Click the map to move the start point")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = ambient.wanderEditMessage {
                    Text(message).font(.caption).foregroundStyle(ParrotPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                if ambient.wanderStartPoint != nil {
                    Text("Start point set")
                    Text("·").accessibilityHidden(true)
                    Button("Clear") { ambient.clearWanderStartPoint() }
                        .accessibilityIdentifier("wander.startPoint.clear")
                } else if !ambient.isPlacingWanderStartPoint {
                    Button("Set start point") { ambient.wanderTool = .setStartPoint }
                        .accessibilityIdentifier("wander.startPoint.set")
                        .disabled(ambient.wanderCenter == nil)
                }
                if ambient.isPlacingWanderStartPoint {
                    Spacer()
                    Button(ambient.wanderStartPoint == nil ? "Cancel" : "Done") {
                        ambient.resetWanderTool()
                    }
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private var radiusSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Size of the area").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(AmbientDisplay.size(ambient.wanderRadius, units: route.units)) from the middle")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { AmbientDisplay.sliderPosition(for: ambient.wanderRadius) },
                set: { ambient.setRadius(AmbientDisplay.radius(forSliderPosition: $0)) }
            ), in: 0...1)
            .accessibilityLabel("Size of the area")
            .accessibilityValue(AmbientDisplay.size(ambient.wanderRadius, units: route.units))
            HStack(spacing: 6) {
                ForEach(AmbientModel.presets, id: \.name) { preset in
                    Button(preset.name) { ambient.setRadius(preset.meters) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    private var parkPathsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Park paths").font(.subheadline.weight(.semibold))
                Spacer()
                if ambient.wanderTool != .drawPath {
                    Button("Draw path") { ambient.resetWanderTool() }
                }
            }
            HStack(spacing: 6) {
                Button("Finish path") { ambient.finishParkPath() }
                    .disabled(!ambient.canFinishParkPath)
                Button("Close loop") { ambient.closeParkLoop() }
                    .disabled(!ambient.canCloseParkLoop)
                Button("Undo point") { ambient.undoParkPoint() }
                    .disabled(ambient.parkPaths.isEmpty)
                Button("Clear paths", role: .destructive) { ambient.clearParkPaths() }
                    .disabled(ambient.parkPaths.isEmpty)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if ambient.wanderTool == .drawPath, let message = ambient.wanderEditMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Favourite spots").font(.subheadline.weight(.semibold))
            if ambient.favorites.isEmpty {
                Text("Places they like to stop and hang out, like a café or a bench.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(ambient.favorites) { spot in
                FavoriteRow(ambient: ambient, spot: spot).id(spot.id)
            }
            if ambient.wanderTool == .addFavorite {
                HStack {
                    Label("Click the map to drop the pin", systemImage: "star.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Cancel") { ambient.resetWanderTool() }
                        .buttonStyle(.borderless)
                }
            } else {
                Button {
                    ambient.wanderTool = .addFavorite
                } label: {
                    Label("Add favourite", systemImage: "star")
                }
                .controlSize(.regular)
                .disabled(!ambient.canAddWanderFavorite)
            }
            if ambient.wanderTool == .addFavorite, let message = ambient.wanderEditMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct FavoriteRow: View {
    let ambient: AmbientModel
    let spot: FavoriteSpot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill").foregroundStyle(.yellow)
                    .accessibilityHidden(true)
                TextField("Name (for example, Café)", text: Binding(
                    get: { spot.name ?? "" }, set: { ambient.renameFavorite(spot.id, to: $0) }))
                    .textFieldStyle(.roundedBorder)
                Button {
                    ambient.removeFavorite(spot.id)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(spot.name ?? "favourite spot")")
                .help("Remove this favourite")
            }
            HStack(spacing: 2) {
                Text("How much they like it")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                ForEach(1...5, id: \.self) { value in
                    Button {
                        ambient.setWeight(spot.id, to: value)
                    } label: {
                        Image(systemName: value <= spot.weight ? "heart.fill" : "heart")
                            .foregroundStyle(value <= spot.weight ? Color.pink : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(value) out of 5")
                }
            }
            .accessibilityElement(children: .contain)
            if ambient.isOutsideWander(spot) {
                Label("This spot is outside the area", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if ambient.selectedFavoriteID == spot.id {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - House

struct HouseSidebar: View {
    let model: AppModel
    let searchFocusRequest: Int
    let onFind: (MapPin) -> Void

    private var ambient: AmbientModel { model.ambient }
    private var route: RouteModel { model.route }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                editor
                    .disabled(!route.canEdit)
                    .padding(14)
            }
            Divider()
            AmbientPlaybackControls(model: model, kind: .house, startHint: startHint)
                .padding(14)
        }
    }

    private var startHint: String? {
        if ambient.houseOutlineIsValid { return nil }
        return ambient.houseOutlineIsTooBig ? Self.tooBigMessage : "Outline the house with at least 3 corners first."
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ambient.houseTool == .bedroom ? "Click inside the house to place the bedroom"
                 : "Click around the house to outline it")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            PlaceSearchField(prompt: "Search for the address", focusRequest: searchFocusRequest, onChoose: onFind)
                .padding(-12)

            Text(outlineHelp)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if ambient.houseOutlineIsTooBig {
                Label(Self.tooBigMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SavedItemsView(library: model.library, kind: .house, canEdit: route.canEdit,
                           current: ambient.houseArea.map(SavedItem.Content.house),
                           defaultName: "House, \(Date.now.formatted(date: .abbreviated, time: .omitted))") { item in
                if case let .house(area) = item.content { ambient.load(area) }
            }

            HStack {
                Button {
                    ambient.undoCorner()
                } label: {
                    Label("Undo last corner", systemImage: "arrow.uturn.backward")
                }
                .disabled(ambient.houseOutline.isEmpty)
                Button("Clear", role: .destructive) { ambient.clearHouse() }
                    .disabled(ambient.houseOutline.isEmpty && ambient.bedroom == nil)
            }
            .controlSize(.regular)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Activity level").font(.subheadline.weight(.semibold))
                HStack(spacing: 4) {
                    ForEach(HouseArea.activityRange, id: \.self) { level in
                        Button {
                            ambient.setHouseActivity(level)
                        } label: {
                            Image(systemName: level <= ambient.houseActivityLevel ? "circle.fill" : "circle")
                                .foregroundStyle(level <= ambient.houseActivityLevel ? Color.accentColor : Color.secondary)
                                .frame(minWidth: 24, minHeight: 24)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Activity level \(level) of 5")
                        .accessibilityAddTraits(level == ambient.houseActivityLevel ? .isSelected : [])
                    }
                }
                Text(Self.activityCaptions[ambient.houseActivityLevel - 1])
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("At night it barely moves.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Bedroom (optional)").font(.subheadline.weight(.semibold))
                Text("At night they stay here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if ambient.houseTool == .bedroom {
                    HStack {
                        Label("Click inside the outline", systemImage: "bed.double.fill")
                            .font(.callout)
                            .foregroundStyle(.purple)
                        Spacer()
                        Button("Cancel") { ambient.houseTool = .outline }
                            .buttonStyle(.borderless)
                    }
                } else {
                    HStack {
                        Button {
                            ambient.houseTool = .bedroom
                        } label: {
                            Label(ambient.bedroom == nil ? "Bedroom" : "Move bedroom", systemImage: "bed.double.fill")
                        }
                        if ambient.bedroom != nil {
                            Button("Remove") { ambient.removeBedroom() }
                        }
                    }
                }
                if ambient.bedroomIsOutside {
                    Label("The bedroom is outside the outline. Move it inside the house.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Captions for activity levels 1...5.
    static let activityCaptions = [
        "Very calm — phone mostly left on a table",
        "Calm",
        "Normal",
        "Active",
        "Very active — up and about",
    ]

    static let tooBigMessage = "That outline is too big for a house. Outline just the building (up to about 200 m across)."

    private var outlineHelp: String {
        switch ambient.houseOutline.count {
        case 0: "Add a corner each time you click. You need at least 3."
        case 1, 2: "Keep clicking to add more corners. You need at least 3."
        default: "\(ambient.houseOutline.count) corners. They’ll move around slowly inside this outline."
        }
    }
}

// MARK: - Shared controls

struct AmbientPlaybackControls: View {
    let model: AppModel
    let kind: AmbientKind
    let startHint: String?

    private var route: RouteModel { model.route }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if route.playingAmbient != nil {
                RouteHUD(model: model)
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
                if model.showsRouteStop {
                    RouteStopButton(model: model)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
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
        let ready = startHint == nil && route.canBeginAmbient
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    Task { await model.previewAmbient(kind) }
                } label: {
                    Label("Preview", systemImage: "play")
                        .frame(maxWidth: .infinity, minHeight: 20)
                }
                .buttonStyle(.bordered)
                .disabled(!ready || model.spoofState.isBusy)
                .help("Watch it move on the map. Nothing is sent to your iPhone.")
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
                Task { await model.startPhoneAmbient(kind) }
            } label: {
                Label("Start on iPhone", systemImage: "iphone")
                    .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ready || model.phoneRouteUnavailable != nil)
            .accessibilityHint(startHint ?? model.phoneRouteUnavailable ?? "Start this on your iPhone.")
            if let message = startHint ?? model.phoneRouteUnavailable {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.large)
    }

    private var isPaused: Bool {
        if case .paused = route.playbackState { return true }
        return false
    }
}

@MainActor enum AmbientDisplay {
    private static let ratio = WanderArea.radiusRange.upperBound / WanderArea.radiusRange.lowerBound

    static func sliderPosition(for meters: Double) -> Double {
        let clamped = AmbientModel.clampedRadius(meters)
        return log(clamped / WanderArea.radiusRange.lowerBound) / log(ratio)
    }

    /// Log scale so small parks and whole towns are both easy to pick; rounded to tidy numbers.
    static func radius(forSliderPosition position: Double) -> Double {
        let raw = WanderArea.radiusRange.lowerBound * pow(ratio, min(1, max(0, position)))
        let step: Double = raw < 500 ? 10 : raw < 2_000 ? 50 : 100
        return AmbientModel.clampedRadius((raw / step).rounded() * step)
    }

    static func size(_ meters: Double, units: RouteUnits) -> String {
        switch units {
        case .kilometers:
            if meters < 1_000 { return "\(Int(meters.rounded())) m" }
            return "\((meters / 1_000).formatted(.number.precision(.fractionLength(0...1)))) km"
        case .miles:
            let feet = meters * 3.28084
            if feet < 1_000 { return "\(Int((feet / 10).rounded()) * 10) ft" }
            return "\((meters / 1_609.344).formatted(.number.precision(.fractionLength(0...1)))) mi"
        }
    }
}
