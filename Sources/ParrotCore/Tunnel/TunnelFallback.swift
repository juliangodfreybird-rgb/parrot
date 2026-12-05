import Darwin
import Foundation
import Security

struct TunnelFallback: Equatable, Sendable {
    let directory: URL

    private var stopFile: URL { directory.appendingPathComponent("stop") }

    static func makeSession() throws(ParrotError) -> Self {
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("parrot-tunnel.XXXXXX").path
        var buffer = Array(template.utf8CString)
        let directory = buffer.withUnsafeMutableBufferPointer { pointer in
            mkdtemp(pointer.baseAddress!).map { String(cString: $0) }
        }
        guard let directory else {
            throw ParrotError(code: "tunnel_session_failed",
                              message: "Parrot couldn't create a temporary folder for the tunnel.")
        }
        return Self(directory: URL(fileURLWithPath: directory, isDirectory: true))
    }

    func requestStop() {
        if !FileManager.default.createFile(atPath: stopFile.path, contents: nil) {
            discard()
        }
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }

    // The start time also protects against mistaking a reused PID for Parrot.
    static func processStartTime(pid: pid_t) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(pid), "-o", "lstart="]
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        return process.terminationStatus == 0 && !text.trimmingCharacters(in: .whitespaces).isEmpty ? text : nil
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static let watchScript = """
        helper=$1
        python=$2
        session_dir=$3
        parrot_pid=$4
        parrot_start=$5
        shift 5

        session_is_active() {
            [ -d "$session_dir" ] && [ ! -e "$session_dir/stop" ] &&
                [ "$(LC_ALL=C /bin/ps -p "$parrot_pid" -o lstart=)" = "$parrot_start" ]
        }

        session_is_active || exit 0
        "$helper" "$python" "$@" &
        child=$!
        stopping=0
        trap 'stopping=1' HUP TERM

        while [ "$stopping" = 0 ] && [ -n "$(jobs -pr)" ] && session_is_active; do
            /bin/sleep 0.25
        done

        # Signal only this shell's job, even if its old PID has already been reused.
        kill -TERM %1 2>/dev/null || :
        for delay in 1 2 3 4 5 6; do
            [ -n "$(jobs -pr)" ] || break
            /bin/sleep 0.5
        done
        kill -KILL %1 2>/dev/null || :
        wait "$child"
        """

    static func elevatedCommand(helper: String, python: String, directory: String,
                                pid: pid_t, startTime: String, tunnelOptions: [String] = []) -> String {
        let arguments = [watchScript, "parrot-tunnel-watch", helper, python, directory, String(pid), startTime]
            + tunnelOptions
        return "/bin/sh -c " + arguments.map(shellQuote).joined(separator: " ") +
            " </dev/null >/dev/null 2>&1 &"
    }

    private static let authorizationScript = """
        on run argv
            try
                do shell script (item 1 of argv) with administrator privileges
                return 0
            on error number errorNumber
                return errorNumber
            end try
        end run
        """

    static func authorizationError(exitStatus: Int32, output: String) -> ParrotError? {
        let number = Int32(output.trimmingCharacters(in: .whitespacesAndNewlines))
        if exitStatus == 0 && number == 0 { return nil }
        if number == -128 || number == errAuthorizationCanceled {
            return ParrotError(code: "admin_cancelled",
                               message: "You cancelled the administrator prompt. Try again when you're ready.")
        }
        return ParrotError(code: "tunnel_authorization_failed",
                           message: "Parrot couldn't get administrator permission to start the tunnel.")
    }

    static func authorize(command: String) async -> ParrotError? {
        await withCheckedContinuation { continuation in
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", authorizationScript, command]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                let bytes = output.fileHandleForReading.readDataToEndOfFile()
                let error = authorizationError(exitStatus: process.terminationStatus,
                                               output: String(decoding: bytes, as: UTF8.self))
                continuation.resume(returning: error)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: authorizationError(exitStatus: 1, output: ""))
            }
        }
    }
}
