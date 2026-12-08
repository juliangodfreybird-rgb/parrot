import Testing
@testable import ParrotPhone

struct PhoneConnectionIndicatorStatusTests {
    @Test(arguments: [
        (false, false, false, PhoneConnectionIndicatorStatus.disconnected),
        (false, true, true, .disconnected),
        (true, false, false, .ready),
        (true, true, true, .uncertain),
        (true, false, true, .active)
    ])
    func mapsSessionState(isConnected: Bool, isLocationUncertain: Bool, isFaking: Bool,
                          expected: PhoneConnectionIndicatorStatus) {
        #expect(PhoneConnectionIndicatorStatus(isConnected: isConnected, isLocationUncertain: isLocationUncertain,
                                               isFaking: isFaking) == expected)
    }
}

struct TutorialPolicyTests {
    @Test func showsOnFirstLaunchOnly() {
        #expect(TutorialPolicy.shouldAutoShow(hasSeen: false, environment: [:]))
        #expect(!TutorialPolicy.shouldAutoShow(hasSeen: true, environment: [:]))
    }

    @Test func skipsDemoAndTestsUnlessForced() {
        #expect(!TutorialPolicy.shouldAutoShow(hasSeen: false, environment: ["PARROT_DEMO": "1"]))
        #expect(!TutorialPolicy.shouldAutoShow(hasSeen: false, environment: ["XCTestConfigurationFilePath": "x"]))
        #expect(TutorialPolicy.shouldAutoShow(hasSeen: true, environment: ["PARROT_DEMO_TUTORIAL": "1"]))
    }

    @Test func clampsStartPage() {
        #expect(TutorialPolicy.startPage(environment: ["PARROT_DEMO_TUTORIAL_PAGE": "99"], pageCount: tutorialPages.count) == 7)
        #expect(TutorialPolicy.startPage(environment: [:], pageCount: tutorialPages.count) == 0)
    }
}

struct TutorialContentTests {
    @Test func connectionAndRenewalCopy() throws {
        let connection = try #require(tutorialPages.first { $0.title == "Get connected" })
        #expect(connection.rows.map(\.title) == [
            "Turn on Developer Mode", "Turn on LocalDevVPN", "Pairing file", "Check the iPhone icon"
        ])
        #expect(connection.rows.map(\.detail) == [
            "Settings → Privacy & Security. Then restart.",
            "Keep other VPNs off.",
            "Added automatically from Parrot for Mac, or AirDrop one from iloader.",
            "Red slash = disconnected. Teal = ready. Orange = unsure. Teal fill = faking."
        ])

        let wifi = try #require(tutorialPages.first { $0.title == "No Wi-Fi?" })
        #expect(wifi.subtitle == "Connecting needs Wi-Fi or Airplane Mode.")
        #expect(wifi.rows.map(\.title) == ["Any Wi-Fi works", "On mobile data", "Search needs internet"])
        #expect(wifi.rows.map(\.detail) == [
            "Even without internet.",
            "Airplane Mode on, start faking, then off.",
            "Or tap the map. Wi-Fi Assist helps."
        ])

        let finalPage = try #require(tutorialPages.last)
        #expect(finalPage.title == "Keep it running")
        let renewal = try #require(finalPage.rows.first { $0.title == "Renews every 7 days" })
        #expect(renewal.detail == "Parrot for Mac renews it over USB or Wi-Fi.")
    }
}
