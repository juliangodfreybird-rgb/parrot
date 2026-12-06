# Parrot connection service

Parrot opens iPhone developer tunnels through a small root LaunchDaemon. Apple's
approve-once `SMAppService` registration needs Apple-issued signing and
notarization, which Parrot's ad-hoc build does not have. Instead,
**Set up iPhone connection** installs a standard system LaunchDaemon with one
macOS administrator prompt.

## Installation and ownership

**Set up iPhone connection** prompts once through macOS. The build hashes the
installer, daemon, and Python requirements file and embeds the SHA-256 digests in
the Swift executable. After authorization, the privileged shell stages the
required files in a private root-owned directory and verifies the staged bytes
against those digests before running the installer. A clean environment and
absolute system tool paths keep the root process independent of shell startup
files and developer tools.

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
  **Uninstall connection service** tries to unload the job before waiting for
  the installer lock. Once it holds the lock it stops the job again in case a
  concurrent install restarted it, then removes the plist, runtime generations,
  socket and private state directories, and logs. The installer keeps the same
  root:wheel mode 600 `.install.lock` file in the root-owned application-support
  directory across uninstall and reinstall.

## Local socket and USB access

The daemon starts monitoring physical USB attachments when an authorized engine
requests a lease. The engine renews the lease every 15 seconds during idle
periods. When the last renewal is 60 seconds old, the daemon stops monitoring and
closes its tunnels. It checks the existing Lockdown pairing and attachment
identity before opening a tunnel. iOS 17.4 and later use the USB CoreDevice proxy.
iOS 17.0–17.3 use the older USB network interface and QUIC transport.

The socket lives at `/Library/Application Support/Parrot/run/<uid>/tunnels.sock`.
Its directory is owned by root, is mode 700, and grants the installing account
search access through an ACL. The account can reach the socket without being able
to list the directory or replace its contents. The daemon also checks the peer
UID with `getpeereid`, and the Swift and Python clients verify that the server is
root. Repair by a different account transfers access to that account.

The daemon accepts two one-byte requests. The app's health check requests a cached
JSON snapshot of connected phones and RSD endpoints. The engine's request also
renews the lease. Both close after replying. The daemon caps active connections
at eight and gives each one 750 ms to read the request and send the snapshot.

Any process running as the installing user can renew a lease. While a tunnel is
open, any local process that finds its RSD endpoint can still reach it over the
Mac's `utun` interface. The root daemon processes data from trusted USB devices
with the pinned libraries. The older QUIC path briefly
suspends Apple's `remoted` during establishment. It resumes it during ordinary
cleanup, but a forced kill during that window can interrupt Apple's developer
connections. Rebooting the Mac resets that state.

## Accepted risks

- The app is ad-hoc signed. Malware running as your account could alter the app
  and then ride along when you approve the administrator prompt. Approve it only
  right after you click Set up, Repair, or Uninstall yourself.
- The installer, daemon, and Python packages run as root. Pinned versions and
  SHA-256 hashes fix what is installed but do not protect against bugs in it.
- Any process running as the installing user can use the socket and renew a
  lease. While a tunnel is open, local processes that find its RSD endpoint can
  reach the phone's developer services.
- pymobiledevice3 is GPL-3.0 software run as a separate process (see NOTICE).

The [security section in the main README](../../README.md#security) summarizes
these for users.

## Verification

From the checkout, run the fake-root installer and daemon tests with the
development Python.

```sh
engine/.venv/bin/python -m unittest discover -s App/TunnelHelper -p test_connection_service.py
```

The fake-root run creates its layout inside the checkout and exercises install,
repair and uninstall. The socket and lease tests use local socket pairs and
fake devices. A real administrator prompt, launchd bootstrap, and physical iPhone
verification are needed to test the system integration. See the [developer
test procedure](../../README.md#developer-notes).
