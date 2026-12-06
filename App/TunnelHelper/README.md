# Parrot connection service

Parrot's ad-hoc signature works for a local app build. Apple's approve-once
`SMAppService` daemon registration requires Apple-issued signing and notarization.
Parrot uses a standard system LaunchDaemon installed with macOS administrator
authorization. [Apple's signing guidance](https://developer.apple.com/forums/thread/799910)

## Installation and ownership

**Set up iPhone connection** prompts once through macOS. Parrot stages the installer,
daemon and lock file in a private root-owned directory and checks the staged bytes
against the bundle resources read before authorization. One installer transaction
performs all privileged changes. A clean environment and absolute system tool
paths keep the root process independent of shell startup files and developer tools.

- `/Library/Application Support/Parrot/` holds the root-owned runtime, daemon,
  socket directory and private service state. The app uses the installed Python to
  run its bundled engine as the current user. Development builds can still run the
  engine using their checkout's venv.
- Python is python-build-standalone **3.14.10**, release **20261201**, for the host
  architecture. The installer verifies the archive before extraction and creates
  a `--copies` venv. CLT Python 3.9.6 meets pymobiledevice3's top-level requirement,
  but exact pins including FastAPI 0.165.2 and IPython 9.19.1 require Python 3.11
  or later. The app engine also uses newer Python features.
  [Pinned Python release](https://github.com/astral-sh/python-build-standalone/releases/tag/20261201)
- All 92 packages in `requirements.lock` have exact versions and SHA-256 hashes
  from PyPI wheel metadata. Both supported Mac architectures have compatible
  wheels for macOS 14 and later. The installer requires hashes and installs
  wheels only, with dependency resolution disabled. It checks ownership, mode,
  symlink targets, interpreter version, venv and import paths, and dependency
  consistency before launchd runs the daemon.
  [pymobiledevice3 11.69.1 release](https://pypi.org/project/pymobiledevice3/11.69.1/)
- `/Library/LaunchDaemons/app.parrot.tunneld.plist` is root:wheel, mode 644.
  launchd starts the service at boot and restarts it with a ten-second throttle.
  Diagnostics go to `/Library/Logs/Parrot/tunneld.log`, with two rotation backups
  of about 1 MiB each. The log directory is mode 750 and files are created with a
  restrictive umask.
- **Repair** builds and checks a new runtime before replacing the active job.
  A launchd command failure during replacement triggers a rollback attempt.
  **Uninstall connection service** unloads that job and removes the plist, all
  runtime generations, the socket and private state directories, and the logs.

## Local socket and USB access

The daemon uses the pymobiledevice3 library to monitor physical USB attachments.
It checks the existing Lockdown pairing and attachment identity before opening a
tunnel for an iPhone. iOS 17.4 and later use the USB CoreDevice proxy. iOS 17.0–17.3
use the older USB network interface and QUIC transport. The daemon publishes at
most one entry per trusted phone and removes the entry when the tunnel closes or
the phone detaches.

On each connection to `/Library/Application Support/Parrot/run/tunnels.sock`,
the daemon uses the kernel's `getpeereid` to allow the installing account's UID.
The root-owned socket directory prevents users from replacing the socket. The
socket accepts connections for the UID check and yields no data to other users.
An authorized peer receives one bounded JSON snapshot of UDIDs and RSD endpoints,
then the connection closes. The daemon reads no commands and has no HTTP listener.
Both app clients also check that the peer is root. Repair by a different Mac
account transfers listing access to that account.

The socket restriction protects the listing and removes the stock server's
control and proxy endpoints. While a trusted phone is plugged in, any local
process that can find its RSD endpoint can still reach it over the Mac's
`utun` interface, as with manual tunneld. The root daemon processes data from
trusted USB devices with the pinned libraries. The older QUIC path briefly
suspends Apple's `remoted` during establishment. It resumes it during ordinary
cleanup, but a forced kill during that window can interrupt Apple's developer
connections. Rebooting the Mac resets that state.

The admin prompt authorizes the copy of Parrot that the user opens. Ad-hoc
signing provides no independent publisher authentication. Use a build from a
trusted checkout. The archive and wheel pins authenticate downloaded bytes
against the app's pins. They remain fixed until the app ships updated pins.

## Verification

From the checkout, run the fake-root installer and daemon tests with the
development Python.

```sh
engine/.venv/bin/python -m unittest discover -s App/TunnelHelper -p test_connection_service.py
```

The fake-root run creates its layout inside the checkout and exercises install,
repair and uninstall. The listing tests use fake devices and a local socket
pair. A real administrator prompt, launchd bootstrap, and physical iPhone
verification are needed to test the system integration. See the [developer
test procedure](../../README.md#test-a-real-install).
