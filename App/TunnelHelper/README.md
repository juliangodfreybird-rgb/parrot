# Parrot tunnel helper

## Service Management

The installed macOS SDK's `ServiceManagement.framework/Headers/SMAppService.h`
requires code signing for Service Management and notarization for apps that
contain LaunchDaemons. Apple Developer Technical Support also calls out problems
with ad-hoc signing and advises signing the app and helper with the same
Apple-issued identity. Parrot's ad-hoc signature can pass local `codesign`
verification. Approve-once daemon registration is unsupported for this
distribution, so an already running tunneld or the session password fallback is
the expected path for this build.
[Apple's signing guidance](https://developer.apple.com/forums/thread/799910)

`SMAppService.daemon(plistName:)` resolves the plist in the calling app's
`Contents/Library/LaunchDaemons`. `register()` can throw. The SDK's four statuses
are `.notRegistered`, `.enabled`, `.requiresApproval`, and `.notFound`.
An enabled service is eligible to run, and HTTP readiness is checked separately.
A pending or revoked approval is reflected by `.requiresApproval`.
`SMAppService.openSystemSettingsLoginItems()` opens the approval panel. An admin
must approve a registered daemon before launchd bootstraps it. `unregister()`
removes the registration and terminates a running daemon. Parrot leaves that
registration in place on quit.
[Apple's registration documentation](https://developer.apple.com/documentation/servicemanagement/smappservice/register%28%29)

| Plist key | Value and purpose |
| --- | --- |
| `Label` | Required launchd identifier, `app.parrot.tunneld`. |
| `BundleProgram` | Bundle-relative executable path, `Contents/MacOS/parrot-tunnel-helper`. |
| `ProgramArguments` | Argument vector starting with the helper's argv[0], followed by the absolute development interpreter path inserted during embedding. |
| `AssociatedBundleIdentifiers` | Contains `app.parrot.Parrot` for Login Items attribution. This key is optional for embedded jobs, which macOS associates with the containing app. |
| `RunAtLoad` | Starts the daemon when launchd loads the job. |
| `KeepAlive` | Restarts the daemon after an unsuccessful exit. |

The local `launchd.plist(5)` manual describes the launch keys.
[Apple's bundle attribution documentation](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos)

## HTTP readiness

The installed pymobiledevice3 `tunneld/server.py` serves `GET /` on
`127.0.0.1:49151`. Its API client in `tunneld/api.py` uses that route to list
tunnels. A successful response is HTTP 200 with a JSON object keyed by device
UDID. The values are arrays of records with `tunnel-address` and `tunnel-port`.
An empty object is a healthy server with no active device tunnels. Parrot
requests zero upstream hops to keep the readiness probe local.

## Development interpreter

Both privileged paths use the development interpreter recorded at embed time.
A root daemon executing a user-writable Python venv creates a local privilege
escalation risk. This setup is for development only. Checking the interpreter's
owner and mode leaves the venv, import paths, and their contents writable by the
developer. Phase 7 must ship an immutable, root-owned interpreter and
dependencies or validate the full execution and import chain before running it
as root.

The helper checks the owner of the interpreter path and the symlink target
against root and the current console user. It rejects a world-writable target.
It forwards termination signals to Python and waits for Python to exit.

## Session password fallback

When Service Management cannot register the daemon, Parrot requests administrator
authorization through macOS and starts the bundled helper with the same baked
interpreter path. A detached wrapper checks Parrot's PID and process start
time. It terminates its own helper job when Parrot exits or signals stop using
a marker in the private temporary session directory. The HTTP readiness check
runs before registration or authorization, so a manually started tunneld can
continue serving Parrot.
