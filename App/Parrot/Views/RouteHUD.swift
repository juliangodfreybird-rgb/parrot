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
                if mode == .drive, route.isStoppedAtRedLight {
                    Label("Red light", systemImage: "circle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                } else if route.isStoppedAtStopSign {
                    Label("Stop sign", systemImage: "octagon.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                }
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
        case .house: (symbol, color) = ("house.fill", .orange)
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
        HStack(spacing: 8) {
            if mode == .drive {
                if let limit = route.sample?.speedLimitMps {
                    SpeedLimitSign(metersPerSecond: limit, units: route.units, source: route.speedLimitSource ?? .estimated)
                }
            } else {
                Image(systemName: mode.symbol)
                    .font(.title3)
                    .foregroundStyle(mode.color)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 0) {
                if let speed = route.sample?.speedMps {
                    Text(route.units.speed(speed), format: .number.precision(.fractionLength(0...1)))
                        .contentTransition(.numericText())
                } else {
                    Text("—")
                }
                Text(route.units.speedLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .font((compact ? Font.title2 : .title).weight(.semibold).monospacedDigit())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Live speed")
            .accessibilityValue(route.sample.map {
                "\(route.units.speed($0.speedMps).formatted(.number.precision(.fractionLength(0...1)))) \(route.units.speedLabel)"
            } ?? "Waiting")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var signalReadout: some View {
        let level = route.sample?.signalLevel
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(SignalLevel.allCases) { bar in
                    barShape(bar, filled: level.map { bar <= $0 } ?? false)
                }
            }
            Text(level?.label ?? "Signal")
                .font(.caption.weight(.medium))
            if route.sample?.lagging == true {
                LagIndicator()
            }
        }
        .foregroundStyle(level?.indicatorColor ?? .secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(level?.label ?? "Waiting for signal")\(route.sample?.lagging == true ? ", lagging" : "")")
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
        let manualLevel = if case let .manual(level) = route.signalSetting { level } else { nil as SignalLevel? }
        return HStack(spacing: 1) {
            Button {
                route.setSignal(.auto)
            } label: {
                Text("Auto")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .frame(height: 23)
                    .background(manualLevel == nil ? Color.accentColor.opacity(0.19) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Automatic signal")
            .accessibilityAddTraits(manualLevel == nil ? .isSelected : [])

            Divider().frame(height: 13).padding(.horizontal, 2)

            HStack(alignment: .bottom, spacing: 0) {
                ForEach(SignalLevel.allCases) { bar in
                    Button {
                        route.setSignal(.manual(bar))
                    } label: {
                        barShape(bar, filled: manualLevel.map { bar <= $0 } ?? false)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 13, height: 23, alignment: .bottom)
                            .padding(.bottom, 4)
                            .contentShape(Rectangle())
                    }
                    .help(bar.label)
                    .accessibilityLabel(bar.label)
                    .accessibilityAddTraits(manualLevel == bar ? .isSelected : [])
                }
            }
        }
        .buttonStyle(.plain)
        .padding(2)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        .fixedSize()
    }

    private func barShape(_ bar: SignalLevel, filled: Bool) -> some View {
        RoundedRectangle(cornerRadius: 1.25)
            .opacity(filled ? 1 : 0.23)
            .frame(width: 5, height: CGFloat(3 + bar.rawValue * 3))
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
        static let fill = NSColor(calibratedRed: 0.42, green: 0.74, blue: 0.98, alpha: 1)
        static let pressedFill = NSColor(calibratedRed: 0.27, green: 0.60, blue: 0.90, alpha: 1)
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
                try? await Task.sleep(for: .milliseconds(350))
                while let self, !Task.isCancelled {
                    repeated = true
                    let held = start.duration(to: .now)
                    step?(held >= .seconds(2) ? 3 : 1)
                    let delay = if held >= .seconds(2) {
                        25
                    } else if held >= .seconds(1) {
                        70
                    } else {
                        160
                    }
                    try? await Task.sleep(for: .milliseconds(delay))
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

private struct SpeedLimitSign: View {
    let metersPerSecond: Double
    let units: RouteUnits
    let source: SpeedLimitSource

    var body: some View {
        let increment = source == .estimated ? (units == .miles ? 5.0 : 10.0) : 1
        let limit = (units.speed(metersPerSecond) / increment).rounded() * increment
        let caption = source == .posted ? "Posted limit (OpenStreetMap)" : "Estimated limit"
        VStack(spacing: 2) {
            sign(value: limit)
                .foregroundStyle(.black)
            Text(source == .posted ? "Posted" : "Estimated")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .help(caption)
        .accessibilityLabel("\(caption), \(limit.formatted(.number)) \(units.speedLabel)")
    }

    @ViewBuilder
    private func sign(value: Double) -> some View {
        if units == .miles {
            // US regulatory sign (MUTCD R2-1): tall white panel, thick inset black
            // border with rounded corners, "SPEED / LIMIT" stacked over a big number.
            VStack(spacing: 0) {
                Text("SPEED")
                    .font(.system(size: 8, weight: .semibold).width(.condensed))
                Text("LIMIT")
                    .font(.system(size: 8, weight: .semibold).width(.condensed))
                Text(value, format: .number.precision(.fractionLength(0)))
                    .font(.system(size: 21, weight: .heavy).width(.condensed))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(.top, 1)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(width: 44, height: 60)
            .background(.white, in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 3).inset(by: 2.5).strokeBorder(.black, lineWidth: 1.8)
            }
            .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
        } else {
            Text(value, format: .number.precision(.fractionLength(0)))
                .font(.system(size: 15, weight: .black, design: .monospaced))
                .frame(width: 35, height: 35)
                .background(.white, in: Circle())
                .overlay { Circle().strokeBorder(.red, lineWidth: 3) }
        }
    }
}

private struct LagIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Label {
            Text("Lagging")
        } icon: {
            Circle()
                .fill(.orange)
                .frame(width: 5, height: 5)
                .opacity(pulsing ? 0.35 : 1)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .onChange(of: reduceMotion, initial: true) { _, reduced in
            withAnimation(reduced ? nil : .easeInOut(duration: 0.65).repeatForever()) {
                pulsing = !reduced
            }
        }
    }
}

extension SignalLevel {
    var label: String {
        switch self {
        case .four: "Strong signal"
        case .three: "Good signal"
        case .two: "Weak signal"
        case .one: "Very weak signal"
        }
    }

    var indicatorColor: Color {
        switch self {
        case .four, .three: .primary
        case .two: .orange
        case .one: .red
        }
    }

    func mapColor(for mode: TravelMode) -> Color {
        switch self {
        case .four: mode.color
        case .three: mode.color.mixWithWhite
        case .two: Color(red: 0.92, green: 0.62, blue: 0.16)
        case .one: Color(red: 0.81, green: 0.25, blue: 0.30)
        }
    }
}

private extension Color {
    var mixWithWhite: Color {
        let rgb = NSColor(self).usingColorSpace(.deviceRGB)
        guard let rgb else { return opacity(0.65) }
        let white = 0.4
        return Color(red: rgb.redComponent * (1 - white) + white,
                     green: rgb.greenComponent * (1 - white) + white,
                     blue: rgb.blueComponent * (1 - white) + white)
    }
}
