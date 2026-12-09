import Darwin
import MachO
import Foundation
import ParrotCore

struct InstallAnswer: Encodable {
    let type: String
    var email: String?
    var password: String?
    var stagePairing: Bool?
    var automatic: Bool?
    var reconcile: Bool?
    var target: InstallTarget?
    var address: String?
    var previousExpiry: UInt64?
    var accountKey: String?
    var index: Int?
    var action: String?
    var code: String?

    enum CodingKeys: String, CodingKey {
        case type, email, password, stagePairing = "stage_pairing", automatic, reconcile, target, address, index, action, code
        case previousExpiry = "previous_expiry", accountKey = "account_key"
    }
}

@MainActor
final class InstallProbe {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var directory: URL?
    private var started = false
    private var escalation: Task<Void, Never>?

    private func copyVerifiedHelpers() throws -> URL {
        var size: UInt = 0
        guard let image = _dyld_get_image_header(0),
              let pinBytes = image.withMemoryRebound(to: mach_header_64.self, capacity: 1, {
                  getsectiondata($0, "__TEXT", "__parrot_inst", &size)
              }), size == 128 else { throw InstallProtocolError.invalidFrame }
        var pattern = Array("/private/tmp/parrot-install.XXXXXXXX".utf8CString)
        guard let temporary = mkdtemp(&pattern) else { throw InstallProtocolError.invalidFrame }
        let directory = URL(fileURLWithPath: String(cString: temporary), isDirectory: true)
        self.directory = directory
        let helpers = Bundle.main.bundleURL.appending(path: "Contents/Helpers")
        for (index, name) in ["parrot-install-probe", "parrot-anisette"].enumerated() {
            let pin = String(decoding: UnsafeBufferPointer(start: pinBytes + 64 * index, count: 64), as: UTF8.self)
            try copyVerified(helpers.appending(path: name), to: directory.appending(path: name), pin: pin)
        }
        return directory
    }

    private func copyVerified(_ source: URL, to copy: URL, pin: String) throws {
        let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw InstallProtocolError.invalidFrame }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 128 * 1024 * 1024,
              let contents = try handle.read(upToCount: Int(info.st_size)),
              contents.count == Int(info.st_size),
              InstallSafety.matchesPin(contents, expected: pin)
        else { throw InstallProtocolError.invalidFrame }
        try contents.write(to: copy, options: .withoutOverwriting)
        guard chmod(copy.path, 0o500) == 0 else { throw InstallProtocolError.invalidFrame }
    }

    var events: AsyncStream<Data> {
        AsyncStream { continuation in
            output.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
    }

    func start() throws {
        guard InstallSafety.disableCoreDumps() else { throw InstallProtocolError.invalidFrame }
        let helpers = try copyVerifiedHelpers()
        process.executableURL = helpers.appending(path: "parrot-install-probe")
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        process.environment = [
            "HOME": NSHomeDirectory(),
            "PARROT_IPA_PATH": contents.appending(path: "Resources/Parrot-iPhone.ipa").path,
            "PARROT_ANISETTE_PATH": helpers.appending(path: "parrot-anisette").path,
        ]
        process.arguments = ["--json"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A failed or canceled child can close its pipe before the next answer.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw InstallProtocolError.invalidFrame
        }
        try process.run()
        started = true
    }

    func send(_ answer: InstallAnswer) throws {
        var line = try JSONEncoder().encode(answer)
        defer { line.resetBytes(in: line.startIndex..<line.endIndex) }
        line.append(10)
        guard line.count <= 16_384 else { throw InstallProtocolError.invalidFrame }
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    func requestCancellation() {
        try? input.fileHandleForWriting.close()
        guard started, escalation == nil else { return }
        let pid = process.processIdentifier
        if process.isRunning { kill(pid, SIGUSR1) }
        escalation = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if process.isRunning || kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    func close(cancel: Bool) async {
        try? input.fileHandleForWriting.close()
        if started {
            let pid = process.processIdentifier
            let deadline = ContinuousClock.now + .seconds(cancel ? 5 : 2)
            while (process.isRunning || kill(-pid, 0) == 0) && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning || kill(-pid, 0) == 0 {
                kill(-pid, SIGKILL)
                if process.isRunning { kill(pid, SIGKILL) }
            }
            while process.isRunning || kill(-pid, 0) == 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        escalation?.cancel()
        escalation = nil
        output.fileHandleForReading.readabilityHandler = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}
