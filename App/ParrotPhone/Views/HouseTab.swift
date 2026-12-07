import ParrotCore
import SwiftUI

struct HouseTab: View {
    let session: PhoneSession
    let ambient: AmbientModel
    let library: LibraryModel
    @Binding var area: HouseArea?

    static let tooBigMessage = "That outline is too big for a house. Outline just the building (up to about 200 m across)."
    static let activityCaptions = [
        "Very calm — phone mostly left on a table",
        "Calm",
        "Normal",
        "Active",
        "Very active — up and about",
    ]

    private var locked: Bool { AmbientGlue.isBusy(session) }

    private var startHint: String? {
        if ambient.houseOutlineIsValid { return nil }
        return ambient.houseOutlineIsTooBig ? Self.tooBigMessage : "Outline the house with at least 3 corners first."
    }

    /// What the map draws: the outline as it's being drawn (even 1-2 corners or too big),
    /// not only a finished, valid house. Starting still requires `ambient.plan(for: .house)`.
    private var mapPreview: HouseArea? {
        guard !ambient.houseOutline.isEmpty || ambient.bedroom != nil else { return nil }
        return HouseArea(outline: ambient.houseOutline, bedroom: ambient.bedroom,
                         activityLevel: ambient.houseActivityLevel)
    }

    private var playbackBar: some View {
        AmbientPlaybackBar(session: session, kind: .house, startHint: startHint) {
            Task { await AmbientGlue.start(.house, ambient: self.ambient, session: session) }
        }
    }

    var body: some View {
        @Bindable var ambient = ambient
        VStack(spacing: 8) {
            if session.playingAmbient == nil {
                playbackBar.padding(.horizontal, 18)
            }
            List {
                if session.playingAmbient != nil {
                    Section { playbackBar.phonePlaybackListRow() }
                }
                Group {
                    Section {
                        Picker("Tool", selection: $ambient.houseTool) {
                            Text("Outline").tag(HouseTool.outline)
                            Text("Bedroom").tag(HouseTool.bedroom)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(ambient.houseTool == .bedroom ? "Touch and hold inside the house to place the bedroom"
                             : "Touch and hold around the house to outline it")
                            .font(.headline)
                        Text(outlineHelp).font(.callout).foregroundStyle(.secondary)
                        if ambient.houseOutlineIsTooBig {
                            Label(Self.tooBigMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(ParrotPalette.warning)
                        }
                        HStack {
                            Button {
                                ambient.undoCorner()
                            } label: {
                                Label("Undo last corner", systemImage: "arrow.uturn.backward")
                            }
                            .disabled(ambient.houseOutline.isEmpty)
                            Spacer()
                            Button("Clear", role: .destructive) { ambient.clearHouse() }
                                .disabled(ambient.houseOutline.isEmpty && ambient.bedroom == nil)
                        }
                        .buttonStyle(.borderless)
                    }
                    .listRowBackground(Color.phoneSheetCard)
                    activitySection
                    bedroomSection
                    AmbientSavedSection(library: library, kind: .house, items: library.houses,
                                        current: ambient.houseArea.map(SavedItem.Content.house),
                                        defaultName: "House, \(Date.now.formatted(date: .abbreviated, time: .omitted))",
                                        locked: locked) { item in
                        if case let .house(loaded) = item.content { ambient.load(loaded) }
                    }
                }
                .disabled(locked)
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(13)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .phoneTabBarScrollClearance()
        }
        .onAppear {
            AmbientGlue.wireLoading(ambient: ambient, library: library, session: session)
            area = mapPreview
        }
        .onChange(of: mapPreview) { _, new in area = new }
    }

    private var outlineHelp: String {
        switch ambient.houseOutline.count {
        case 0: "Add a corner each time you drop a pin. You need at least 3."
        case 1, 2: "Keep adding corners. You need at least 3."
        default: "\(ambient.houseOutline.count) corners. They’ll move around slowly inside this outline."
        }
    }

    private var activitySection: some View {
        Section {
            HStack(spacing: 4) {
                ForEach(HouseArea.activityRange, id: \.self) { level in
                    Button {
                        ambient.setHouseActivity(level)
                    } label: {
                        Image(systemName: level <= ambient.houseActivityLevel ? "circle.fill" : "circle")
                            .foregroundStyle(level <= ambient.houseActivityLevel ? Color.accentColor : Color.secondary)
                            .frame(minWidth: 44, minHeight: 36)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Activity level \(level) of 5")
                    .accessibilityAddTraits(level == ambient.houseActivityLevel ? .isSelected : [])
                }
            }
            Text(Self.activityCaptions[ambient.houseActivityLevel - 1]).font(.callout).foregroundStyle(.secondary)
            Text("At night it barely moves.").font(.caption).foregroundStyle(.secondary)
        } header: {
            Label("Activity level", systemImage: "figure.walk")
        }
        .listRowBackground(Color.phoneSheetCard)
    }

    private var bedroomSection: some View {
        Section {
            Text("At night they stay here.").font(.callout).foregroundStyle(.secondary)
            if ambient.houseTool == .bedroom {
                HStack {
                    Label("Drop a pin inside the outline", systemImage: "bed.double.fill").font(.callout)
                    Spacer()
                    Button("Cancel") { ambient.houseTool = .outline }.buttonStyle(.borderless)
                }
            } else {
                HStack {
                    Button {
                        ambient.houseTool = .bedroom
                    } label: {
                        Label(ambient.bedroom == nil ? "Bedroom" : "Move bedroom", systemImage: "bed.double.fill")
                    }
                    Spacer()
                    if ambient.bedroom != nil {
                        Button("Remove", role: .destructive) { ambient.removeBedroom() }
                    }
                }
                .buttonStyle(.borderless)
            }
            if ambient.bedroomIsOutside {
                Label("The bedroom is outside the outline. Move it inside the house.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(ParrotPalette.warning)
            }
        } header: {
            Label("Bedroom (optional)", systemImage: "bed.double")
        }
        .listRowBackground(Color.phoneSheetCard)
    }
}
