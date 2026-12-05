# Parrot

Parrot is a free, open-source macOS proof of concept for setting a connected iPhone’s simulated GPS location. Phase 0 is a Swift command-line tool with a reusable Swift library and a Python helper. It works over USB and takes one pair of latitude and longitude coordinates at a time.

## Set up

1. Install the macOS Command Line Tools with Swift 6.4 and have Python 3.14 available. Parrot uses Swift Package Manager and requires macOS 14 or later.
2. From the Parrot folder, create the Python environment if it is missing, then build the tool.

   ```sh
   cd ~/Developer/Parrot
   python3.14 -m venv engine/.venv
   engine/.venv/bin/python -m pip install pymobiledevice3==11.69.1
   swift build
   ```

3. Plug in and unlock your iPhone. Select it in Finder to start pairing if needed, then tap **Trust** on the iPhone and enter its passcode.
4. On iOS 16 or later, turn on **Developer Mode** under **Settings → Privacy & Security**. Follow the prompts to restart the iPhone and confirm the setting.
5. For iOS 17 or later, open a second Terminal window, run the command below, and leave it running. Only the tunnel process needs `sudo`.

   ```sh
   cd ~/Developer/Parrot
   sudo "$PWD/engine/.venv/bin/python" -m pymobiledevice3 remote tunneld --host 127.0.0.1 --port 49151
   ```

## Run Parrot

In your first Terminal window, run these commands from the Parrot folder.

```sh
swift run parrot-poc devices
swift run parrot-poc status
swift run parrot-poc mount
swift run parrot-poc set 37.7749 -122.4194
```

- `devices` lists iPhones attached by USB. Phase 0 uses the first iPhone for the other CLI commands, so attach only the one you want to use.
- `status` reports trust, iOS version, Developer Mode, the developer disk image, and the tunnel. It displays **Unknown** when a setting cannot be read.
- `mount` prepares the phone’s developer services. The first mount can take a few minutes and may need internet access to download and personalize the image.
- `set` keeps simulation running while the command is open. Press **Ctrl-C** in that window to restore your real location and exit.
- `swift run parrot-poc clear` sends a standalone request to restore your real location.

Set `PARROT_ENGINE_DIR` to the engine folder if you move it. That folder must contain both `parrot_engine.py` and `.venv/bin/python`. By default, the CLI uses the engine folder in the source checkout it was built from.

## Troubleshooting

- **No iPhone found** — Unlock the iPhone, connect it directly with a USB data cable, and check that it appears in Finder.
- **Parrot cannot access the Mac’s USB device service** — Run the CLI from a regular Terminal window if the current environment restricts USB access.
- **Trust or pairing needed** — Select the iPhone in Finder and complete the trust prompt on the phone.
- **Developer Mode is missing** — Pair with Finder, then check **Settings → Privacy & Security** again.
- **Tunnel unavailable** — On iOS 17 or later, check that the second Terminal window is running the tunnel command above. If it is running, reconnect the unlocked phone and check `status` again.
- **Image mount failed** — Keep the phone unlocked and check the internet connection. Run `mount` again before trying `set`.
- **Swift cannot write its compiler cache** — If building in a restricted workspace, run `CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-module-cache" swift build` to keep that cache in the checkout.

Phase 0 was verified without an attached iPhone. The verification workspace blocked access to the Mac’s USB device service, so the empty-device result was checked with a stubbed USB lookup. USB discovery, pairing, mounting, and simulating or clearing location still need testing on hardware.
