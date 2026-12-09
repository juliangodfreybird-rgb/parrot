import ParrotCore
import SwiftUI

struct PhonePlaybackHUD: View {
    let session: PhoneSession
    let changeSpeedPercent: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                HUDSpeedReadout(speed: session.sample?.speedMps,
                                limit: session.sample?.speedLimitMps,
                                source: session.speedLimitSource,
                                units: session.settings.unit == .mph ? .miles : .kilometers,
                                font: .title3) {
                    EmptyView()
                }
                Divider().frame(height: 28)
                HUDSignalReadout(level: session.sample?.signalLevel, lagging: session.sample?.lagging == true)
                Spacer(minLength: 0)
                HUDTrafficStop(redLight: session.isStoppedAtRedLight, stopSign: session.isStoppedAtStopSign)
            }
            if session.settings.advancedControls, session.canAdjustPlaybackMovement {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        percentControl
                        Spacer(minLength: 0)
                        signalControl
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        percentControl
                        signalControl
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var percentControl: some View {
        VStack(spacing: 0) {
            PhoneSpeedPercentControl(percent: session.movement.speedPercent, changePercent: changeSpeedPercent)
            Text("% of automatic speed")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .fixedSize()
    }

    private var signalControl: some View {
        HUDSignalControl(setting: session.movement.signal, setSignal: session.setSignal,
                         barWidth: 26, height: 34)
    }
}

struct PhoneSpeedPercentControl: View {
    let percent: Int
    let changePercent: (Int) -> Void

    var body: some View {
        let range = MovementSettings.speedPercentRange
        HStack(spacing: 2) {
            PhonePercentButton(symbol: "minus", label: "Lower speed", enabled: percent > range.lowerBound) {
                changePercent(-$0)
            }
            Text(percent.formatted(.number) + "%")
                .font(.callout.weight(.semibold).monospacedDigit())
                .frame(minWidth: 42)
                .accessibilityLabel("\(percent)% of automatic speed")
            PhonePercentButton(symbol: "plus", label: "Raise speed", enabled: percent < range.upperBound) {
                changePercent($0)
            }
        }
        .fixedSize()
    }
}

private struct PhonePercentButton: View {
    let symbol: String
    let label: String
    let enabled: Bool
    let step: (Int) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
    @GestureState private var touching = false
    @State private var pressing = false
    @State private var repeated = false
    @State private var started: ContinuousClock.Instant?
    @State private var repeatTask: Task<Void, Never>?

    private var canPress: Bool { enabled && isEnabled && scenePhase == .active }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(pressing ? ParrotPalette.joystickPressed : ParrotPalette.joystick, in: Circle())
            .opacity(canPress ? 1 : 0.4)
            .frame(width: 40, height: 40)
            .contentShape(Rectangle())
            .gesture(press, including: canPress ? .all : .none)
            .onChange(of: touching) { _, touching in
                if !touching { endPress() }
            }
            .onChange(of: canPress) { _, enabled in
                if !enabled { endPress() }
            }
            .onDisappear(perform: endPress)
            .accessibilityRepresentation {
                Button(label) { step(1) }
                    .disabled(!canPress)
            }
    }

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { value in
                guard canPress else { return }
                if started == nil { beginPress() }
                if !contains(value.location) { cancelRepeat() }
            }
            .onEnded { value in
                let tap = canPress && pressing && !repeated && contains(value.location)
                endPress()
                if tap { step(1) }
            }
    }

    private func contains(_ location: CGPoint) -> Bool {
        CGRect(x: 0, y: 0, width: 40, height: 40).contains(location)
    }

    private func beginPress() {
        let now = ContinuousClock.now
        started = now
        repeated = false
        pressing = true
        repeatTask = Task {
            do {
                try await Task.sleep(for: PercentRepeat.initialDelay)
                while !Task.isCancelled {
                    repeated = true
                    let next = PercentRepeat.step(after: now.duration(to: .now))
                    step(next.amount)
                    try await Task.sleep(for: next.delay)
                }
            } catch {
                ParrotLog.failure(.ui, "PhonePlaybackHUD.beginPress", error)
                // Cancellation interrupts the repeat delay.
            }
        }
    }

    private func cancelRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
        pressing = false
    }

    private func endPress() {
        cancelRepeat()
        started = nil
    }
}

struct PhonePlanPlaybackBar: View {
    let progress: PhoneSession.AssistantProgress
    let onSkip: () -> Void
    let onEnd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(progress.step.setup.title)
                .font(.callout.weight(.semibold))
            Text("Step \(progress.number) of \(progress.count)")
                .font(.subheadline)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(timeLeft)
                    .font(.footnote.monospacedDigit())
            }
            Text("Up next: \(progress.next ?? "Plan ends")")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { controls.fixedSize(horizontal: true, vertical: false) }
                VStack(alignment: .leading) { controls }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var controls: some View {
        Group {
            Button("Skip to next step", action: onSkip)
                .disabled(progress.next == nil)
            Button("End plan", role: .destructive, action: onEnd)
        }
    }

    private var timeLeft: String {
        if let deadline = progress.deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let seconds = max(0, remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0))
            return "\(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))) left"
        }
        if let estimate = progress.estimatedSeconds {
            let seconds = Duration.seconds(max(0, ceil(estimate)))
            let time = seconds.formatted(.time(pattern: .hourMinuteSecond))
            return progress.isConnecting ? "Connecting · About \(time) left" : "About \(time) left"
        }
        return progress.isConnecting ? "Planning the connection…" : "Starting…"
    }
}
