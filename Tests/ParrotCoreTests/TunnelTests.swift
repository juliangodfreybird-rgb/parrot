import Darwin
import Foundation
import Testing
@testable import ParrotCore

@Test(arguments: [
    (200, "{}", true),
    (200, #"{"phone":[{"tunnel-address":"fd00::1","tunnel-port":62078,"interface":"utun4"}]}"#, true),
    (200, #"{"phone":[{"tunnel-address":"fd00::1","tunnel-port":70000}]}"#, false),
    (200, #"{"phone":[{"tunnel-address":"fd00::1"}]}"#, false),
    (200, #"{"status":"ok"}"#, false),
    (200, "[]", false),
    (200, "<html>OK</html>", false),
    (302, "{}", false),
    (503, "{}", false),
])
func tunnelHealthResponse(status: Int, body: String, expected: Bool) {
    #expect(TunnelHealth.accepts(statusCode: status, body: Data(body.utf8)) == expected)
}

@Test(arguments: [
    (false, false, false, TunnelStatus.notInstalled),
    (false, false, true, .development),
    (true, true, false, .running),
    (true, false, false, .installedNotResponding),
    (true, false, true, .installedNotResponding),
    (true, true, true, .running),
])
func tunnelServiceStatusMapping(installed: Bool, managed: Bool, development: Bool, expected: TunnelStatus) {
    #expect(TunnelHealth.detect(installed: installed, managed: managed, development: development) == expected)
}

@Test(arguments: [
    ("{}", true),
    (#"{"phone":{"tunnel-address":"fd00::1","tunnel-port":62078}}"#, true),
    (#"{"phone":{"tunnel-address":"example.test","tunnel-port":62078}}"#, false),
    (#"{"phone":{"tunnel-address":"fd00::1","tunnel-port":0}}"#, false),
    (#"{"phone":[{"tunnel-address":"fd00::1","tunnel-port":62078}]}"#, false),
    ("", false),
])
func managedTunnelListingValidation(body: String, expected: Bool) {
    #expect(TunnelHealth.managedListingIsValid(Data(body.utf8)) == expected)
}

@Test
func tunnelInstallerMapsPromptAndInstallFailures() {
    #expect(TunnelInstaller.error(exitStatus: 0, output: "0\n") == nil)
    #expect(TunnelInstaller.error(exitStatus: 0, output: "-128\n")?.code == "admin_cancelled")
    #expect(TunnelInstaller.error(exitStatus: 0, output: "-60006\n")?.code == "admin_cancelled")
    #expect(TunnelInstaller.error(exitStatus: 0, output: "24\n")?.message.contains("packages") == true)
    #expect(TunnelInstaller.error(exitStatus: 1, output: "")?.code == "tunnel_authorization_failed")
}

@Test
func tunnelShellQuotingRoundTripsLiteralArguments() throws {
    let value = "a path's \"quotes\"; $(printf injected) &\nsecond line \\"
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "printf '%s' \(TunnelInstaller.shellQuote(value))"]
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == value)
}

private actor FakeConnectionInstaller {
    var current: TunnelStatus = .notInstalled
    var actions: [TunnelInstaller.Action] = []

    func install(_ action: TunnelInstaller.Action) {
        actions.append(action)
        current = action == .install ? .running : .notInstalled
    }
}

@Test
func tunnelManagerUsesOneInstallerInvocationPerAction() async throws {
    let harness = FakeConnectionInstaller()
    let manager = TunnelManager(observe: { await harness.current },
                                install: { await harness.install($0) })
    await manager.recheckHealth()
    #expect(await manager.status == .notInstalled)
    try await manager.start()
    #expect(await manager.status == .running)
    try await manager.start()
    #expect(await manager.status == .running)
    try await manager.uninstall()
    #expect(await manager.status == .notInstalled)
    #expect(await harness.actions == [.install, .install, .uninstall])
}
