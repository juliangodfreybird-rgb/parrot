import ParrotCore
import SwiftUI

struct FloatingJoystick: View {
    @Bindable var session: PhoneSession
    @Binding var expanded: Bool
    @Binding var turbo: Bool
    let sizing: Sizing
    @State private var thumb = CGSize.zero
    @GestureState private var dragging = false
    @Namespace private var padSpace

    nonisolated static let regularDiameter: CGFloat = 128
    nonisolated static let expandedDiameter: CGFloat = 230

    nonisolated static let speedColumnWidth: CGFloat = 86

    struct Sizing {
        let compact: Bool
        let padding: CGFloat
        let controlSize: CGFloat
        let showsSpeedSlider: Bool
        let speedSliderBelow: Bool
        let sliderWidth: CGFloat
        let diameter: CGFloat

        init?(width: CGFloat, height: CGFloat, expanded: Bool, advanced: Bool) {
            guard height >= 40 else { return nil }
            let compact = height < 109
            let padding: CGFloat = compact ? 0 : 8
            let controlSize: CGFloat = compact ? min(44, height) : 44
            let controlWidth = compact ? 2 * controlSize + 40 : controlSize + 10
            let desiredDiameter = expanded ? expandedDiameter : (compact ? 36 : regularDiameter)
            let maxDiameter = min(desiredDiameter, height - 2 * padding)
            // Keep the compact pad when the sheet leaves very little height.
            let minimumDiameter: CGFloat = compact ? 36 : min(expanded ? 180 : 96, maxDiameter)
            let stickWidth = width - 2 * padding - controlWidth
            // Preserve the existing mount threshold even when Advanced is off.
            let mountDiameter: CGFloat = compact ? 36 : min(96, maxDiameter)
            guard stickWidth >= mountDiameter else { return nil }
            let columnSpacing: CGFloat = compact ? 4 : 10
            let minimumSliderWidth: CGFloat = compact ? 64 : speedColumnWidth
            let besideSliderWidth = min(speedColumnWidth, max(minimumSliderWidth, stickWidth - minimumDiameter - columnSpacing))
            let columnWidth = besideSliderWidth + columnSpacing
            let besideDiameter = min(maxDiameter, stickWidth - columnWidth)
            // Below the row, the slider and checkbox share a horizontal line.
            let speedRowHeight: CGFloat = 44
            let belowDiameter = min(maxDiameter, stickWidth, height - 2 * padding - speedRowHeight)
            let fitsBeside = besideDiameter >= mountDiameter
            let fitsBelow = belowDiameter >= max(mountDiameter, compact ? controlSize : 0)
            self.compact = compact
            self.padding = padding
            self.controlSize = controlSize
            speedSliderBelow = advanced && fitsBelow
                && (!fitsBeside || (besideDiameter < minimumDiameter && belowDiameter > besideDiameter))
            showsSpeedSlider = advanced && (fitsBeside || fitsBelow)
            if speedSliderBelow {
                diameter = belowDiameter
                sliderWidth = min(speedColumnWidth, (diameter + controlWidth - 10) / 2)
            } else {
                diameter = showsSpeedSlider ? besideDiameter : min(maxDiameter, stickWidth)
                sliderWidth = besideSliderWidth
            }
        }
    }

    var body: some View {
        let compact = sizing.compact
        let controlSize = sizing.controlSize
        VStack(alignment: .leading, spacing: 4) {
            padRow
            if sizing.speedSliderBelow {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 0) {
                        if !compact { speedReadout }
                        speedSlider.frame(height: 24)
                    }
                    if showsTurbo { turboButton }
                }
                .frame(width: sizing.diameter + (compact ? 2 * controlSize + 40 : controlSize + 10), height: 40)
            }
        }
        .padding(sizing.padding)
        .background {
            RoundedRectangle(cornerRadius: 26)
                .fill(.regularMaterial)
                .overlay { RoundedRectangle(cornerRadius: 26).strokeBorder(.white.opacity(0.4), lineWidth: 1) }
                .shadow(color: .black.opacity(0.16), radius: 9, y: 3)
                .allowsHitTesting(false)
        }
        .onChange(of: session.magnitude) { _, magnitude in
            if magnitude == 0 { thumb = .zero }
        }
    }

    private var padRow: some View {
        let compact = sizing.compact
        let controlSize = sizing.controlSize
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 5))

        return HStack(spacing: compact ? 4 : 10) {
            stick(diameter: sizing.diameter)
                .overlay(alignment: .topTrailing) {
                    if !compact { expandButton }
                }
            if compact { expandButton }
            layout {
                Menu {
                    Picker("Travel mode", selection: $session.mode) {
                        ForEach(TravelMode.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                } label: {
                    Image(systemName: session.mode.icon).frame(width: controlSize, height: controlSize)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Travel mode")
                .accessibilityValue(session.mode.title)

                Button { session.setLocked(!session.isLocked) } label: {
                    Image(systemName: session.isLocked ? "lock.fill" : "lock.open")
                        .frame(width: controlSize, height: controlSize)
                        .contentShape(Circle())
                }
                .disabled(!session.canMoveStick)
                .accessibilityLabel("Keep moving")
                .accessibilityAddTraits(session.isLocked ? .isSelected : [])
            }
            .font(.body.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(ParrotPalette.accent)
            if sizing.showsSpeedSlider && !sizing.speedSliderBelow {
                VStack(alignment: .leading, spacing: compact ? 0 : 4) {
                    if !compact { speedReadout }
                    speedSlider
                    if showsTurbo { turboButton }
                }
                .frame(width: sizing.sliderWidth)
            }
        }
    }

    private var speedReadout: some View {
        Text(session.settings.unit.format(metersPerSecond: session.currentSpeed))
            .font(.caption.monospacedDigit())
            .lineLimit(1)
    }

    private var showsTurbo: Bool { JoystickMath.supportsTurbo(mode: session.mode) }

    private var speedSlider: some View {
        Slider(value: $session.sliderFraction) { Text("Speed") }
            .tint(turbo && showsTurbo ? ParrotPalette.parrotOrange : nil)
            .frame(height: sizing.compact ? 24 : nil)
    }

    private var turboButton: some View {
        Button { turbo.toggle() } label: {
            Label("Turbo", systemImage: turbo ? "checkmark.square.fill" : "square")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: sizing.sliderWidth, height: sizing.compact ? 16 : 24, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(turbo ? ParrotPalette.parrotOrange : Color.primary)
        .accessibilityLabel("Turbo")
        .accessibilityValue(turbo ? "On" : "Off")
        .accessibilityHint("Raises joystick top speed to 10 mph")
    }

    private func stick(diameter: CGFloat) -> some View {
        let radius = diameter / 2
        let thumbDiameter = min(42, diameter * 0.4)
        let travel = radius - thumbDiameter / 2
        return ZStack {
            Circle().fill(ParrotPalette.accent.opacity(0.10))
            Circle().strokeBorder(ParrotPalette.accent.opacity(0.24), lineWidth: 1)
            Image(systemName: "chevron.up")
                .font(.caption2.bold())
                .foregroundStyle(ParrotPalette.accent)
                .offset(y: -radius + 11)
            Circle().fill(ParrotPalette.accent.gradient)
                .frame(width: thumbDiameter, height: thumbDiameter)
                .shadow(color: .black.opacity(0.17), radius: 3, y: 2)
                .offset(x: thumb.width * travel, y: thumb.height * travel)
        }
        .frame(width: diameter, height: diameter)
        .coordinateSpace(name: padSpace)
        .contentShape(.interaction, Circle())
        .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(padSpace))
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard travel > 0, session.canTrackStick else { return }
                let dx = value.location.x - radius
                let dy = value.location.y - radius
                let magnitude = JoystickMath.magnitude(dx: dx, dy: dy, radius: travel)
                let scale = max(travel, hypot(dx, dy))
                thumb = CGSize(width: dx / scale, height: dy / scale)
                session.setStick(heading: JoystickMath.heading(dx: dx, dy: dy), magnitude: magnitude)
            }
            .onEnded { _ in releaseStick() })
        .onChange(of: dragging) { _, active in
            if !active, session.magnitude > 0 { releaseStick() }
        }
        .allowsHitTesting(session.canTrackStick)
        .opacity(session.canTrackStick ? 1 : 0.45)
        .accessibilityLabel("Joystick")
        .disabled(!session.canTrackStick)
    }

    private func releaseStick() {
        if !session.isLocked { withAnimation(.spring) { thumb = .zero } }
        session.releaseStick()
    }

    private var expandButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.25)) { expanded.toggle() }
        } label: {
            Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ParrotPalette.accent)
                .frame(width: 28, height: 28)
                .background(.regularMaterial, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "Shrink joystick" : "Expand joystick")
    }
}
