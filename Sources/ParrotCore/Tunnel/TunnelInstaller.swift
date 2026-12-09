#if os(macOS)
import Darwin
import Foundation

enum TunnelInstaller {
    enum Action: String, Sendable { case install, uninstall }

    private static let authorization = """
        on run argv
            try
                do shell script (item 1 of argv) with administrator privileges
                return 0
            on error number errorNumber
                return errorNumber
            end try
        end run
        """
    static let stageInstaller = """
        set -eu
        umask 077
        stagingRoot=$1
        action=$2
        uid=$3
        shift 3
        stage=$(/usr/bin/mktemp -d "$stagingRoot/parrot-install.XXXXXX") || exit 20
        trap '/bin/rm -rf "$stage"' EXIT
        while [ "$#" -gt 0 ]; do
            /usr/bin/install -m 0600 "$1" "$stage/$2" || exit 20
            hash=$(/usr/bin/shasum -a 256 "$stage/$2") || exit 20
            [ "${hash%% *}" = "$3" ] || exit 20
            shift 3
        done
        cd "$stage"
        /bin/sh ./install-connection.sh "$action" "$uid" > "$stage/installer.log" 2>&1
        """

    static func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(action: Action, uid: uid_t, resources: URL) -> String {
        var arguments = ["/usr/bin/env", "-i", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C",
                         "/bin/sh", "-c", stageInstaller, "parrot-install", "/private/var/tmp",
                         action.rawValue, String(uid)]
        for (name, digest) in TunnelPayloadHashes.files {
            if action == .uninstall, name != "install-connection.sh" { continue }
            arguments += [resources.appendingPathComponent(name).path, name, digest]
        }
        return arguments.map(shellQuote).joined(separator: " ")
    }

    static func error(exitStatus: Int32, output: String) -> ParrotError? {
        let code = exitStatus == 0 ? Int32(output.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        if code == 0 { return nil }
        let message: String
        switch code {
        case -128, -60006:
            return ParrotError(code: "admin_cancelled", message: "The administrator prompt was cancelled.")
        case 20: message = "Parrot couldn’t verify its setup files. Reopen a fresh copy of Parrot and try again."
        case 21: message = "Parrot couldn’t use the system connection service folders. Check their ownership and permissions before trying again."
        case 22: message = "Parrot couldn’t download Python. Check your internet connection and try again."
        case 23: message = "Parrot couldn’t verify or start the downloaded Python. Try setup again with a fresh copy of Parrot."
        case 24: message = "Parrot couldn’t install the verified iPhone connection packages. Check your internet connection and try again."
        case 25: message = "macOS couldn’t start the connection service. Try Repair in Parrot Settings."
        case 26: message = "macOS couldn’t fully remove the connection service. Try uninstalling it again."
        case 27: message = "The connection service is already being changed. Wait a moment and try again."
        case 28: message = "macOS couldn’t restore the previous connection service. Try Repair in Parrot Settings."
        default: message = "Parrot couldn’t complete the administrator request. Try again with a Mac administrator account."
        }
        return ParrotError(code: code.map { "tunnel_installer_\($0)" } ?? "tunnel_authorization_failed", message: message)
    }

    static func run(_ action: Action) async throws(ParrotError) {
        guard let resources = Bundle.main.resourceURL else {
            throw self.error(exitStatus: 0, output: "20")!
        }
        let command = self.command(action: action, uid: getuid(), resources: resources)
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<ParrotError?, Never>) in
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", authorization, command]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                let bytes = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: error(exitStatus: process.terminationStatus,
                                                     output: String(decoding: bytes, as: UTF8.self)))
            }
            do {
                try process.run()
            } catch {
                ParrotLog.failure(.tunnel, "TunnelInstaller.run", error)
                continuation.resume(returning: self.error(exitStatus: 1, output: ""))
            }
        }
        if let result {
            ParrotLog.failure(.tunnel, "Installer action \(action) failed", result)
            throw result
        }
        ParrotLog.write(.tunnel, "Installer action \(action) completed")
    }
}
#endif
