#if os(macOS)
import Darwin
import Foundation
import os

/// Owns waitpid for a directly spawned child. The PID is reserved until this supervisor reaps it.
final class EngineChild: Sendable {
    private let unreaped: OSAllocatedUnfairLock<pid_t?>
    private let exitSource: any DispatchSourceProcess

    init(python: URL, script: URL, isolated: Bool, input: Pipe, output: Pipe, diagnostics: Pipe) throws {
        let childInput = input.fileHandleForReading
        let childOutput = output.fileHandleForWriting
        let childDiagnostics = diagnostics.fileHandleForWriting
        defer {
            ParrotLog.optional(.engine, "EngineChild.init", operation: { try childInput.close() })
            ParrotLog.optional(.engine, "EngineChild.init", operation: { try childOutput.close() })
            ParrotLog.optional(.engine, "EngineChild.init", operation: { try childDiagnostics.close() })
        }

        var actions: posix_spawn_file_actions_t?
        try Self.check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try Self.check(posix_spawn_file_actions_adddup2(&actions, childInput.fileDescriptor, STDIN_FILENO))
        try Self.check(posix_spawn_file_actions_adddup2(&actions, childOutput.fileDescriptor, STDOUT_FILENO))
        try Self.check(posix_spawn_file_actions_adddup2(&actions, childDiagnostics.fileDescriptor, STDERR_FILENO))
        try Self.check(posix_spawn_file_actions_addchdir_np(&actions, script.deletingLastPathComponent().path))

        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // The actor's worker thread can have signals masked by the host process.
        var mask = sigset_t()
        sigemptyset(&mask)
        try Self.check(posix_spawnattr_setsigmask(&attributes, &mask))
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
        try Self.check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        let executable = python.path
        let options = isolated ? ["-I", "-B", "-u"] : ["-u"]
        let arguments = ([executable] + options + [script.path]).map { strdup($0) }
        let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }
        guard arguments.allSatisfy({ $0 != nil }), environment.allSatisfy({ $0 != nil }) else {
            throw POSIXError(.ENOMEM)
        }
        var pid: pid_t = 0
        try Self.check(posix_spawn(&pid, executable, &actions, &attributes, arguments + [nil], environment + [nil]))
        unreaped = OSAllocatedUnfairLock(initialState: pid)
        exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit)
    }

    func watchExit(_ handler: @escaping @Sendable () -> Void) {
        exitSource.setEventHandler(handler: handler)
        exitSource.activate()
    }

    func finish(deadline: @Sendable () async -> ContinuousClock.Instant) async {
        var sentTerminate = false
        var sentKill = false
        while !hasExited {
            let deadline = await deadline()
            let now = ContinuousClock.now
            if !sentTerminate && now >= deadline - .milliseconds(500) {
                sentTerminate = true
                signal(SIGTERM)
            } else if !sentKill && now >= deadline - .milliseconds(150) {
                sentKill = true
                signal(SIGKILL)
            }
            await ParrotLog.optionalAsync(.engine, "EngineChild.finish", operation: { try await Task.sleep(for: .milliseconds(10)) })
        }
        exitSource.cancel()
    }

    var hasExited: Bool {
        unreaped.withLock { Self.livePID(&$0) == nil }
    }

    private func signal(_ signal: Int32) {
        unreaped.withLock { pid in
            // If the child exits between waitpid and kill, it remains a zombie with this PID.
            if let child = Self.livePID(&pid) { Darwin.kill(child, signal) }
        }
    }

    deinit {
        exitSource.cancel()
        let child = unreaped.withLock { pid -> pid_t? in
            guard let child = Self.livePID(&pid) else { return nil }
            Darwin.kill(child, SIGKILL)
            pid = nil
            return child
        }
        // The last reference owns cleanup even when the client is dropped without shutdown.
        if let child {
            DispatchQueue.global().async {
                while waitpid(child, nil, 0) == -1 && errno == EINTR {}
            }
        }
    }

    /// Poll and reap under the same lock used to signal. Any wait error besides EINTR
    /// ends ownership, so a PID we can no longer account for is never signaled.
    private static func livePID(_ state: inout pid_t?) -> pid_t? {
        guard let pid = state else { return nil }
        var result: pid_t
        repeat { result = waitpid(pid, nil, WNOHANG) } while result == -1 && errno == EINTR
        if result != 0 { state = nil }
        return state
    }

    private static func check(_ result: Int32) throws {
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }
}
#endif
