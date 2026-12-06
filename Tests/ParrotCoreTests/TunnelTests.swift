import CryptoKit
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
    #expect(TunnelInstaller.error(exitStatus: 0, output: "28\n")?.message.contains("restore the previous") == true)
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

private func sha256(_ contents: Data) -> String {
    SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
}

@Test
func tunnelPayloadDigestsMatchTheBuildInputs() throws {
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "App/TunnelHelper")
    let files = TunnelPayloadHashes.files
    #expect(Set(files.map(\.name)) == ["install-connection.sh", "tunnel_daemon.py", "requirements.lock"])
    for (name, digest) in files {
        let contents = try Data(contentsOf: resources.appending(path: name))
        #expect(digest == sha256(contents))
    }
}

@Test
func installedTunnelPayloadMismatchIsAdvisory() throws {
    let runtime = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "App/TunnelHelper")
    let daemon = "tunnel_daemon.py"
    let lock = "requirements.lock"
    #expect(!TunnelInstallation.updateAvailable(at: runtime))
    for file in [daemon, lock] {
        try FileManager.default.copyItem(at: resources.appending(path: file), to: runtime.appending(path: file))
    }
    #expect(!TunnelInstallation.updateAvailable(at: runtime))
    for file in [daemon, lock] {
        try Data("previous payload".utf8).write(to: runtime.appending(path: file))
        #expect(TunnelInstallation.updateAvailable(at: runtime))
        #expect(TunnelHealth.detect(installed: true, managed: true, development: false).isReady)
        try Data(contentsOf: resources.appending(path: file)).write(to: runtime.appending(path: file))
    }
}

@Test
func tunnelStagingRejectsATamperedPayloadBeforeRunningTheInstaller() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let installer = directory.appending(path: "test-installer.sh")
    let daemon = directory.appending(path: "test-daemon.py")
    let installerBody = Data("exit 42\n".utf8)
    let daemonBody = Data("# Fake daemon\n".utf8)
    try installerBody.write(to: installer)
    try daemonBody.write(to: daemon)

    func stage() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", TunnelInstaller.stageInstaller, "parrot-install", directory.path,
                             "install", String(getuid()), installer.path, "install-connection.sh", sha256(installerBody),
                             daemon.path, "tunnel_daemon.py", sha256(daemonBody)]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    #expect(try stage() == 42)
    try Data("# Changed daemon\n".utf8).write(to: daemon)
    #expect(try stage() == 20)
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
