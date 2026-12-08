import Foundation
import Testing
@testable import ParrotPhone

@Suite struct MapAttributionLayoutTests {
    @Test func keepsEightPointGapFromCollapsedThroughExpanded() {
        let coverages: [CGFloat] = [122, 122.25, 401, 401.5, 698]
        for coverage in coverages {
            let translation = MapAttributionLayout.translation(
                mapBottom: 820, sheetCoverage: coverage, attributionBottom: 690
            )
            #expect(690 + translation == 820 - coverage - 8)
        }
    }

    @Test func preservesCameraPaddingStepsAndMediumCap() {
        #expect(MapAttributionLayout.cameraCoverage(121, collapsed: 122, medium: 410) == 122)
        #expect(MapAttributionLayout.cameraCoverage(128, collapsed: 122, medium: 410) == 130)
        #expect(MapAttributionLayout.cameraCoverage(407, collapsed: 122, medium: 410) == 410)
        #expect(MapAttributionLayout.cameraCoverage(698, collapsed: 122, medium: 410) == 410)
    }
}
