import Foundation
import ParrotCore

/// The phone-side wiring between the shared Wander/House editors and the phone session.
/// Kept free of views so it can be tested directly.
@MainActor enum AmbientGlue {
    /// Wander pins land in `wanderClick`, House pins in `houseClick`; both ignored while something plays.
    @discardableResult
    static func route(pin coordinate: Coordinate, name: String = "Dropped pin", kind: AmbientKind,
                      ambient: AmbientModel, locked: Bool) -> Bool {
        guard !locked else { return false }
        let pin = MapPin(coordinate: coordinate, name: name)
        switch kind {
        case .wander: return ambient.wanderClick(pin)
        case .house: ambient.houseClick(pin); return true
        }
    }

    /// The plan to start, or nil when the setup isn't ready.
    static func plan(for kind: AmbientKind, ambient: AmbientModel, session: PhoneSession) -> AmbientPlan? {
        if kind == .wander, townNeedsRoads(ambient: ambient, session: session) { return nil }
        return ambient.plan(for: kind)
    }

    static func townNeedsRoads(ambient: AmbientModel, session: PhoneSession) -> Bool {
        ambient.wanderStyle == .town && ambient.townCache == nil && !session.settings.followRealRoads
    }

    static let townRoadsHint = "Town needs “Use real roads” — turn it on in Settings, or use Park."

    /// True while a session owns the location, so editing and loading are blocked.
    static func isBusy(_ session: PhoneSession) -> Bool {
        session.playingAmbient != nil || session.playingRoute != nil || session.hasPlayback
            || session.isRestoring || session.isRunningCommand
    }

    static func movement(_ session: PhoneSession) -> MovementSettings {
        MovementSettings(repeatMode: .once, gpsWobble: true, speedPercent: 100,
                         signal: session.settings.preferredSignal)
    }

    /// Returns true if it started.
    @discardableResult
    static func start(_ kind: AmbientKind, ambient: AmbientModel, session: PhoneSession) async -> Bool {
        guard let plan = plan(for: kind, ambient: ambient, session: session) else { return false }
        await session.startAmbient(plan: plan, settings: movement(session))
        return true
    }

    /// Saved items load only while nothing is playing; the reason shows beside the Saved list.
    static func wireLoading(ambient: AmbientModel, library: LibraryModel, session: PhoneSession) {
        ambient.loadAllowed = { [weak session] in session.map { !isBusy($0) } ?? false }
        ambient.onLoadMessage = { [weak library] in library?.reportLoad($0) }
    }
}

/// Distances and the size slider's log scale, in the phone's units.
@MainActor enum PhoneAmbientDisplay {
    private static let ratio = WanderArea.radiusRange.upperBound / WanderArea.radiusRange.lowerBound

    static func sliderPosition(for meters: Double) -> Double {
        log(AmbientModel.clampedRadius(meters) / WanderArea.radiusRange.lowerBound) / log(ratio)
    }

    static func radius(forSliderPosition position: Double) -> Double {
        let raw = WanderArea.radiusRange.lowerBound * pow(ratio, min(1, max(0, position)))
        let step: Double = raw < 500 ? 10 : raw < 2_000 ? 50 : 100
        return AmbientModel.clampedRadius((raw / step).rounded() * step)
    }

    static func size(_ meters: Double, unit: SpeedUnit) -> String {
        switch unit {
        case .kmh:
            if meters < 1_000 { return "\(Int(meters.rounded())) m" }
            return "\((meters / 1_000).formatted(.number.precision(.fractionLength(0...1)))) km"
        case .mph:
            let feet = meters * 3.28084
            if feet < 1_000 { return "\(Int((feet / 10).rounded()) * 10) ft" }
            return "\((meters / 1_609.344).formatted(.number.precision(.fractionLength(0...1)))) mi"
        }
    }
}
