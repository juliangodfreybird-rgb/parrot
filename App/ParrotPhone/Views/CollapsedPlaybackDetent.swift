import Foundation

enum CollapsedPlaybackDetent {
    static func acceptsSample(
        requestedHeight: CGFloat, presentedHeight: CGFloat, top: CGFloat, mid: CGFloat, isDragging: Bool
    ) -> Bool {
        !isDragging && abs(presentedHeight - requestedHeight) <= 1 && hasPlausibleGaps(top: top, mid: mid)
    }

    static func hasPlausibleGaps(top: CGFloat, mid: CGFloat) -> Bool {
        mid >= 0 && top <= mid + 24
    }

    static func correction(detent: CGFloat, top: CGFloat, mid: CGFloat, adjustment: CGFloat) -> CGFloat? {
        let difference = mid + adjustment - top
        guard abs(difference) > 0.5 else { return nil }
        let corrected = max(1, ((detent + difference) * 4).rounded() / 4)
        return corrected == detent ? nil : corrected
    }

    /// Idle: the capsule's top gap should equal its bottom gap (sheet-local, to the sheet's visible bottom).
    static func hasPlausibleIdleGaps(top: CGFloat, bottom: CGFloat) -> Bool {
        top >= 0 && bottom >= 0 && top <= bottom + 64
    }

    static func acceptsIdleSample(
        requestedHeight: CGFloat, inset: CGFloat = 0, presentedHeight: CGFloat, top: CGFloat, bottom: CGFloat, isDragging: Bool
    ) -> Bool {
        // A short sheet may present with or without the bottom safe area; either is a settled layout.
        let matches = abs(presentedHeight - requestedHeight) <= 1 || abs(presentedHeight - requestedHeight - inset) <= 1
        return !isDragging && matches && hasPlausibleIdleGaps(top: top, bottom: bottom)
    }

    static func idleCorrection(detent: CGFloat, top: CGFloat, bottom: CGFloat, adjustment: CGFloat) -> CGFloat? {
        correction(detent: detent, top: top, mid: bottom, adjustment: adjustment)
    }
}
