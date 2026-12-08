import ParrotCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Every colour used by both Parrot apps lives here, so Mac and iPhone always match.
enum ParrotPalette {
    /// Parrot's own teal from the AccentColor asset (identical in both apps).
    /// Not `Color.accentColor`: on the Mac that follows the user's system accent instead.
    static let accent = Color("AccentColor")

    // Semantic colours
    static let warning = Color.orange
    static let danger = Color.red
    static let success = Color.green
    static let favorite = Color.yellow
    static let preview = Color.blue
    static let activity = Color.pink

    // Map overlays
    static let parkPath = Color.purple
    static let houseOutline = Color.orange
    static let houseFill = Color.orange.opacity(0.22)
    static let bedroom = Color.purple
    static let phoneConfirmed = Color.indigo
    static let phoneUncertain = Color.orange
    static let markerRing = Color.white

    // Signal colours (weak / very weak)
    static let signalWeak = Color(red: 0.92, green: 0.62, blue: 0.16)
    static let signalVeryWeak = Color(red: 0.81, green: 0.25, blue: 0.30)

    // Joystick
    /// Parrot's logo orange (#D63E27)
    static let parrotOrange = Color(red: 0xD6/255, green: 0x3E/255, blue: 0x27/255)
    static let joystickRGB = (red: 0.42, green: 0.74, blue: 0.98)
    static let joystickPressedRGB = (red: 0.27, green: 0.60, blue: 0.90)
    static let joystick = Color(red: joystickRGB.red, green: joystickRGB.green, blue: joystickRGB.blue)
    static let joystickPressed = Color(red: joystickPressedRGB.red, green: joystickPressedRGB.green,
                                       blue: joystickPressedRGB.blue)
}

extension TravelMode {
    var color: Color {
        switch self {
        case .walk: .teal
        case .bike: .indigo
        case .drive: .orange
        }
    }
}

extension SignalLevel {
    /// Tint for the signal bars indicator.
    var indicatorColor: Color {
        switch self {
        case .four, .three: .primary
        case .two: ParrotPalette.warning
        case .one: ParrotPalette.danger
        }
    }

    /// Colour of a route line segment at this signal level.
    func mapColor(for mode: TravelMode) -> Color {
        switch self {
        case .four: mode.color
        case .three: mode.color.mixedWithWhite(0.4)
        case .two: ParrotPalette.signalWeak
        case .one: ParrotPalette.signalVeryWeak
        }
    }
}

private extension Color {
    func mixedWithWhite(_ amount: Double) -> Color {
        #if canImport(AppKit)
        guard let rgb = NSColor(self).usingColorSpace(.deviceRGB) else { return opacity(0.65) }
        let (r, g, b) = (rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
        return Color(red: r * (1 - amount) + amount,
                     green: g * (1 - amount) + amount,
                     blue: b * (1 - amount) + amount)
        #else
        // Resolved per appearance so light and dark mode each blend their own variant.
        let base = UIColor(self)
        return Color(UIColor { traits in
            var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
            guard base.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a) else {
                return base.withAlphaComponent(0.65)
            }
            return UIColor(red: r * (1 - amount) + amount, green: g * (1 - amount) + amount,
                           blue: b * (1 - amount) + amount, alpha: 1)
        })
        #endif
    }
}
