import Testing
@testable import ParrotPhone

struct PhoneConnectionIndicatorStatusTests {
    @Test(arguments: [
        (false, false, false, false, PhoneConnectionIndicatorStatus.disconnected),
        (false, true, true, true, .disconnected),
        (true, false, false, false, .ready),
        (true, true, true, true, .uncertain),
        (true, false, true, false, .active),
        (true, false, false, true, .active)
    ])
    func mapsSessionState(isConnected: Bool, isLocationUncertain: Bool, isFaking: Bool,
                          hasPlayback: Bool, expected: PhoneConnectionIndicatorStatus) {
        #expect(PhoneConnectionIndicatorStatus(isConnected: isConnected, isLocationUncertain: isLocationUncertain,
                                      isFaking: isFaking, hasPlayback: hasPlayback) == expected)
    }
}
