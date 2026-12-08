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

    @Test func rejectsLiftedOrInteractiveSamples() {
        #expect(CollapsedPlaybackDetent.acceptsSample(
            requestedHeight: 120, presentedHeight: 121, top: 36, mid: 12, isDragging: false
        ))
        #expect(!CollapsedPlaybackDetent.acceptsSample(
            requestedHeight: 120, presentedHeight: 121.01, top: 12, mid: 12, isDragging: false
        ))
        #expect(!CollapsedPlaybackDetent.acceptsSample(
            requestedHeight: 120, presentedHeight: 120, top: 36.01, mid: 12, isDragging: false
        ))
        #expect(!CollapsedPlaybackDetent.acceptsSample(
            requestedHeight: 120, presentedHeight: 120, top: 12, mid: 12, isDragging: true
        ))
    }

    @Test func idleMatchesTopAndBottomGaps() {
        #expect(CollapsedPlaybackDetent.idleCorrection(detent: 100, top: 30, bottom: 12, adjustment: 0) == 82)
        #expect(CollapsedPlaybackDetent.idleCorrection(detent: 100, top: 5, bottom: 12, adjustment: 0) == 107)
        #expect(CollapsedPlaybackDetent.idleCorrection(detent: 100, top: 12.4, bottom: 12, adjustment: 0) == nil)
        #expect(CollapsedPlaybackDetent.idleCorrection(detent: 100, top: 12, bottom: 12, adjustment: 3) == 103)
        #expect(CollapsedPlaybackDetent.idleCorrection(detent: 1, top: 30, bottom: 12, adjustment: 0) == nil)
    }

    @Test func idleRejectsLiftedOrInteractiveSamples() {
        #expect(CollapsedPlaybackDetent.acceptsIdleSample(
            requestedHeight: 100, presentedHeight: 101, top: 40, bottom: 12, isDragging: false))
        #expect(!CollapsedPlaybackDetent.acceptsIdleSample(
            requestedHeight: 100, presentedHeight: 101.5, top: 12, bottom: 12, isDragging: false))
        #expect(!CollapsedPlaybackDetent.acceptsIdleSample(
            requestedHeight: 100, presentedHeight: 100, top: 12, bottom: -1, isDragging: false))
        #expect(!CollapsedPlaybackDetent.acceptsIdleSample(
            requestedHeight: 100, presentedHeight: 100, top: 90, bottom: 12, isDragging: false))
        #expect(!CollapsedPlaybackDetent.acceptsIdleSample(
            requestedHeight: 100, presentedHeight: 100, top: 12, bottom: 12, isDragging: true))
    }
}
