import XCTest

@MainActor
final class PanelInteractionTests: XCTestCase {
    func testLegalTapOpensLegalNotices() async throws {
        let app = launchApp()
        try await openLegalNotices(in: app, detent: "Collapsed")
    }

    func testLegalTapAtMedium() async throws {
        let app = launchApp()
        try dragToMedium(in: app)
        try await openLegalNotices(in: app, detent: "Medium")
    }

    func testMapControlsWrapLeftOfSettingsAtLarge() throws {
        let app = launchApp()
        let settings = app.buttons["Settings"].firstMatch
        let home = app.buttons["Go home"].firstMatch
        let restore = app.buttons["Restore real location"].firstMatch
        let center = app.buttons["Center on current spot"].firstMatch
        let controls = [settings, home, restore, center]
        for control in controls {
            XCTAssertTrue(control.waitForExistence(timeout: 5))
        }
        for (index, control) in controls.enumerated() {
            XCTAssertEqual(control.frame.midX, settings.frame.midX, accuracy: 1)
            XCTAssertEqual(control.frame.midY, settings.frame.midY + CGFloat(index) * 54, accuracy: 1)
        }
        let corner = settings.frame
        try dragToMedium(in: app)
        let medium = try panelGeometry(in: app)
        XCTAssertEqual(center.frame.midX, settings.frame.midX, accuracy: 1)
        XCTAssertEqual(center.frame.midY - settings.frame.midY, 162, accuracy: 1)
        let grabber = try requireGrabber(in: app)
        grabber.tap()
        waitForValue("Large", on: grabber)
        let large = try panelGeometry(in: app, movedFrom: medium.top)

        XCTAssertEqual(settings.frame.midX, corner.midX, accuracy: 1)
        XCTAssertEqual(settings.frame.midY, corner.midY, accuracy: 1)
        XCTAssertEqual(home.frame.midX, settings.frame.midX, accuracy: 1)
        XCTAssertEqual(home.frame.midY - settings.frame.midY, 54, accuracy: 1)
        XCTAssertLessThan(home.frame.maxY, large.top + app.windows.firstMatch.frame.minY)
        for (index, control) in [restore, center].enumerated() {
            XCTAssertEqual(control.frame.midY, settings.frame.midY, accuracy: 1)
            XCTAssertEqual(settings.frame.midX - control.frame.midX, CGFloat(index + 1) * 54, accuracy: 1)
        }
    }

    func testSearchFocusRaisesPanel() throws {
        let app = launchApp()
        let grabber = try requireGrabber(in: app)
        try dragToMedium(in: app)
        let medium = try panelGeometry(in: app)
        grabber.tap()
        waitForValue("Large", on: grabber)
        let large = try panelGeometry(in: app, movedFrom: medium.top)
        XCTAssertGreaterThan(medium.top - large.top, 20)
        grabber.tap()
        waitForValue("Collapsed", on: grabber)
        try dragToMedium(in: app)

        let search = app.textFields.matching(NSPredicate(
            format: "placeholderValue BEGINSWITH[c] %@ OR label BEGINSWITH[c] %@",
            "Search places", "Search places"
        )).firstMatch
        guard search.waitForExistence(timeout: 5), search.isHittable else {
            XCTFail("The place search field must be hittable at Medium")
            return
        }
        search.tap()
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 5) else {
            attachScreenshot("Search focus")
            XCTFail("Focusing place search must show the keyboard")
            return
        }
        waitForValue("Large", on: grabber)
        let focused = try panelGeometry(in: app, movedFrom: medium.top)
        XCTAssertEqual(focused.top, large.top, accuracy: 8, "Panel top while search is focused")
        search.typeText("Golden")
        waitForValue("Golden", on: search)

        // The keyboard's Search action clears focus without choosing a result.
        search.typeText("\n")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "The keyboard must dismiss")
        let dismissed = try panelGeometry(in: app)
        XCTAssertEqual(dismissed.top, large.top, accuracy: 8, "Panel top after keyboard dismissal")
        XCTAssertEqual(dismissed.top - dismissed.legalFrame.maxY, 3, accuracy: 1)
    }

    func testTabsSwitchFromCollapsed() throws {
        let app = launchApp()
        let grabber = try requireGrabber(in: app)
        waitForValue("Collapsed", on: grabber)

        for title in ["Route", "Wander", "House", "Teleport"] {
            let button = app.buttons[title].firstMatch
            guard button.waitForExistence(timeout: 5), button.isHittable else {
                XCTFail("The \(title) tab must be hittable in the collapsed pill")
                continue
            }
            button.tap()
            XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 5), "\(title) must be selected")
            waitForValue("Collapsed", on: grabber)
        }
    }

    func testCancelGeminiSetupLeavesAssistanceOffAndAdvancedHidesTheToggle() {
        let app = launchApp(advanced: true)
        app.buttons["Settings"].firstMatch.tap()
        let assistance = app.switches["AI assistance"].firstMatch
        XCTAssertTrue(assistance.waitForExistence(timeout: 5))
        XCTAssertEqual(assistance.value as? String, "0")

        assistance.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        waitForValue("0", on: assistance)

        let advanced = app.switches["Advanced controls"].firstMatch
        advanced.tap()
        XCTAssertTrue(assistance.waitForNonExistence(timeout: 5))
    }

    private func launchApp(advanced: Bool = false) -> XCUIApplication {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchEnvironment["PARROT_DEMO"] = "1"
        if advanced { app.launchEnvironment["PARROT_DEMO_ADVANCED"] = "1" }
        app.launchEnvironment["PARROT_DEMO_TAB"] = "idle"
        app.launchEnvironment["PARROT_TEST_ATTRIBUTION"] = "1"
        app.launch()
        return app
    }

    private func requireGrabber(in app: XCUIApplication) throws -> XCUIElement {
        let grabber = app.descendants(matching: .any)["phone-panel-grabber"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 10))
        return try XCTUnwrap(grabber.isHittable ? grabber : nil, "The panel grabber must be hittable")
    }

    private func dragToMedium(in app: XCUIApplication) throws {
        let grabber = try requireGrabber(in: app)
        waitForValue("Collapsed", on: grabber)
        let collapsed = try panelGeometry(in: app)
        let window = app.windows.firstMatch
        // Medium covers roughly half the map. Release past the midpoint between detents.
        let delta = window.frame.midY - window.frame.minY - collapsed.top
        let center = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let destination = center.withOffset(CGVector(dx: 0, dy: 0.85 * delta))
        center.press(forDuration: 0.05, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.2)
        waitForValue("Medium", on: grabber)
        let medium = try panelGeometry(in: app, movedFrom: collapsed.top)
        XCTAssertGreaterThan(collapsed.top - medium.top, 20, "The drag must raise the panel")
    }

    private func openLegalNotices(in app: XCUIApplication, detent: String) async throws {
        let grabber = try requireGrabber(in: app)
        waitForValue(detent, on: grabber)
        let geometry = try panelGeometry(in: app)
        let legal = app.links["Legal"].firstMatch
        guard legal.waitForExistence(timeout: 5), legal.isHittable else {
            XCTFail("The hosted Legal link must be accessible and hittable at \(detent)")
            return
        }
        let window = app.windows.firstMatch
        let expectedFrame = geometry.legalFrame.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        XCTAssertEqual(legal.frame.minX, expectedFrame.minX, accuracy: 1)
        XCTAssertEqual(legal.frame.minY, expectedFrame.minY, accuracy: 1)
        XCTAssertEqual(legal.frame.width, expectedFrame.width, accuracy: 1)
        XCTAssertEqual(legal.frame.height, expectedFrame.height, accuracy: 1)
        let notices = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Legal", "Notices"
        ))
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        let windowCount = app.windows.count
        let navBarCount = app.navigationBars.count
        let webViewCount = app.webViews.count
        let noticeCount = notices.count

        legal.tap()

        func legalIsPresented() -> Bool {
            safari.state == .runningForeground || app.windows.count > windowCount
                || app.navigationBars.count > navBarCount || app.webViews.count > webViewCount
                || notices.count > noticeCount
        }

        let deadline = ContinuousClock.now + .seconds(5)
        var presented = legalIsPresented()
        while !presented, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            presented = legalIsPresented()
        }
        if !presented { attachScreenshot("Legal notices at \(detent)") }
        XCTAssertTrue(presented, "Tapping Maps Legal must present a legal page within five seconds")
    }

    private func panelGeometry(
        in app: XCUIApplication,
        movedFrom previousTop: CGFloat? = nil
    ) throws -> (top: CGFloat, legalFrame: CGRect) {
        let probe = app.descendants(matching: .any)["attribution-panel-geometry"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "The DEBUG attribution probe must exist")
        var predicates = [
            NSPredicate(format: "value ENDSWITH %@", ",idle"),
            NSPredicate(format: "NOT (value MATCHES %@)", "^[^,]+,0[.]0,0[.]0,0[.]0,0[.]0,.*$")
        ]
        if let previousTop {
            predicates.append(NSPredicate(format: "NOT (value BEGINSWITH %@)", "\(previousTop),"))
        }
        let settled = XCTNSPredicateExpectation(
            predicate: NSCompoundPredicate(andPredicateWithSubpredicates: predicates),
            object: probe
        )
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed, "Panel geometry must settle")
        let value = try XCTUnwrap(probe.value as? String)
        let fields = value.split(separator: ",").dropLast().compactMap { Double($0).map { CGFloat($0) } }
        let sample = try XCTUnwrap(fields.count == 11 ? fields : nil, "Invalid probe value: \(value)")
        let frame = CGRect(x: sample[1], y: sample[2], width: sample[3], height: sample[4])
        return (sample[0], try XCTUnwrap(frame.isEmpty ? nil : frame, "The Legal label must have a frame"))
    }

    private func waitForValue(_ value: String, on element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed,
                       "Expected \(element) to have value \(value)", file: file, line: line)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .deleteOnSuccess
        add(attachment)
    }
}
