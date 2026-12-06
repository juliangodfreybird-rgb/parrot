import ParrotCore
import SwiftUI

struct JoystickPanel: View {
    @Bindable var model: PhoneModel
    private let padSize: CGFloat = 130
    @State private var thumb: CGSize = .zero

    var body: some View {
        VStack(spacing: 10) {
            if model.goHomePhase == .driving {
                HStack {
                    Label("Driving home…", systemImage: "car.fill").font(.headline)
                    Spacer()
                    Button("Stop", role: .destructive) { model.stopDrive() }
                        .buttonStyle(.borderedProminent).tint(.red)
                }
            } else {
                controls
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .onChange(of: model.magnitude) { _, magnitude in
            if magnitude == 0 { thumb = .zero }
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            stick
            VStack(alignment: .leading, spacing: 10) {
                Picker("Mode", selection: $model.mode) {
                    ForEach(TravelMode.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                }.pickerStyle(.segmented)
                Text(model.currentSpeed > 0 ? model.settings.unit.format(metersPerSecond: model.currentSpeed) : "Push the stick to move")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                if model.settings.advancedControls {
                    Slider(value: $model.sliderFraction)
                    Text("Speed: \(model.settings.unit.format(metersPerSecond: JoystickMath.speed(mode: model.mode, magnitude: 1, sliderFraction: model.sliderFraction)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(get: { model.isLocked }, set: { model.setLocked($0) })) {
                    Label("Keep moving", systemImage: model.isLocked ? "lock.fill" : "lock.open")
                        .font(.subheadline)
                }.toggleStyle(.button).tint(.accentColor)
            }
        }
    }

    private var stick: some View {
        let r = padSize / 2
        return ZStack {
            Circle().fill(Color.primary.opacity(0.08))
            Circle().stroke(Color.primary.opacity(0.2), lineWidth: 1.5)
            Image(systemName: "chevron.up").font(.caption.bold()).foregroundStyle(.secondary).offset(y: -r + 12)
            Circle().fill(Color.accentColor).frame(width: 52, height: 52)
                .shadow(radius: 3).offset(thumb)
        }
        .frame(width: padSize, height: padSize)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                let dx = v.location.x - r, dy = v.location.y - r
                let m = JoystickMath.magnitude(dx: dx, dy: dy, radius: r)
                let len = max(0.001, (dx * dx + dy * dy).squareRoot())
                thumb = CGSize(width: dx / len * r * m, height: dy / len * r * m)
                model.setStick(heading: JoystickMath.heading(dx: dx, dy: dy), magnitude: m)
            }
            .onEnded { _ in
                withAnimation(.spring) { thumb = .zero }
                model.releaseStick()
            })
        .accessibilityLabel("Joystick")
    }
}
