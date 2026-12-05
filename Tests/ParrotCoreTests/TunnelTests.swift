import Darwin
import Foundation
import ServiceManagement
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

@Test
func tunnelServiceStatusMapping() {
    #expect(TunnelServiceState(.notRegistered) == .needsRegistration)
    #expect(TunnelServiceState(.notFound) == .needsRegistration)
    #expect(TunnelServiceState(.requiresApproval) == .awaitingApproval)
    #expect(TunnelServiceState(.enabled) == .eligible)
}

@Test
func tunnelAuthorizationErrorMapping() {
    #expect(TunnelFallback.authorizationError(exitStatus: 0, output: "0\n") == nil)
    #expect(TunnelFallback.authorizationError(exitStatus: 0, output: "-128\n")?.code == "admin_cancelled")
    #expect(TunnelFallback.authorizationError(exitStatus: 0, output: "-60006\n")?.code == "admin_cancelled")
    #expect(TunnelFallback.authorizationError(exitStatus: 1, output: "")?.code == "tunnel_authorization_failed")
}

@Test
func tunnelShellQuotingRoundTripsLiteralArguments() throws {
    let value = "a path's \"quotes\"; $(printf injected) &\nsecond line \\"
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "printf '%s' \(TunnelFallback.shellQuote(value))"]
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == value)
}

@Test(arguments: [false, true])
func tunnelWrapperStopsOnMarkerOrParentExit(parentExits: Bool) async throws {
    let temporary = try TunnelFallback.makeSession()
    defer { temporary.discard() }
    let directory = temporary.directory.appendingPathComponent("session's $(false)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let session = TunnelFallback(directory: directory)
    let helper = temporary.directory.appendingPathComponent("fake helper's $(false)")
    let marker = temporary.directory.appendingPathComponent("fake Python's \"status\"; $(false)")
    try """
        #!/bin/sh
        trap 'printf stopped > "$1"; exit 0' TERM
        [ "$2 $3 $4 $5" = "--usb --no-wifi --no-usbmux --no-mobdev2" ] || exit 1
        printf running > "$1"
        while :; do /bin/sleep 0.05; done
        """.write(to: helper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

    // The watcher treats this disposable process as Parrot. No authorization is run.
    let parent = Process()
    parent.executableURL = URL(fileURLWithPath: "/bin/sleep")
    parent.arguments = ["12"]
    try parent.run()
    defer {
        if parent.isRunning { parent.terminate() }
        parent.waitUntilExit()
    }

    let pid = parent.processIdentifier
    let startTime = try #require(TunnelFallback.processStartTime(pid: pid))
    let launcher = Process()
    launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
    launcher.arguments = ["-c", TunnelFallback.elevatedCommand(
        helper: helper.path, python: marker.path, directory: directory.path,
        pid: pid, startTime: startTime, tunnelOptions: ["--usb", "--no-wifi", "--no-usbmux", "--no-mobdev2"]
    )]
    try launcher.run()
    launcher.waitUntilExit()
    try #require(launcher.terminationStatus == 0)

    let started = await tunnelTestWaitForMarker(marker, text: "running")
    try #require(started)
    if parentExits {
        parent.terminate()
        parent.waitUntilExit()
    } else {
        session.requestStop()
    }
    #expect(await tunnelTestWaitForMarker(marker, text: "stopped"))
    if !parentExits { #expect(parent.isRunning) }
}

@Test(arguments: [false, true])
func tunnelWrapperSkipsStartForStoppedSessionOrReusedPID(stopFileExists: Bool) throws {
    let session = try TunnelFallback.makeSession()
    defer { session.discard() }
    let marker = session.directory.appendingPathComponent("unexpected start")
    let pid = getpid()
    let startTime = try #require(TunnelFallback.processStartTime(pid: pid))
    if stopFileExists { session.requestStop() }

    let watcher = Process()
    watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
    watcher.arguments = [
        "-c", TunnelFallback.watchScript, "parrot-tunnel-watch", "/usr/bin/touch", marker.path,
        session.directory.path, String(pid), stopFileExists ? startTime : "different start time",
    ]
    try watcher.run()
    watcher.waitUntilExit()
    #expect(watcher.terminationStatus == 0)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

private func tunnelTestWaitForMarker(_ marker: URL, text: String) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while clock.now < deadline {
        if (try? String(contentsOf: marker, encoding: .utf8)) == text { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return false
}
