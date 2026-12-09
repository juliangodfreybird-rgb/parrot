import ParrotCore
import SwiftUI

struct WanderTab: View {
    let session: PhoneSession
    let ambient: AmbientModel
    let library: LibraryModel
    @Binding var area: WanderArea?

    private var locked: Bool { AmbientGlue.isBusy(session) }

    private var startHint: String? {
        if AmbientGlue.townNeedsRoads(ambient: ambient, session: session) { return AmbientGlue.townRoadsHint }
        return ambient.wanderStartHint
    }

    private var playbackBar: some View {
        AmbientPlaybackBar(session: session, kind: .wander, startHint: startHint) {
            Task { await AmbientGlue.start(.wander, ambient: self.ambient, session: session) }
        }
    }

    var body: some View {
        @Bindable var ambient = ambient
        VStack(spacing: 8) {
            if session.playingAmbient == nil {
                playbackBar.padding(.horizontal, 18)
            }
            if let message = ambient.wanderEditMessage, ambient.wanderTool != .setCenter {
                Text(message).font(.caption).foregroundStyle(ParrotPalette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
            }
            List {
                if session.playingAmbient != nil {
                    Section { playbackBar.phonePlaybackListRow() }
                }
                Group {
                    Section {
                        Picker("Wander style", selection: $ambient.wanderStyle) {
                            ForEach(WanderStyleChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(ambient.wanderStyle == .town
                             ? "Explores the streets like someone out for a walk — uses real roads when allowed."
                             : "Touch and hold the map to draw a path. Drop a point near another path to join it at either end, then use Finish path to start another.")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("How they get around", selection: $ambient.wanderMode) {
                            ForEach([TravelMode.walk, .bike], id: \.self) { mode in
                                Label(mode.title, systemImage: mode.icon).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        toolSection
                        if ambient.wanderStyle == .town {
                            startPointRow
                        }
                        if ambient.wanderStyle == .town, ambient.wanderCenter != nil {
                            Text("© OpenStreetMap contributors").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(Color.phoneSheetCard)
                    if ambient.wanderStyle == .park {
                        parkPathsSection
                    } else {
                        radiusSection
                    }
                    favoritesSection
                    AmbientSavedSection(library: library, kind: .wander, items: library.wanders,
                                        current: ambient.wanderArea.map(SavedItem.Content.wander),
                                        defaultName: "Wander, \(Date.now.formatted(date: .abbreviated, time: .omitted))",
                                        locked: locked) { item in
                        if case let .wander(loaded) = item.content { ambient.load(loaded) }
                    }
                    if ambient.canClearWander {
                        Section {
                            Button("Clear area", role: .destructive) { ambient.clearWander() }
                                .buttonStyle(.borderless)
                        }
                        .listRowBackground(Color.phoneSheetCard)
                    }
                }
                .disabled(locked)
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(13)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .phoneTabBarScrollClearance()
        }
        .onAppear {
            AmbientGlue.wireLoading(ambient: ambient, library: library, session: session)
            area = ambient.wanderArea
        }
        .onChange(of: ambient.wanderArea) { _, new in area = new }
    }

    /// Set centre / Add favourite / Draw path, like the Mac's tools.
    private var toolSection: some View {
        @Bindable var ambient = ambient
        var tools: [(WanderTool, String)] = ambient.wanderStyle == .park
            ? [(.drawPath, "Draw path")] : [(.setCenter, "Set centre")]
        if ambient.isPlacingWanderStartPoint { tools.append((.setStartPoint, "Start point")) }
        if ambient.canAddWanderFavorite { tools.append((.addFavorite, "Add favourite")) }
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Tool", selection: $ambient.wanderTool) {
                ForEach(tools, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(toolPrompt).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var toolPrompt: String {
        switch ambient.wanderTool {
        case .setCenter:
            ambient.wanderCenter == nil ? "Tap the map to set the middle of the area"
                : "Tap the map to move the middle of the area"
        case .setStartPoint:
            ambient.wanderStartPoint == nil ? "Tap the map to set the start point"
                : "Tap the map to move the start point"
        case .addFavorite: "Touch and hold the map to drop a favourite spot"
        case .drawPath: "Touch and hold the map to add a point to the path"
        }
    }

    private var startPointRow: some View {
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

    private var radiusSection: some View {
        Section {
            HStack {
                Text("Size of the area").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(PhoneAmbientDisplay.size(ambient.wanderRadius, unit: session.settings.unit)) from the middle")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: Binding(
                get: { PhoneAmbientDisplay.sliderPosition(for: ambient.wanderRadius) },
                set: { ambient.setRadius(PhoneAmbientDisplay.radius(forSliderPosition: $0)) }
            ), in: 0...1)
            .accessibilityLabel("Size of the area")
            .accessibilityValue(PhoneAmbientDisplay.size(ambient.wanderRadius, unit: session.settings.unit))
            HStack(spacing: 6) {
                ForEach(AmbientModel.presets, id: \.name) { preset in
                    Button(preset.name) { ambient.setRadius(preset.meters) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .listRowBackground(Color.phoneSheetCard)
    }

    private var parkPathsSection: some View {
        Section {
            HStack(spacing: 6) {
                Button("Finish path") { ambient.finishParkPath() }.disabled(!ambient.canFinishParkPath)
                Button("Close loop") { ambient.closeParkLoop() }.disabled(!ambient.canCloseParkLoop)
                Button("Undo") { ambient.undoParkPoint() }.disabled(ambient.parkPaths.isEmpty)
                Button("Clear", role: .destructive) { ambient.clearParkPaths() }.disabled(ambient.parkPaths.isEmpty)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let warning = ambient.parkPathWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(ParrotPalette.warning)
            }
        } header: {
            Label("Park paths", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
        }
        .listRowBackground(Color.phoneSheetCard)
    }

    private var favoritesSection: some View {
        Section {
            if ambient.favorites.isEmpty {
                Text("Places they like to stop and hang out, like a café or a bench.").foregroundStyle(.secondary)
            }
            ForEach(ambient.favorites) { spot in
                WanderFavoriteRow(ambient: ambient, spot: spot)
            }
            if ambient.wanderTool != .addFavorite {
                Button { ambient.wanderTool = .addFavorite } label: {
                    Label("Add favourite", systemImage: "star")
                }
                .buttonStyle(.borderless)
                .disabled(!ambient.canAddWanderFavorite)
            }
        } header: {
            Label("Favourite spots", systemImage: "star")
        }
        .listRowBackground(Color.phoneSheetCard)
    }
}
