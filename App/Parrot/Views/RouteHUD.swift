import AppKit
import ParrotCore
import SwiftUI

struct RouteHUD: View {
    let model: AppModel
    var compact = false

    private var route: RouteModel { model.route }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            if let plan = route.playingAmbient {
                ambientReadout(plan)
            } else if let mode = route.playingRoute?.mode {
                HStack(spacing: 12) {
                    speedReadout(mode: mode)
                    Divider().frame(height: 28)
                    signalReadout
                }
                HUDTrafficStop(redLight: mode == .drive && route.isStoppedAtRedLight,
                               stopSign: route.isStoppedAtStopSign)
                if route.advancedControls {
                    Divider()
                    HStack(alignment: .top, spacing: 14) {
                        percentControl
                        Spacer(minLength: 0)
                        signalControl
                    }
                }
            }
            if compact && (model.showsPhoneRouteRecovery || route.playingAmbient != nil) {
                HStack {
                    RouteStopButton(model: model)
                    if model.heldLocation != nil { RouteRestoreButton(model: model) }
                }
            }
        }
        .controlSize(.small)
        .padding(compact ? 9 : 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.2))
                .allowsHitTesting(false)
        }
    }

    private func ambientReadout(_ plan: AmbientPlan) -> some View {
        let symbol: String
        let color: Color
        switch plan {
        case let .wander(area): (symbol, color) = (area.mode.symbol, area.mode.color)
        case .house: (symbol, color) = ("house.fill", ParrotPalette.houseOutline)
        }
        return HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(ambientText)
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 230, alignment: .leading)
            Divider().frame(height: 28)
            signalReadout
        }
    }

    private var ambientText: String {
        if case .paused = route.playbackState { return "Paused" }
        guard let activity = route.ambientActivity else { return "Getting started…" }
        guard let until = activity.until, until > .now else { return activity.description }
        return "\(activity.description) · until \(until.formatted(date: .omitted, time: .shortened))"
    }

    private func speedReadout(mode: TravelMode) -> some View {
        HUDSpeedReadout(speed: route.sample?.speedMps,
                        limit: mode == .drive ? route.sample?.speedLimitMps : nil,
                        source: route.speedLimitSource, units: route.units,
                        font: compact ? .title2 : .title) {
            if mode != .drive {
                Image(systemName: mode.symbol)
                    .font(.title3)
                    .foregroundStyle(mode.color)
                    .accessibilityHidden(true)
            }
        }
    }

    private var signalReadout: some View {
        HUDSignalReadout(level: route.sample?.signalLevel, lagging: route.sample?.lagging == true)
    }

    private var percentControl: some View {
        VStack(spacing: 4) {
            let range = MovementSettings.speedPercentRange
            HStack(spacing: 4) {
                PercentButton(symbol: "minus", label: "Lower speed", enabled: route.speedPercent > range.lowerBound) {
                    route.setSpeedPercent(route.speedPercent - $0)
                }
                .frame(width: 26, height: 26)
                .clipShape(Circle())
                Text(route.speedPercent.formatted(.number) + "%")
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 42)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { route.setSpeedPercent(100) }
                    .help("Double-click to reset to 100%")
                    .accessibilityAction(named: "Reset to 100%") { route.setSpeedPercent(100) }
                PercentButton(symbol: "plus", label: "Raise speed", enabled: route.speedPercent < range.upperBound) {
                    route.setSpeedPercent(route.speedPercent + $0)
                }
                .frame(width: 26, height: 26)
                .clipShape(Circle())
            }
            Text("% of automatic speed")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    private var signalControl: some View {
        HUDSignalControl(setting: route.signalSetting, setSignal: route.setSignal)
    }

}

struct RouteStopButton: View {
    let model: AppModel

    var body: some View {
        Button {
            Task { await model.stopRoute() }
        } label: {
            Label("Stop", systemImage: "stop.fill")
                .frame(maxWidth: .infinity)
        }
        .disabled(!model.canStopRoute)
    }
}

struct RouteRestoreButton: View {
    let model: AppModel

    var body: some View {
        Button(role: .destructive) {
            Task { await model.restoreRealLocation() }
        } label: {
            Label("Restore real location", systemImage: "arrow.uturn.backward")
                .frame(maxWidth: .infinity)
        }
        .disabled(model.restoreUnavailable != nil)
    }
}

private struct PercentButton: NSViewRepresentable {
    let symbol: String
    let label: String
    let enabled: Bool
    let step: (Int) -> Void

    func makeNSView(context: Context) -> RepeatButton {
        let button = RepeatButton()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            .applying(.init(paletteColors: [.white]))
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        button.setAccessibilityLabel(label)
        button.toolTip = label
        // Light-blue circle with a white symbol (user's design).
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        button.layer?.backgroundColor = RepeatButton.fill.cgColor
        button.layer?.masksToBounds = true
        button.target = button
        button.action = #selector(RepeatButton.click)
        return button
    }

    func updateNSView(_ button: RepeatButton, context: Context) {
        button.isEnabled = enabled
        button.alphaValue = enabled ? 1 : 0.4
        if !enabled { button.endPress() }
        button.step = step
    }

    final class RepeatButton: NSButton {
        static let fill = NSColor(calibratedRed: ParrotPalette.joystickRGB.red, green: ParrotPalette.joystickRGB.green,
                                  blue: ParrotPalette.joystickRGB.blue, alpha: 1)
        static let pressedFill = NSColor(calibratedRed: ParrotPalette.joystickPressedRGB.red,
                                         green: ParrotPalette.joystickPressedRGB.green,
                                         blue: ParrotPalette.joystickPressedRGB.blue, alpha: 1)
        var step: ((Int) -> Void)?

        static let diameter: CGFloat = 26

        override var intrinsicContentSize: NSSize { NSSize(width: Self.diameter, height: Self.diameter) }

        override func layout() {
            super.layout()
            layer?.cornerCurve = .circular
            layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        }

        override func highlight(_ flag: Bool) {
            super.highlight(flag)
            layer?.backgroundColor = (flag ? Self.pressedFill : Self.fill).cgColor
        }
        private var repeatTask: Task<Void, Never>?
        private var repeated = false

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            highlight(true)
            repeated = false
            let start = ContinuousClock.now
            repeatTask = Task { [weak self] in
                await ParrotLog.optionalAsync(.ui, "RouteHUD.mouseDown", operation: { try await Task.sleep(for: PercentRepeat.initialDelay) })
                while let self, !Task.isCancelled {
                    repeated = true
                    let repeatStep = PercentRepeat.step(after: start.duration(to: .now))
                    step?(repeatStep.amount)
                    await ParrotLog.optionalAsync(.ui, "RouteHUD.mouseDown", operation: { try await Task.sleep(for: repeatStep.delay) })
                }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            if !contains(event) { endPress() }
        }

        override func mouseUp(with event: NSEvent) {
            let singleClick = repeatTask != nil && !repeated && contains(event)
            endPress()
            if singleClick { click() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { endPress() }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc func click() {
            if isEnabled { step?(1) }
        }

        func endPress() {
            repeatTask?.cancel()
            repeatTask = nil
            highlight(false)
        }

        private func contains(_ event: NSEvent) -> Bool {
            bounds.contains(convert(event.locationInWindow, from: nil))
        }
    }
}
