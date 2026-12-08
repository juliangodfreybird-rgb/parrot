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
}
