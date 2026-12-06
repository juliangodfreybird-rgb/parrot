# Parrot

Parrot is a free, open-source macOS app for simulating GPS on a USB-connected
iPhone. It also includes a developer command-line tool. The app requires macOS
14 or later and uses an ad-hoc signature.

## Set up Parrot

1. Open Parrot and choose **Set up iPhone connection** in Setup or under
   **Parrot → Settings → iPhone connection**.
2. Approve the macOS administrator prompt. Parrot downloads and verifies Python
   and its connection tools, then installs a background service that starts
   automatically. You need internet access for this step.
3. Plug in and unlock your iPhone. Tap **Trust** when prompted. If needed, select
   the phone in Finder to start pairing.
4. Follow Setup to turn on **Developer Mode** in your iPhone's
   **Settings → Privacy & Security** and prepare the developer tools. Preparing
   the tools can take a few minutes and may need internet access.

The connection service starts automatically after a Mac restart. It opens iPhone
tunnels while Parrot is running and closes them within about a minute of the last
lease renewal. If you installed an earlier version of the service or it stops
responding, open **Settings → iPhone connection → Repair** and approve the
administrator prompt. To remove it,
restore your real location first, then choose **Uninstall connection service**
in the same pane and approve the administrator prompt. The app remains available
for future setup. See the [service and security details](App/TunnelHelper/README.md).

## Security

Parrot is a user-owned app with an ad-hoc signature. Malware running as your Mac
account could modify the app and then gain root access if you approve its
administrator prompt. This is the same risk as with an unsigned installer. Keep
Parrot in `/Applications` and approve the prompt only right after you click
**Set up iPhone connection**, **Repair**, or **Uninstall connection service**
yourself. Parrot builds the installer file hashes into its executable and checks
the staged copies before running them with administrator privileges.

The connection service runs third-party Python and packages as root. Parrot pins
their versions and checks their downloads against SHA-256 hashes. The pins fix
which code is installed and do not protect against bugs in that code.

## Build and run from source

Use Xcode with Swift 6.4 and XcodeGen.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodegen generate
xcodebuild -project Parrot.xcodeproj -scheme Parrot -configuration Debug \
  -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/Parrot.app
```

The app bundle includes the Python engine and can use the connection service's
installed Python. Developers using the CLI or a stock tunneld can make a
separate, unprivileged engine environment with Python 3.14.

```sh
python3.14 -m venv engine/.venv
engine/.venv/bin/python -m pip install pymobiledevice3==11.69.1
swift build
```

While the Parrot service is absent, the app and CLI can use a manually started
stock tunneld at `127.0.0.1:49151` when launched with `PARROT_DEV_TUNNELD=1`.
For the app, set the variable when launching `Parrot.app/Contents/MacOS/Parrot`
from Terminal. For the CLI, prefix the command with `PARROT_DEV_TUNNELD=1`.
Stop a manually started tunnel before testing the installed service with a phone. Set
`PARROT_ENGINE_DIR` to use a different developer engine directory containing
`parrot_engine.py` and `.venv/bin/python`.

```sh
swift run parrot-poc devices
swift run parrot-poc status
swift run parrot-poc mount
swift run parrot-poc set 37.7749 -122.4194
```

- `devices` lists iPhones attached by USB. The other CLI commands use the first
  iPhone.
- `status` shows trust, iOS version, Developer Mode, developer tools, and tunnel
  readiness. If the phone is missing, check that it appears in Finder.
- `mount` prepares developer services. If it fails, keep the phone unlocked and
  check your internet connection before trying again.
- `set` holds the simulated location while the command is open. Press **Ctrl-C**
  to restore your real location and exit. `swift run parrot-poc clear` sends a
  standalone restore request.

## Test a real install

1. Stop any manually started stock tunneld. Open the freshly built
   `build/DerivedData/Build/Products/Debug/Parrot.app` normally. In Setup, click
   **Set up iPhone connection** and complete the single administrator prompt.
   With no phone connected, Settings should report **Connection service is running**.
2. Plug in a trusted, unlocked iOS 17+ iPhone. Finish Developer Mode and developer
   tools setup, choose a location, and verify the simulated location on the
   phone. Restore the real location and check it on the phone. Unplug and
   reconnect the same phone and confirm it becomes ready again. If available,
   repeat with an iOS 17.0–17.3 phone to cover the older transport.
3. Quit and reopen Parrot, then verify that it reconnects without an
   administrator prompt. Restart the Mac and verify the same behavior. Test
   **Repair** while no simulated location is held. It should prompt once and
   return to **Connection service is running**.
4. In Settings, choose **Uninstall connection service** and approve once.
   Settings should return to **Set up iPhone connection**. Confirm the service
   plist, runtime, socket and state directories, and logs are gone. The
   application-support folder retains the root-only installer lock.
