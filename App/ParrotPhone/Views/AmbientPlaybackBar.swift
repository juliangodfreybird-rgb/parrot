import ParrotCore
import SwiftUI

/// Start / Pause / Stop for Wander and House, shared by both tabs.
struct AmbientPlaybackBar: View {
    let session: PhoneSession
    let kind: AmbientKind
    let startHint: String?
    let onStart: () -> Void

    private var isPaused: Bool {
        if case .paused = session.state { return true }
        return false
    }

    private var playing: Bool { session.playingAmbient != nil }

    private var canStart: Bool {
        startHint == nil && session.isConnected && !session.isRestoring && session.teleportDestination == nil
            && session.goHomePhase == .idle && !AmbientGlue.isBusy(session)
    }

    private var hint: String? {
        if let startHint { return startHint }
        if !session.isConnected { return "Connect your iPhone in Setup to start." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if playing {
                Text(session.ambientActivity?.description ?? "Starting…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                PhonePlaybackHUD(session: session) { delta in
                    session.setSpeedPercent(session.movement.speedPercent + delta)
                }
                HStack {
                    Button {
                        Task { isPaused ? await session.resume() : await session.pause() }
                    } label: {
                        Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                            .frame(maxWidth: .infinity, minHeight: 25)
                    }
                    .buttonStyle(.bordered)
                    Button(role: .destructive) {
                        Task { await session.stop() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity, minHeight: 25)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                if case let .failed(error) = session.state {
                    Text(error.message).font(.callout).foregroundStyle(.secondary)
                }
                Button(action: onStart) {
                    Label(kind == .wander ? "Start wandering" : "Start house", systemImage: "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 25)
                }
                .buttonStyle(ParrotPrimaryButtonStyle())
                .disabled(!canStart)
                if let hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .controlSize(.large)
    }
}
