# Parrot

Parrot is a free macOS app that makes a USB-connected iPhone report a location
you choose. You can teleport, walk, bike or drive a route with realistic speed,
wander around a town or park, or act out a day at a house.

## Requirements

- macOS 14 or later
- An iPhone with iOS 17 or later, and a USB cable
- Developer Mode turned on in the iPhone (Settings → Privacy & Security)

## Install

The quickest way is to paste this into Terminal. It downloads the latest release
into Applications, clears the first-open warning and opens Parrot. Quit Parrot
first if you are updating.

```bash
curl -fL -o /tmp/Parrot.zip https://github.com/juliangodfreybird-rgb/parrot/releases/latest/download/Parrot.zip && rm -rf /Applications/Parrot.app && ditto -x -k /tmp/Parrot.zip /Applications && xattr -dr com.apple.quarantine /Applications/Parrot.app; open /Applications/Parrot.app
```

To get the drag-to-Applications window instead:

```bash
curl -fL -o /tmp/Parrot.dmg https://github.com/juliangodfreybird-rgb/parrot/releases/latest/download/Parrot.dmg && open /tmp/Parrot.dmg
```

Or install it by hand:

1. Open `Parrot-1.1.dmg` from the Releases page and drag **Parrot** onto
   **Applications**. Keep it in `/Applications`.
2. The first time you open it, macOS says it can't verify the app, because
   Parrot is free and not notarized by Apple. To allow it:
   - macOS 15 or later: open Parrot once, then go to **System Settings →
     Privacy & Security**, scroll down and click **Open Anyway**.
   - macOS 14: right-click Parrot in Applications and choose **Open**.
   - Or, in Terminal: `xattr -dr com.apple.quarantine /Applications/Parrot.app`
3. Only do this for a copy you got directly from someone you trust.

Building from source? `scripts/build-release.sh` makes the zip and dmg in
`dist/`, and `scripts/install-parrot.sh` installs `dist/Parrot.app` for you.

On first launch choose **Set up iPhone connection**. macOS asks for your Mac
password once. Parrot then downloads a pinned Python and connection tools (this
needs internet) and installs a background service:

- `/Library/Application Support/Parrot/` (Python, daemon, socket, state)
- `/Library/LaunchDaemons/app.parrot.tunneld.plist`
- `/Library/Logs/Parrot/` (logs)

The service starts at boot but only opens phone tunnels while Parrot is running.
**Settings → iPhone connection → Repair** reinstalls it. **Uninstall connection
service** removes it; restore your real location first.

Then plug in and unlock the phone, tap **Trust**, turn on Developer Mode, and
let Parrot prepare the developer tools (a few minutes, internet needed).

## Install Parrot on your iPhone

Plug in and unlock the iPhone, then choose **Install on iPhone…** in the Mac
app and sign in with your Apple ID. With a free Apple ID the iPhone app expires
after 7 days. Tick **Remember for automatic renewal** and Parrot renews it while
the Mac app is running and the phone is on USB or the same Wi-Fi. Your Apple ID
and password are then saved in this Mac's Keychain. Details:
[installer/README.md](installer/README.md).

## Using Parrot

- **Teleport**: search or click the map, then go there. Drop a pin by clicking.
- **Route**: set a start and end (add stops if you like), pick walk, bike or
  drive, and play. Speed follows speed limits, traffic and stop signs, with
  natural lag. **Use real roads** follows actual roads; otherwise the path is a
  straight line.
- **Wander**: pick Town or Park and a radius. Parrot walks or bikes around
  real paths and lingers at favorite spots.
- **House**: draw or choose a house, choose an activity level and a bedroom,
  and Parrot moves around it like someone at home.
- **Saved & GPX**: save places and routes, and import or export GPX files.
- **Settings**: **Advanced controls** shows extra route options. **Units**
  switches miles and kilometers. **Cell towers** lets you download tower data
  for a country using a free OpenCelliD token, for better signal estimates.
  **About & credits** lists versions and attributions.
- **Restore real location**: stops simulation and returns the phone to its real
  GPS. Do this before quitting, unplugging, or uninstalling.

## Privacy

No analytics or Parrot accounts. Parrot contacts:

- Valhalla (routing) and Overpass (map data), both OpenStreetMap-based public
  services, only when **Use real roads** is on, and for Wander.
- OpenCelliD only when you download cell towers. Your routes are never sent.
- Apple Maps for map tiles and place search.
- Apple sign-in and developer services, only when you install or renew the
  iPhone app.
- PyPI and the Python release host, only during setup or Repair.

## Security

Parrot is self-signed, without Apple notarization. Accepted risks: malware
on your Mac account could tamper with the app and gain root if you approve the
password prompt; the service runs third-party Python as root (pinned and
hash-checked, but not audited); and local processes running as you can use the
connection service. Approve the prompt only right after clicking Set up,
Repair, or Uninstall. Details: [App/TunnelHelper/README.md](App/TunnelHelper/README.md).
Third-party licenses: [NOTICE](NOTICE).

## Troubleshooting

- **Phone not found**: use a data cable, unlock the phone, check it shows in
  Finder, and try Repair.
- **Trust prompt**: unlock the phone and tap **Trust**; reconnect if it
  never appears.
- **Developer Mode**: turn it on in Settings → Privacy & Security, then restart
  the phone when asked.
- **Connection service not running**: Settings → iPhone connection → Repair.
- **Location stuck**: click **Restore real location**. If that fails, reconnect
  the cable or restart the phone.

## Developer notes

Needs Xcode with Swift 6.4 and XcodeGen.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build && swift test
xcodegen generate
xcodebuild -project Parrot.xcodeproj -scheme Parrot -configuration Debug \
  -derivedDataPath build/DerivedData build
python3.14 -m venv engine/.venv        # optional dev engine
engine/.venv/bin/python -m pip install pymobiledevice3==11.69.1
engine/.venv/bin/python -m unittest discover -s App/TunnelHelper -p test_connection_service.py
```

`PARROT_DEV_TUNNELD=1` makes the app use a manually started stock tunneld at
`127.0.0.1:49151` when the service is absent; `PARROT_ENGINE_DIR` points to a
different engine directory. Before a release, test a real install, restart,
Repair and Uninstall with a physical iPhone.
