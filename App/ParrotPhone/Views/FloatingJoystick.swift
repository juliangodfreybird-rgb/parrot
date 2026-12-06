import ParrotCore
import SwiftUI

struct FloatingJoystick: View {
    @Bindable var session: PhoneSession
    @State private var thumb = CGSize.zero

    private let diameter: CGFloat = 104

    var body: some View {
        HStack(spacing: 10) {
            stick
            VStack(spacing: 5) {
                Menu {
                    Picker("Travel mode", selection: $session.mode) {
                        ForEach(TravelMode.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                } label: {
                    Image(systemName: session.mode.icon).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Travel mode")
                .accessibilityValue(session.mode.title)

                Button { session.setLocked(!session.isLocked) } label: {
                    Image(systemName: session.isLocked ? "lock.fill" : "lock.open")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Keep moving")
                .accessibilityAddTraits(session.isLocked ? .isSelected : [])
            }
            .font(.body.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(ParrotPalette.accent)
            if session.settings.advancedControls {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.settings.unit.format(metersPerSecond: session.currentSpeed))
                        .font(.caption.monospacedDigit())
                    Slider(value: $session.sliderFraction) { Text("Speed") }
                        .frame(width: 86)
                }
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
        .overlay { RoundedRectangle(cornerRadius: 26).strokeBorder(.white.opacity(0.4), lineWidth: 1) }
        .shadow(color: .black.opacity(0.16), radius: 9, y: 3)
        .onChange(of: session.magnitude) { _, magnitude in
            if magnitude == 0 { thumb = .zero }
        }
    }

    private var stick: some View {
        let radius = diameter / 2
        return ZStack {
            Circle().fill(ParrotPalette.accent.opacity(0.10))
            Circle().strokeBorder(ParrotPalette.accent.opacity(0.24), lineWidth: 1)
            Image(systemName: "chevron.up")
                .font(.caption2.bold())
                .foregroundStyle(ParrotPalette.accent)
                .offset(y: -radius + 11)
            Circle().fill(ParrotPalette.accent.gradient)
                .frame(width: 42, height: 42)
                .shadow(color: .black.opacity(0.17), radius: 3, y: 2)
                .offset(thumb)
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                let dx = value.location.x - radius
                let dy = value.location.y - radius
                let magnitude = JoystickMath.magnitude(dx: dx, dy: dy, radius: radius)
                let length = max(0.001, hypot(dx, dy))
                let travel = (radius - 17) * magnitude
                thumb = CGSize(width: dx / length * travel, height: dy / length * travel)
                session.setStick(heading: JoystickMath.heading(dx: dx, dy: dy), magnitude: magnitude)
            }
            .onEnded { _ in
                if !session.isLocked { withAnimation(.spring) { thumb = .zero } }
                session.releaseStick()
            })
        .accessibilityLabel("Joystick")
    }
}
