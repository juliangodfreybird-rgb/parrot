import ParrotCore
import SwiftUI

struct FloatingJoystick: View {
    @Bindable var session: PhoneSession
    @Binding var expanded: Bool
    let availableWidth: CGFloat
    let availableHeight: CGFloat
    @State private var thumb = CGSize.zero

    static let regularDiameter: CGFloat = 128
    static let expandedDiameter: CGFloat = 230

    var body: some View {
        let compact = availableHeight < 109
        let padding: CGFloat = compact ? 0 : 8
        let controlSize = compact ? min(44, availableHeight) : 44
        let controlWidth = compact ? 2 * controlSize + 40 : controlSize + 10
        let sliderWidth: CGFloat = session.settings.advancedControls ? 96 : 0
        let regularDiameter = compact ? 36 : Self.regularDiameter
        let diameter = min(expanded ? Self.expandedDiameter : regularDiameter, availableHeight - 2 * padding,
                           availableWidth - 2 * padding - controlWidth - sliderWidth)
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 5))

        HStack(spacing: compact ? 4 : 10) {
            stick(diameter: diameter)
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
            if session.settings.advancedControls {
                VStack(alignment: .leading, spacing: 4) {
                    if !compact {
                        Text(session.settings.unit.format(metersPerSecond: session.currentSpeed))
                            .font(.caption.monospacedDigit())
                            .lineLimit(1)
                    }
                    Slider(value: $session.sliderFraction) { Text("Speed") }
                }
                .frame(width: 86)
            }
        }
        .padding(padding)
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
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                let dx = value.location.x - radius
                let dy = value.location.y - radius
                let magnitude = JoystickMath.magnitude(dx: dx, dy: dy, radius: radius)
                let length = max(0.001, hypot(dx, dy))
                thumb = CGSize(width: dx / length * magnitude, height: dy / length * magnitude)
                session.setStick(heading: JoystickMath.heading(dx: dx, dy: dy), magnitude: magnitude)
            }
            .onEnded { _ in
                if !session.isLocked { withAnimation(.spring) { thumb = .zero } }
                session.releaseStick()
            })
        .allowsHitTesting(session.canMoveStick)
        .opacity(session.canMoveStick ? 1 : 0.45)
        .accessibilityLabel("Joystick")
        .disabled(!session.canMoveStick)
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
