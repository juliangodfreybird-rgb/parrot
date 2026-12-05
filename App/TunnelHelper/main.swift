import Darwin
import Dispatch
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("parrot-tunnel-helper: \(message)\n".utf8))
    exit(EXIT_FAILURE)
}

guard geteuid() == 0 else {
    fail("The tunnel helper requires administrator privileges.")
}

// usbmuxd can list Network devices as well as USB, so use only the USB RSD monitor.
let usbOptions = ["--usb", "--no-wifi", "--no-usbmux", "--no-mobdev2"]
let arguments = CommandLine.arguments
let suppliedOptions = Array(arguments.dropFirst(2))
guard arguments.count >= 2, arguments[1].hasPrefix("/") else {
    fail("The development Python path is missing. Rebuild Parrot to configure it.")
}
guard suppliedOptions.isEmpty || suppliedOptions == usbOptions else {
    fail("Only USB tunnel options are supported.")
}
let python = arguments[1]

var console = stat()
guard stat("/dev/console", &console) == 0 else {
    fail("The console user could not be determined.")
}

var pathInfo = stat()
var interpreter = stat()
guard lstat(python, &pathInfo) == 0, stat(python, &interpreter) == 0,
      interpreter.st_mode & S_IFMT == S_IFREG, access(python, X_OK) == 0 else {
    fail("The configured Python interpreter is missing or cannot be executed.")
}
guard (pathInfo.st_uid == 0 || pathInfo.st_uid == console.st_uid),
      (interpreter.st_uid == 0 || interpreter.st_uid == console.st_uid),
      interpreter.st_mode & S_IWOTH == 0 else {
    fail("The Python interpreter must be owned by root or the console user and must not be world-writable.")
}

let child = Process()
child.executableURL = URL(fileURLWithPath: python)
child.arguments = ["-m", "pymobiledevice3", "remote", "tunneld", "--host", "127.0.0.1", "--port", "49151"]
    + usbOptions
child.currentDirectoryURL = URL(fileURLWithPath: "/")
child.environment = [
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    "HOME": "/var/root",
    "PYTHONNOUSERSITE": "1",
    "PYTHONSAFEPATH": "1",
]

let signalQueue = DispatchQueue(label: "app.parrot.tunneld.signals")
signalQueue.suspend()
let signalSources = [SIGTERM, SIGINT, SIGHUP, SIGQUIT].map { signalNumber in
    // A caught disposition is restored to the default on exec.
    signal(signalNumber, { _ in })
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: signalQueue)
    source.setEventHandler {
        if child.isRunning {
            kill(child.processIdentifier, signalNumber)
            signalQueue.asyncAfter(deadline: .now() + .seconds(2)) {
                if child.isRunning {
                    kill(child.processIdentifier, SIGKILL)
                }
            }
        }
    }
    source.activate()
    return source
}

do {
    try child.run()
} catch {
    fail("Python could not start: \(error.localizedDescription)")
}
signalQueue.resume()
withExtendedLifetime(signalSources) {
    child.waitUntilExit()
}
let status = child.terminationStatus
exit(child.terminationReason == .uncaughtSignal ? 128 + status : status)
