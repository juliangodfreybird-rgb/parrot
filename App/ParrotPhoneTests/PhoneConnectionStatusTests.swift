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
