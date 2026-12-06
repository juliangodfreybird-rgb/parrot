import ParrotCore
import SwiftUI

enum RouteUnits: String, CaseIterable, Identifiable {
    case kilometers, miles

    var id: Self { self }
    var speedLabel: String { self == .kilometers ? "km/h" : "mph" }

    static func forLocale(_ locale: Locale) -> Self {
        locale.measurementSystem == .metric ? .kilometers : .miles
    }

    func speed(_ metersPerSecond: Double) -> Double {
        metersPerSecond * (self == .kilometers ? 3.6 : 3600 / 1609.344)
    }
}

struct HUDSpeedReadout<ModeIcon: View>: View {
    let speed: Double?
    let limit: Double?
    let source: SpeedLimitSource?
    let units: RouteUnits
    let font: Font
    @ViewBuilder let modeIcon: () -> ModeIcon

    private static var speedFormat: FloatingPointFormatStyle<Double> {
        .number.precision(.fractionLength(0...1))
    }

    var body: some View {
        HStack(spacing: 8) {
            if let limit {
                SpeedLimitSign(metersPerSecond: limit, units: units, source: source ?? .estimated)
            } else {
                modeIcon()
            }
            VStack(alignment: .leading, spacing: 0) {
                if let speed {
                    Text(units.speed(speed), format: Self.speedFormat)
                        .contentTransition(.numericText())
                } else {
                    Text("—")
                }
                Text(units.speedLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .font(font.weight(.semibold).monospacedDigit())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Live speed")
            .accessibilityValue(speed.map {
                "\(units.speed($0).formatted(Self.speedFormat)) \(units.speedLabel)"
            } ?? "Waiting")
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct HUDSignalReadout: View {
    let level: SignalLevel?
    let lagging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(SignalLevel.allCases) { bar in
                    HUDSignalBar(level: bar, filled: level.map { bar <= $0 } ?? false)
                }
            }
            Text(level?.label ?? "Signal")
                .font(.caption.weight(.medium))
            if lagging {
                LagIndicator()
            }
        }
        .foregroundStyle(level?.indicatorColor ?? .secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(level?.label ?? "Waiting for signal")\(lagging ? ", lagging" : "")")
    }
}

struct HUDSignalControl: View {
    let setting: SignalSetting
    let setSignal: (SignalSetting) -> Void
    var barWidth: CGFloat = 13
    var height: CGFloat = 23

    var body: some View {
        let manualLevel = if case let .manual(level) = setting { level } else { nil as SignalLevel? }
        return HStack(spacing: 1) {
            Button {
                setSignal(.auto)
            } label: {
                Text("Auto")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .frame(height: height)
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
                        setSignal(.manual(bar))
                    } label: {
                        HUDSignalBar(level: bar, filled: manualLevel.map { bar <= $0 } ?? false)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: barWidth, height: height, alignment: .bottom)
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
}

struct HUDTrafficStop: View {
    let redLight: Bool
    let stopSign: Bool

    var body: some View {
        if redLight {
            Label("Red light", systemImage: "circle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ParrotPalette.danger)
        } else if stopSign {
            Label("Stop sign", systemImage: "octagon.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ParrotPalette.danger)
        }
    }
}

struct HUDSignalBar: View {
    let level: SignalLevel
    let filled: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 1.25)
            .opacity(filled ? 1 : 0.23)
            .frame(width: 5, height: CGFloat(3 + level.rawValue * 3))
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
                .overlay { Circle().strokeBorder(ParrotPalette.danger, lineWidth: 3) }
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
                .fill(ParrotPalette.warning)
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
}

enum PercentRepeat {
    static let initialDelay: Duration = .milliseconds(350)

    static func step(after held: Duration) -> (amount: Int, delay: Duration) {
        if held >= .seconds(2) { return (3, .milliseconds(25)) }
        if held >= .seconds(1) { return (1, .milliseconds(70)) }
        return (1, .milliseconds(160))
    }
}
