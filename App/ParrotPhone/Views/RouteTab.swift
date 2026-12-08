import ParrotCore
import SwiftUI

struct RouteTab: View {
    let session: PhoneSession
    let library: LibraryModel

    let draft: PhoneRouteDraft
    let onPlaybackButtonsFrameChange: (CGRect?) -> Void
    let onListFrameChange: (CGRect) -> Void
    @State private var editMode: EditMode = .inactive

    /// The draft is owned by PhoneRootView so it survives switching tabs.
    static func makeDraft(for session: PhoneSession) -> PhoneRouteDraft {
        PhoneRouteDraft(
            canEdit: { PhoneRouteDraft.canEdit(session) },
            canPlan: { session.settings.realRoadsChoice != nil },
            planner: { mode, points throws(ParrotError) in try await session.planRoute(mode: mode, waypoints: points) }
        )
    }

    private var canEdit: Bool { PhoneRouteDraft.canEdit(session) }

    private var needsRoadsChoice: Bool {
        draft.waypoints.count >= 2 && session.settings.realRoadsChoice == nil && session.playingRoute == nil
    }

    private var header: some View {
        RouteHeader(session: session, draft: draft, settings: requestedSettings,
                    changeSpeedPercent: changePlayingSpeedPercent,
                    onPlaybackButtonsFrameChange: onPlaybackButtonsFrameChange)
    }

    var body: some View {
        VStack(spacing: 8) {
            if !needsRoadsChoice && session.playingRoute == nil {
                header.padding(.horizontal, 18)
            }
            List {
                if session.playingRoute != nil {
                    Section { header.phonePlaybackListRow() }
                } else if needsRoadsChoice {
                    Section { header }
                        .listRowBackground(Color.phoneSheetCard)
                }
                modeSection
                pointsSection
                RouteSavedSection(session: session, library: library, draft: draft)
                optionsSection
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(13)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .environment(\.editMode, $editMode)
            .phoneTabBarScrollClearance()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                onListFrameChange(frame)
            }
        }
    }

    private var requestedSettings: MovementSettings {
        var result = draft.movement
        result.speedPercent = draft.speedPercent
        result.signal = session.settings.preferredSignal
        return result
    }

    // MARK: Travel mode

    /// Its own section above the points, so it reads as "how you travel" rather than part of the list.
    private var modeSection: some View {
        @Bindable var draft = draft
        return Section {
            Picker("Travel mode", selection: $draft.mode) {
                ForEach(TravelMode.allCases, id: \.self) { mode in
                    Label(mode.title, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!canEdit)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    // MARK: Points

    private var pointsSection: some View {
        @Bindable var draft = draft
        return Section {
            if draft.waypoints.isEmpty {
                Text("Touch and hold the map to add points. Add a starting point and a destination. You can add stops along the way.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(draft.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                    waypointRow(waypoint, index: index)
                }
                .onMove { draft.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { draft.remove(atOffsets: $0) }
                .deleteDisabled(!canEdit)
                .moveDisabled(!canEdit)
            }
            if let notice = draft.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Label("Points", systemImage: "mappin.and.ellipse")
                Spacer()
                if draft.waypoints.count > 1 {
                    Button(editMode.isEditing ? "Done" : "Reorder") {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    }
                    .textCase(nil)
                    .disabled(!canEdit)
                }
                if !draft.waypoints.isEmpty {
                    Button("Clear points", role: .destructive) { draft.clear() }
                        .textCase(nil)
                        .disabled(!canEdit)
                }
            }
        }
        .listRowBackground(Color.phoneSheetCard)
    }

    private func waypointRow(_ waypoint: PhoneRouteWaypoint, index: Int) -> some View {
        HStack(spacing: 10) {
            Text(index + 1, format: .number)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 22, minHeight: 22)
                .background(draft.mode.color, in: Circle())
                .accessibilityLabel("Point \(index + 1)")
            VStack(alignment: .leading, spacing: 2) {
                Text(waypoint.name).lineLimit(1)
                Text(waypoint.coordinate.displayText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityAction(named: "Move up") { draft.move(waypoint.id, by: -1) }
        .accessibilityAction(named: "Move down") { draft.move(waypoint.id, by: 1) }
        .accessibilityAction(named: "Remove point") { draft.remove(atOffsets: IndexSet(integer: index)) }
    }

    // MARK: Options

    private var optionsSection: some View {
        @Bindable var draft = draft
        return Section {
            Toggle("Follow real roads (uses OpenStreetMap)", isOn: Binding(
                get: { session.settings.followRealRoads },
                set: { session.settings.followRealRoads = $0 }
            ))
            .disabled(!canEdit)
            Picker("Repeat", selection: $draft.movement.repeatMode) {
                Text("Once").tag(RepeatMode.once)
                Text("Loop").tag(RepeatMode.loop)
                Text("There and back").tag(RepeatMode.backAndForth)
            }
            .disabled(!canEdit)
            Toggle("Realistic GPS wobble", isOn: $draft.movement.gpsWobble)
                .disabled(!canEdit)
            if session.settings.advancedControls, canEdit {
                HStack {
                    Text("Speed")
                    Spacer()
                    PhoneSpeedPercentControl(percent: draft.speedPercent, changePercent: changeDraftSpeedPercent)
                }
            }
        } header: {
            Label("Options", systemImage: "slider.horizontal.3")
        } footer: {
            if session.settings.followRealRoads {
                Text("Parrot sends your route points and travel mode to the Valhalla server at valhalla1.openstreetmap.de to follow real roads. Turn this off to keep route planning on this iPhone.")
            }
        }
        .listRowBackground(Color.phoneSheetCard)
    }

    private func changePlayingSpeedPercent(_ delta: Int) {
        guard session.playingRoute != nil, session.canAdjustPlaybackMovement else { return }
        session.setSpeedPercent(session.movement.speedPercent + delta)
    }

    private func changeDraftSpeedPercent(_ delta: Int) {
        guard session.settings.advancedControls, canEdit else { return }
        let range = MovementSettings.speedPercentRange
        draft.speedPercent = min(range.upperBound, max(range.lowerBound, draft.speedPercent + delta))
    }
}

extension PhoneRouteDraft {
    /// Editing is blocked while any session plays or the phone is busy restoring.
    static func canEdit(_ session: PhoneSession) -> Bool {
        session.playingRoute == nil && session.playingAmbient == nil && !session.isRestoring && !session.isRunningCommand
    }
}
