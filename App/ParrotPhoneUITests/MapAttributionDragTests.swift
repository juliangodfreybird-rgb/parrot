import XCTest

final class MapAttributionDragTests: XCTestCase {
    @MainActor
    func testAttributionFollowsPanelInBothDirections() throws {
        let app = XCUIApplication()
        app.launchEnvironment["PARROT_DEMO"] = "1"
        app.launchEnvironment["PARROT_DEMO_TAB"] = "idle"
        app.launchEnvironment["PARROT_TEST_ATTRIBUTION"] = "1"
        app.launch()

        let geometry = app.descendants(matching: .any)["attribution-panel-geometry"]
        let grabber = app.descendants(matching: .any)["phone-panel-grabber"]
        XCTAssertTrue(geometry.waitForExistence(timeout: 10))
        guard grabber.waitForExistence(timeout: 10), grabber.isHittable else {
            XCTFail("The panel grabber must be hittable at the collapsed detent")
            return
        }

        var sample = try read(geometry, screenshot: "Collapsed")
        let collapsed = sample.panelTop
        grabber.tap()
        let medium = try read(geometry, screenshot: "Medium", movedFrom: collapsed).panelTop
        grabber.tap()
        let large = try read(geometry, screenshot: "Large", movedFrom: medium).panelTop
        XCTAssertGreaterThan(collapsed - medium, 20)
        XCTAssertGreaterThan(medium - large, 20)
        grabber.tap()
        sample = try read(geometry, screenshot: "Collapsed again", movedFrom: large)
        XCTAssertEqual(sample.panelTop, collapsed, accuracy: 1)

        let transitions: [(name: String, top: CGFloat)] = [
            ("Up to medium", medium),
            ("Up to large", large),
            ("Down to medium", medium),
            ("Down to collapsed", collapsed)
        ]
        for transition in transitions {
            guard grabber.isHittable else {
                XCTFail("The panel grabber must be hittable before \(transition.name)")
                return
            }
            let center = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let delta = transition.top - sample.panelTop
            // Release beyond halfway so the grabber still has visible travel during its snap.
            let destination = center.withOffset(CGVector(dx: 0, dy: 0.72 * delta))
            center.press(forDuration: 0.05, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.2)
            let next = try read(geometry, screenshot: transition.name, movedFrom: sample.panelTop)
            XCTAssertEqual(next.panelTop, transition.top, accuracy: 1, transition.name)
            XCTAssertEqual(next.dragNumber, sample.dragNumber + 1, transition.name)
            XCTAssertGreaterThanOrEqual(next.dragSamples, 2, transition.name)
            XCTAssertGreaterThanOrEqual(next.snapSamples, 2, transition.name)
            XCTAssertGreaterThan(delta < 0 ? -next.snapDisplacement : next.snapDisplacement, 1, transition.name)
            XCTAssertLessThanOrEqual(next.worstDragGap, 1, transition.name)
            XCTAssertLessThanOrEqual(next.worstSnapGap, 1, transition.name)
            sample = next
        }
    }

    private struct Sample {
        let panelTop: CGFloat
        let legalFrame: CGRect
        let dragNumber: CGFloat
        let dragSamples: CGFloat
        let worstDragGap: CGFloat
        let worstSnapGap: CGFloat
        let snapSamples: CGFloat
        let snapDisplacement: CGFloat

        init?(value: String) {
            let fields = value.split(separator: ",").dropLast().compactMap { Double($0).map { CGFloat($0) } }
            guard fields.count == 11 else { return nil }
            panelTop = fields[0]
            legalFrame = CGRect(x: fields[1], y: fields[2], width: fields[3], height: fields[4])
            (dragNumber, dragSamples, worstDragGap) = (fields[5], fields[6], fields[7])
            (worstSnapGap, snapSamples, snapDisplacement) = (fields[8], fields[9], fields[10])
        }
    }

    @MainActor
    private func read(_ geometry: XCUIElement, screenshot name: String, movedFrom: CGFloat? = nil) throws -> Sample {
        let idle = NSPredicate(format: "value ENDSWITH %@", ",idle")
        let predicate = movedFrom.map { top in
            NSCompoundPredicate(andPredicateWithSubpredicates: [
                idle, NSPredicate(format: "NOT (value BEGINSWITH %@)", "\(top),")
            ])
        } ?? idle
        let settled = XCTNSPredicateExpectation(predicate: predicate, object: geometry)
        let result = XCTWaiter.wait(for: [settled], timeout: 10)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .deleteOnSuccess
        add(screenshot)

        XCTAssertEqual(result, .completed, name)
        let value = try XCTUnwrap(geometry.value as? String)
        let sample = try XCTUnwrap(Sample(value: value), value)
        XCTAssertFalse(sample.legalFrame.isEmpty, name)
        XCTAssertEqual(sample.panelTop - sample.legalFrame.maxY, 3, accuracy: 1, name)
        return sample
    }
}
