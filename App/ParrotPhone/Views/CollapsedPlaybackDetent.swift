import Foundation

enum CollapsedPlaybackDetent {
    static func correction(detent: CGFloat, top: CGFloat, mid: CGFloat, adjustment: CGFloat) -> CGFloat? {
        let difference = mid + adjustment - top
        guard abs(difference) > 0.5 else { return nil }
        let corrected = max(1, ((detent + difference) * 4).rounded() / 4)
        return corrected == detent ? nil : corrected
    }
}
