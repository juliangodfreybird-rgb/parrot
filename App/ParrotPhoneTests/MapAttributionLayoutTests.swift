import Foundation
import Testing
@testable import ParrotPhone

@Suite struct MapAttributionLayoutTests {
    @Test func alignsLogoArtworkAndLegalWithHostBottom() {
        let logo = CGSize(width: 50, height: 39)
        let legal = CGSize(width: 29, height: 11)
        let bounds = CGRect(x: 0, y: 0, width: MapAttributionLayout.hostWidth, height: MapAttributionLayout.hostHeight)
        let frames = MapAttributionLayout.labelFrames(logo: logo, legal: legal, in: bounds)

        #expect(frames.logo.minX == bounds.minX)
        #expect(frames.legal.minX - frames.logo.maxX == 10)
        #expect(frames.legal.maxY == bounds.maxY)
        #expect(frames.logo.maxY - 13 == frames.legal.maxY)
        #expect(frames.logo.size == logo)
        #expect(frames.legal.size == legal)
    }

    @Test func preservesCameraPaddingStepsAndMediumCap() {
        #expect(MapAttributionLayout.cameraCoverage(121, collapsed: 122, medium: 410) == 122)
        #expect(MapAttributionLayout.cameraCoverage(128, collapsed: 122, medium: 410) == 130)
        #expect(MapAttributionLayout.cameraCoverage(407, collapsed: 122, medium: 410) == 410)
        #expect(MapAttributionLayout.cameraCoverage(698, collapsed: 122, medium: 410) == 410)
    }
}
