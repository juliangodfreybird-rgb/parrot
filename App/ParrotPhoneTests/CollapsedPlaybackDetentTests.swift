import Testing
@testable import ParrotPhone

@Suite struct CollapsedPlaybackDetentTests {
    @Test func matchesMeasuredGapsInEitherDirection() {
        #expect(CollapsedPlaybackDetent.correction(detent: 120, top: 5, mid: 12, adjustment: 0) == 127)
        #expect(CollapsedPlaybackDetent.correction(detent: 120, top: 20, mid: 12, adjustment: 0) == 112)
    }

    @Test func preservesDebugAdjustment() {
        #expect(CollapsedPlaybackDetent.correction(detent: 120, top: 12, mid: 12, adjustment: 3) == 123)
        #expect(CollapsedPlaybackDetent.correction(detent: 123, top: 15, mid: 12, adjustment: 3) == nil)
    }

    @Test func settlesWithinToleranceAndAvoidsRepeatingAClampedHeight() {
        #expect(CollapsedPlaybackDetent.correction(detent: 120, top: 12.5, mid: 12, adjustment: 0) == nil)
        #expect(CollapsedPlaybackDetent.correction(detent: 4, top: 20, mid: 12, adjustment: 0) == 1)
        #expect(CollapsedPlaybackDetent.correction(detent: 1, top: 17, mid: 12, adjustment: 0) == nil)
    }
}
