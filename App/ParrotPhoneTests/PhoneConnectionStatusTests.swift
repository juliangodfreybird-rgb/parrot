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
        #expect(TutorialPolicy.startPage(environment: ["PARROT_DEMO_TUTORIAL_PAGE": "99"], pageCount: 7) == 6)
        #expect(TutorialPolicy.startPage(environment: [:], pageCount: 7) == 0)
    }
}
