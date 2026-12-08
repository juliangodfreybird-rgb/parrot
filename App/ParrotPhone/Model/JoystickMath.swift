import Foundation
import ParrotCore

enum JoystickMath {
    static let deadZone = 0.08

    /// Heading in degrees clockwise from north. Screen up (negative dy) = north.
    static func heading(dx: Double, dy: Double) -> Double {
        let deg = atan2(dx, -dy) * 180 / .pi
        return deg < 0 ? deg + 360 : deg
    }

    /// Stick deflection 0...1 (clamped to the knob’s travel radius).
    static func magnitude(dx: Double, dy: Double, radius: Double) -> Double {
        guard radius > 0 else { return 0 }
        return min(1, (dx * dx + dy * dy).squareRoot() / radius)
    }

    static func clamp(_ speed: Double, mode: TravelMode) -> Double {
        min(max(speed, mode.speedRange.lowerBound), mode.speedRange.upperBound)
    }

    private static let turboTopSpeed = 4.4704 // 10 mph in meters per second.

    static func supportsTurbo(mode: TravelMode) -> Bool {
        mode.speedRange.upperBound < turboTopSpeed
    }

    static func speedRange(mode: TravelMode, turbo: Bool) -> ClosedRange<Double> {
        guard turbo, supportsTurbo(mode: mode) else { return mode.speedRange }
        return mode.speedRange.lowerBound...turboTopSpeed
    }

    static func normalSliderFraction(mode: TravelMode, turboFraction: Double) -> Double {
        let selectedSpeed = speed(mode: mode, magnitude: 1, sliderFraction: turboFraction, turbo: true)
        let range = mode.speedRange
        return (clamp(selectedSpeed, mode: mode) - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    /// Meters/second. Automatic: distance picks speed inside the mode's range.
    /// With `sliderFraction` (Advanced): the slider picks the speed; the stick only needs to be pushed.
    static func speed(mode: TravelMode, magnitude: Double, sliderFraction: Double? = nil,
                      turbo: Bool = false) -> Double {
        guard magnitude > deadZone else { return 0 }
        let r = speedRange(mode: mode, turbo: turbo)
        let f = sliderFraction.map { min(max($0, 0), 1) } ?? min(max((magnitude - deadZone) / (1 - deadZone), 0), 1)
        return min(r.upperBound, r.lowerBound + (r.upperBound - r.lowerBound) * f)
    }
}
