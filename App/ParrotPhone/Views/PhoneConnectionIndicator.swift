import SwiftUI

enum PhoneConnectionIndicatorStatus: Equatable {
    case disconnected, ready, uncertain, active

    init(isConnected: Bool, isLocationUncertain: Bool, isFaking: Bool, hasPlayback: Bool) {
        if !isConnected {
            self = .disconnected
        } else if isLocationUncertain {
            self = .uncertain
        } else if isFaking || hasPlayback {
            self = .active
        } else {
            self = .ready
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .disconnected: "No iPhone connected"
        case .ready: "iPhone connected and ready"
        case .uncertain: "iPhone location uncertain"
        case .active: "iPhone using simulated location"
        }
    }

    var tint: Color {
        switch self {
        case .disconnected: ParrotPalette.danger
        case .ready, .active: ParrotPalette.accent
        case .uncertain: ParrotPalette.warning
        }
    }
}

struct PhoneConnectionIndicator: View {
    let status: PhoneConnectionIndicatorStatus
    let onSetup: () -> Void

    var body: some View {
        if status == .disconnected {
            Button(action: onSetup) { icon }
                .buttonStyle(.plain)
                .accessibilityLabel(status.accessibilityLabel)
                .accessibilityHint("Opens Setup")
        } else {
            icon
                .accessibilityLabel(status.accessibilityLabel)
        }
    }

    private var icon: some View {
        Image(systemName: status == .disconnected ? "iphone.slash" : "iphone.gen3")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(status == .active ? .white : status.tint)
            .frame(width: 32, height: 32)
            .background {
                if status == .active {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(status.tint)
                        .shadow(color: status.tint.opacity(0.35), radius: 4)
                }
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
    }
}
