import ParrotCore
import SwiftUI

/// Summary plus Start / Pause / Stop. The sheet opens to medium when playback starts so these stay reachable.
struct RouteHeader: View {
    let session: PhoneSession
    let draft: PhoneRouteDraft
    let settings: MovementSettings
    let changeSpeedPercent: (Int) -> Void
    let onPlaybackButtonsFrameChange: (CGRect?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let route = session.playingRoute {
                playing(route)
            } else if draft.waypoints.count >= 2, session.settings.realRoadsChoice == nil {
                roadsChoice
            } else {
                summary
                startButton
            }
        }
    }

    private var roadsChoice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Follow real roads?").font(.headline)
            Text("To follow real roads and paths, Parrot sends your route points and travel mode to the Valhalla server at valhalla1.openstreetmap.de. It sends the calculated route shape back to the same server for speed limits and traffic controls. OpenStreetMap’s Overpass service receives only the route’s rough area (a box around it) to look up stop signs and Town streets. Apple Maps receives the Town area for places and coordinates for walking directions when Town streets are unavailable. Choose straight lines to keep route planning on this iPhone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { roadsChoiceButtons }
                VStack(alignment: .leading) { roadsChoiceButtons }
            }
        }
        .disabled(!draft.canEdit)
    }

    @ViewBuilder
    private var roadsChoiceButtons: some View {
        Button("Use real roads") { session.settings.followRealRoads = true }
            .buttonStyle(ParrotPrimaryButtonStyle())
        Button("Straight lines") { session.settings.followRealRoads = false }
            .buttonStyle(.bordered)
    }

    // MARK: Planning summary

    @ViewBuilder
    private var summary: some View {
        if draft.isPlanning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Planning your route…").foregroundStyle(.secondary)
            }
        } else if let planned = draft.plannedRoute {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label(session.settings.unit.formatDistance(meters: planned.distanceMeters),
                          systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    Spacer(minLength: 4)
                    Label(formatDuration(planned.expectedDuration), systemImage: "clock")
                        .accessibilityLabel("Estimated time \(formatDuration(planned.expectedDuration))")
                }
                .font(.callout.weight(.medium))
                if planned.source == .straightLine {
                    Text(session.settings.followRealRoads
                         ? "Couldn't reach the route planner — using straight lines"
                         : "Straight lines (real roads off)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let error = draft.planningError {
            Text(error.message).font(.callout).foregroundStyle(.secondary)
        } else if draft.waypoints.count == 1 {
            Text("Add a destination to see your route.").font(.callout).foregroundStyle(.secondary)
        } else if draft.waypoints.isEmpty {
            Text("Route").font(.headline)
        }
    }

    private var canStart: Bool {
        draft.plannedRoute != nil && !draft.isPlanning && draft.canEdit && session.isConnected
            && session.teleportDestination == nil && session.goHomePhase == .idle && !session.isRunningCommand
    }

    private var startButton: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case let .failed(error) = session.state {
                Text(error.message).font(.callout).foregroundStyle(.secondary)
            }
            Button {
                guard let route = draft.plannedRoute else { return }
                let liveOriginIndex = draft.waypoints.firstIndex(where: \.isCurrentLocation)
                Task { await session.start(route: route, settings: settings, liveOriginIndex: liveOriginIndex) }
            } label: {
                Label("Start route", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 25)
            }
            .buttonStyle(ParrotPrimaryButtonStyle())
            .disabled(!canStart)
            if !session.isConnected, draft.plannedRoute != nil {
                Text("Finish setup to start a route on this iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Playback

    private var isPaused: Bool {
        if case .paused = session.state { return true }
        return false
    }

    private func playing(_ route: PlannedRoute) -> some View {
        let sample = session.sample
        let progress = min(1, max(0, sample?.progress ?? 0))
        let remaining = route.expectedDuration * (1 - progress)
        return VStack(alignment: .leading, spacing: 8) {
            Text(activity(route)).font(.headline)
            ProgressView(value: progress).accessibilityLabel("Route progress")
            HStack {
                Text("\(clock(sample?.elapsed ?? 0)) elapsed")
                Spacer(minLength: 0)
                Text("\(clock(remaining)) left\(settings.repeatMode == .once ? "" : " this leg")")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            PhonePlaybackHUD(session: session, changeSpeedPercent: changeSpeedPercent)
            HStack {
                Button {
                    Task { if isPaused { await session.resume() } else { await session.pause() } }
                } label: {
                    Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!canPauseOrResume)
                Button(role: .destructive) {
                    Task { await session.stop() }
                } label: {
                    Label("Stop route", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                onPlaybackButtonsFrameChange(frame)
            }
            .onDisappear { onPlaybackButtonsFrameChange(nil) }
        }
    }

    private var canPauseOrResume: Bool {
        switch session.state {
        case .playing, .paused: true
        default: false
        }
    }

    private func activity(_ route: PlannedRoute) -> String {
        let name = route.mode.routeName
        return switch session.state {
        case .playing: name
        case .paused: "\(name) paused"
        case .finished: "\(name) finished"
        case .idle, .failed: "Starting route…"
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded())
            .formatted(.time(pattern: seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond))
    }
}
