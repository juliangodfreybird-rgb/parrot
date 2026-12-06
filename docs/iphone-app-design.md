# Parrot for iPhone (standalone) - research and design

Date: 2026-12-06. Status: research only, nothing built or tested on a phone.
Confidence tags: [V] verified in primary source (repo code/README read), [S] secondary/community source, [I] inference, to be proven by the spike.

## Plain-English summary (for the owner)

- **Can it be done?** Very likely yes. Existing free apps (StikDebug, SideStore) already make an iPhone talk to its own developer services with no Mac nearby, and StikDebug already ships a "Location Simulator" built this way. Parrot-on-iPhone would use the same trick.
- **How it works.** The phone is tricked into "connecting to itself". A free App Store VPN-style app (LocalDevVPN, which makes a private loop on the phone and sends no data anywhere) gives the phone a private address that points back at itself. Parrot then uses a "pairing file" (a trust key made once on your Mac) to log into the phone's own developer tools and tell them "pretend the GPS is here".
- **One-time setup on your Mac:** (1) install Parrot on the phone with Xcode and your free Apple ID, (2) create the pairing file on the Mac and send it to the phone (AirDrop/Files), (3) turn on Developer Mode on the phone, (4) install the loopback VPN app. After that no Mac is needed, except to re-install every 7 days (free Apple ID rule) unless SideStore is used to refresh it.
- **Big catches.**
  - The fake location only lasts while Parrot keeps its connection open. If iOS closes Parrot, the real location returns. Parrot must keep itself alive in the background (silent audio + location background modes, as StikDebug does). Expect occasional drops. Rebooting the phone clears the fake location and the developer disk image (it must be mounted again).
  - Changing or resetting the passcode, or updating iOS, can invalidate the pairing file; you re-make it on the Mac.
  - Apple does not support this. It cannot go on the App Store (and we are not trying to). It could break with any iOS update.
  - Free Apple ID: app expires every 7 days, max 3 sideloaded apps at once, limited App IDs per week.
  - Friends can install it too (SideStore + our .ipa), but each friend needs their own pairing file made on a computer (or on-device on iOS 27+) and their own free Apple ID.
- **Cost:** 0. **Do we need to install Rust?** No. A ready-made prebuilt library exists. Only full Xcode is needed.
- **Recommended next step:** run the 45-minute spike in section 6 using the existing StikDebug app first (zero code) to prove the path on your exact iOS version, then build.

---

## 1. Mechanism on iOS 17.0 to 26.x / 27

### Which service
- **Modern path (iOS 17+):** DVT channel `com.apple.instruments.server.services.LocationSimulation` on the Instruments remote server (`com.apple.instruments.dtservicehub` over RSD), methods `simulateLocationWithLatitude:longitude:` and `stopLocationSimulation`. [V] Same identifier is in the pymobiledevice3 11.69.1 source already in `engine/.venv/.../services/dvt/instruments/location_simulation.py`, and idevice's `idevice/src/services/dvt/location_simulation.rs` (opens that channel; `clear()` calls `stopLocationSimulation`). idevice FFI: `location_simulation_new/set/clear/free` (ffi/src/dvt/location_simulation.rs) on top of `remote_server_connect_rsd`. [V]
- **Legacy path:** `com.apple.dt.simulatelocation` over plain lockdown; idevice's own FFI comment says it is "the location_simulation api for iOS 16 and below" and needs a mounted DDI (`lockdown_location_simulation_*`). [V] Use only as fallback for pre-17 phones; not needed for our target.

### How the phone reaches its own services (the tunnel)
- RSD/DVT services on iOS 17+ are only reachable through a secure tunnel. Two ways the tunnel is made, both implemented in idevice:
  1. **CoreDeviceProxy** (lockdown service, needs a *lockdown* pairing file): `core_device_proxy_*` + `tunnel_tcp_stack` (userspace TCP, so no OS-level VPN of our own is required). [V] ffi/Cargo.toml features.
  2. **RemotePairing ("rppairing")** (needs an *rppairing* file, Ed25519 keys): `rp_pairing_file_*`, `tunnel_create_rppairing`. StikDebug's current code uses this one: it connects to target IP **10.7.0.1** (default, `DeviceConnectionContext.swift`) on the device's RemotePairing port (found via Bonjour or manual override), builds the tunnel, then does the RSD handshake. [V] Our app should support rppairing first (it is what StikDebug on iOS 17.4 to 27 does), lockdown/CoreDeviceProxy as fallback.
- The loopback VPN is what makes 10.7.0.1 route back to the phone itself (section 4). [S] The role is described in StikDebug's README only as "must be on"; the address mapping is inferred from the default IP.

### Developer Disk Image (DDI)
- Needed: yes. The DVT/instruments services only exist when the (personalized, on iOS 17+) DDI is mounted. [V] StikJIT docs say JIT fails without it; the idevice FFI exposes `image_mounter_mount_personalized(_rsd)`, `image_mounter_query_developer_mode_status`, `image_mounter_query_nonce`, etc. [V]
- Can the phone mount it itself: yes. StikDebug has a "DDI Mount" feature that downloads the image files into the app's Documents/DDI over HTTPS and mounts them through idevice (`DeveloperDiskImageService.swift`, `mountDDI.swift`: `mountPersonalDDI`). [V] Another app (iCTRL) also mounts DDI without a Mac. [S] Personalization needs Apple's signing server (TSS) from the app, and the image files must come from somewhere (Xcode's DDI files hosted publicly) - the exact download source and license of those files is unresolved; [I] we can instead let the owner mount once from the Mac (Parrot Mac already does DDI mounting in `engine/parrot_engine.py`, `ddi_mounted`/`uses_personalized_image`).
- A mount lasts until the phone reboots, so re-mount after each reboot. [S] (StikJIT docs via search summary.)

### Developer Mode
- Required for DDI mount and developer services on iOS 16+. The pymobiledevice3 engine already checks `client.has_developer_mode`. [V] The toggle (Settings > Privacy & Security > Developer Mode, restart) appears only once the phone has seen a developer-signed app or has been set up by Xcode. [S, standard Apple behavior] Our app should call `image_mounter_query_developer_mode_status` and show instructions.

### Backgrounding / locked screen / persistence
- idevice's own doc for the location client: "a connection must be maintained to keep location simulated." [V] So the simulated location does **not** persist after the channel/tunnel closes; the app must stay alive and connected.
- StikDebug's approach [V]: Info.plist `UIBackgroundModes` = `audio`, `location`, `fetch`; a `BackgroundAudioManager` (AVAudioEngine playing silence) and `BackgroundLocationManager` (CLLocationManager, `allowsBackgroundLocationUpdates`, 3 km accuracy) are started while a simulation is active; `LocationSimulationSession` also **re-sends the coordinate every 4 seconds** on a timer. Background modes are Info.plist keys, not paid entitlements, so a free profile can use them. [I, to confirm in spike]
- Screen lock is fine as long as the app stays running; the VPN must also stay on. Force-quitting Parrot, a crash, an iOS memory kill, VPN disconnect, or reboot ends the simulation. Plan: foreground "Active" indicator, local notification when the session drops.
- Interaction with real Core Location use by the same app: the app itself will receive the spoofed location (it is system-wide). Harmless.

### How to clear
- Send `stopLocationSimulation` (idevice `location_simulation_clear`). Also cleared by closing the channel/tunnel, killing the app, or rebooting. [V/I]

## 2. Library choice

| Option | Verdict |
|---|---|
| **idevice (Rust) + C FFI + Swift binary package** | Chosen. License **MIT** (LICENSE.txt, Copyright 2026 Jackson Coxson) [V]. Latest release v0.1.68 (2026-09-15) with asset `idevice-xcframework-v0.1.68.zip` (~214 MB zip) [V]. Used by StikDebug, CrossCode, Protokolle [V README]. |
| pymobiledevice3 on iOS | No (needs Python interpreter; GPL-3 for pmd3 itself, check before any reuse). Stays Mac-only (Parrot Mac engine). |
| libimobiledevice | Does not support iOS 17 tunnels/RSD well; README of idevice says it "has not been seriously updated". [V] |
| Write our own protocol stack in Swift | Months of work; no. |

- **Swift integration:** repo has `swift/Package.swift` with two binary targets, `IDevice` (`IDevice.xcframework`) and `plist` (`plist.xcframework`), iOS 12+, macOS 11+. The release xcframework slices: iOS device (arm64), iOS simulator, macOS, Mac Catalyst (from the `justfile` `xcframework` target). The FFI crate enables all features by default (`default = ["full","aws-lc"]`) and includes `location_simulation`, `dvt`, `core_device_proxy`, `tunnel_tcp_stack`, `rsd`, `remote_pairing`, `mobile_image_mounter`, `heartbeat`. [V]
- **Rust toolchain needed? No** if we use the release xcframework: download zip, verify it, drop `IDevice.xcframework` (+ `plist.xcframework`) into the iOS project (local SwiftPM binary target or XcodeGen `framework`). Nothing to compile. Still checksum it and pin v0.1.68 (README: "Breaking changes will happen at each point release until 0.2.0. Pin your version.") [V]. Also note: README says the xcframework in releases is built with `IPHONEOS_DEPLOYMENT_TARGET=17.0` and `--features obfuscate` for the device slice. [V]
- **If we ever must build it ourselves** (e.g. to strip features/size or patch): no sudo needed.
  1. `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path` (installs to `~/.cargo` and `~/.rustup`; the script itself installs rustup under the user home; with `--no-modify-path` it does not touch shell profiles - then `source ~/.cargo/env` per shell).
  2. `~/.cargo/bin/rustup target add aarch64-apple-ios aarch64-apple-ios-sim` (add `x86_64-apple-ios` only for the Intel simulator).
  3. Needs full Xcode (clang + iPhoneOS SDK, `xcrun --sdk iphoneos`), `cbindgen` is a build dependency (pulled by cargo), `just` optional (`brew install just` if the owner has Homebrew; otherwise run the cargo lines from the `justfile` by hand: `cargo build --release --target aarch64-apple-ios --features obfuscate` inside `ffi/` with `BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path)"`, `IPHONEOS_DEPLOYMENT_TARGET=17.0`). The `aws-lc` default crypto backend needs cmake for some targets; the justfile switches Catalyst to `ring`. [V justfile]
- **Mac environment note:** `xcodebuild -version` currently fails because the active developer dir is Command Line Tools, but `/Applications/Xcode.app` exists. Builds must use `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (no sudo, no `xcode-select -s`). `xcodegen` is at `/opt/homebrew/bin/xcodegen`.
- **Caveats:** the idevice repo has an `AI.md` policy: AI-generated code is allowed only if the human fully reviews it, and PR text/discussion may not be AI-written. We are consumers not contributors, but do not file AI-written issues/PRs. [V] Also "idevice-ffi" says bindings are "best-effort" maintained. [V]
- **Clean-room rule for us:** read StikDebug (AGPL-3.0) and SideStore (AGPL-3.0) only for understanding. Do not copy their code (copying would force Parrot to be AGPL). Use idevice's header `idevice.h` (MIT) and write our own Swift.

## 3. Pairing file

There are **two different files** (iloader places both automatically): [V iloader README]
- **Lockdown pairing record** (`<UDID>.plist`): keys `DeviceCertificate`, `HostCertificate`, `HostPrivateKey`, `RootCertificate`, `RootPrivateKey`, `HostID`, `SystemBUID`, `WiFiMACAddress`, `EscrowBag`, optional `UDID`. This is exactly what idevice's `PairingFile` parses (`idevice/src/pairing_file.rs`). [V] pymobiledevice3 11.69.1 writes the same dict.
- **RemotePairing record ("rppairing")**: idevice's `RpPairingFile` plist has `public_key` (32 B Ed25519), `private_key` (32 B), `identifier` (string), optional `alt_irk` (16 B). [V rp_pairing_file.rs] pymobiledevice3's `remote_<UDID>.plist` has `public_key`, `private_key`, `remote_unlock_host_key`, `peer_alt_irk` and no `identifier` (`remote/tunnel_service.py` `save_pair_record`). [V] So they are **not byte-compatible**: a converter would rename `peer_alt_irk` to `alt_irk` and add `identifier`, but what `identifier` must be (host id vs device UDID) is unverified. [I] **Do not hand-convert; spike item.**

### Generating on the Mac (no iPhone contacted in this research)
- **Lockdown record via pymobiledevice3 (already in `engine/.venv`):** `pymobiledevice3 lockdown pair` then `pymobiledevice3 lockdown save-pair-record <out.plist>` (CLI source `cli/lockdown.py`: `save-pair-record` dumps `service_provider.pair_record` with the help text "it grants access to the device"). Under the hood `LockdownClient.pair()` creates certificates, sends `Pair`, user taps Trust, saves `EscrowBag`. The Mac usually already has this record in `/var/db/lockdown/<UDID>.plist` (usbmuxd) which `get_preferred_pair_record` reads first. [V] Reading `/var/db/lockdown` may need root; prefer asking usbmuxd (`pair_records.get_usbmux_pairing_record`).
- **rppairing record:** pmd3 `remote pair` / `remote pair-wireless` / the iOS-27 `remote ...pairable-host` flow create `remote_<UDID>.plist`, but the format differs (above). The easiest verified route is **iloader** (MIT source, Mac app; "Manage Pairing File > Place", it generates and places both record types into StikDebug/SideStore etc. [V]) or the `idevice` tools zip (`idevice-tools-macos-arm-v0.1.68.zip`, release asset [V]; StikDebug's PAIRING.md names iloader as the Method 2). A third path, long term: Parrot Mac itself can embed idevice's `rp_pairing_file_generate` and `pair` feature to produce the exact format. [I]
- **iOS 27+ shortcut:** StikDebug's PAIRING.md says on iOS/iPadOS 27 or later the app "can generate and save its own pairing file without a computer" (Settings > Pair a Device). Source code: `OnDevicePairingService.swift` (uses `_remotepairing-pairable-host._tcp` Bonjour and a PIN). [V] The standalone Parrot app could do this on 27+ using idevice's `remote_pairing` features, removing the Mac entirely. Needs iOS 27 and Local Network permission, Developer Mode. Treat as phase 3.

### Getting it onto the phone
1. **Document picker import** (best): Mac exports `parrot-pairing.plist`; AirDrop to phone, "Save to Files", Parrot uses `UIDocumentPickerViewController` (`.plist`, `asCopy: true`) and copies it into its own storage. StikDebug does the same, and also accepts files placed by iloader into the app container. [V]
2. iloader/Xcode "place file" into the app container (needs `UIFileSharingEnabled`). StikDebug sets that key. [V]
3. Not recommended: iCloud Drive/Messages/email (leaves copies). After import, delete the source file from Files/AirDrop Downloads and the Mac Downloads.

### Security
- The pairing file is full trust: whoever holds it, while on the same network path as the phone (or on the phone's loopback), can mount images, install apps, run debuggers, read files in app containers, and simulate location. StikDebug warns: "Keep your pairing file private" and that changing the passcode invalidates it. [V PAIRING.md]
- Storage plan for Parrot: on import, parse and store the raw plist bytes in the **Keychain** (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so background mode works while locked after first unlock, never synced), delete the imported copy; hold in memory only while connected. If that proves awkward with the FFI (which wants path or bytes: `idevice_pairing_file_from_bytes` and `rp_pairing_file_from_bytes` exist [V]), fall back to a file in the app container with `NSFileProtectionCompleteUntilFirstUserAuthentication`, excluded from backup (`isExcludedFromBackup`). StikDebug stores `pairingFile.plist` in Documents and applies file protection (`PairingFileStore.swift`). [V]
- Never log the file; never include it in crash/diagnostic output; "Forget pairing" button wipes it. Revoking trust for real: Settings > General > Transfer or Reset > Reset > Reset Location & Privacy, or on the Mac `pymobiledevice3 lockdown unpair`.

## 4. The loopback VPN

- **LocalDevVPN** (App Store id6755608044, iOS 14+): "A VPN that works with SideStore and StikJIT", offline, "All traffic stays on-device", editable device IP / tunnel IP / subnet mask, one-tap connect, optional auto-connect. [V github.com/seomin0610/LocalDevVPN is a fork of jkcoxson/LocalDevVPN; App Store listing found via search] Defaults not documented on the page; StikDebug targets 10.7.0.1 so the default tunnel config presumably maps that. [I] License text not shown; treat as closed-use app we never bundle.
- **StosVPN**: same family, fork of SideStore/StosVPN; license unconfirmed. [V partial] StikDebug README says "such as LocalDevVPN". [V]
- **WireGuard** loopback config (older approach, with em_proxy for SideStore): works but LocalDevVPN is described as "more stable than WireGuard". [S]
- **Alternatives:** (a) skip the VPN: if idevice's `tunnel_tcp_stack` is used over a lockdown/CoreDeviceProxy path, the device must still be reachable on a loopback-ish address, which on iOS needs *some* VPN-type route because apps cannot connect to their own device's lockdownd on the Wi-Fi IP. [I] (b) Our own NEPacketTunnelProvider requires the Network Extension entitlement, which a free Apple ID cannot have. (c) Apple DTS says: no support for this idea (NE only for VPNs; "DTS does not support it"). [V developer.apple.com/forums/thread/853760]
- So: keep LocalDevVPN as a documented prerequisite (not bundled); app checks reachability of 10.7.0.1 and shows "Turn on LocalDevVPN" if not.
- Important: a VPN profile can be only one at a time; if the owner uses another VPN it conflicts. Also Local Network permission prompt (`NSLocalNetworkUsageDescription`, Bonjour keys `_remotepairing._tcp` etc.) as StikDebug's Info.plist shows. [V]

## 5. Install and 7-day refresh with a free Apple ID

**(a) Owner via Mac (recommended):** `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project ... -scheme ParrotPhone -destination 'generic/platform=iOS' -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM=<Personal Team ID> CODE_SIGN_STYLE=Automatic` then install with `xcrun devicectl device install app --device <id> Parrot.app` (devicectl contacts the phone: this is a step for the owner, not for this research). Xcode must have the Apple ID added once (Settings > Accounts) so a Personal Team exists. Re-run weekly. [I; standard Xcode flow] Bundle ID must be unique to the Apple ID (e.g. `app.parrot.phone.<suffix>`). Developer Mode must be on for the phone to run it.

**(b) SideStore for the owner and friends:** SideStore (AGPL-3.0) refreshes apps in the background on the device itself using its own VPN and a pairing file, to avoid the 7-day expiry without a computer. [V SideStore README] It can sideload apps from IPA files [S; the README does not say so; iloader README says "Imports any IPA"], and we can host an AltStore-style source JSON. Friends need: a computer once (iloader installs SideStore and places the pairing file), their own free Apple ID, and our unsigned/dev-signed `.ipa` (SideStore re-signs with the friend's certificate, which means we must ship an `.ipa` signed ad hoc or unsigned; no paid cert required). Constraint: SideStore itself uses one of the 3 app slots and uses the same LocalDevVPN, so Parrot + SideStore + (StikDebug) already fills the budget. LiveContainer can run several apps inside one slot [S], but Parrot must run unmodified inside a container, and the VPN/background-audio behavior inside LiveContainer is untested. [I]

**(c) Others:** AltStore Classic (needs a Mac/PC running AltServer on the same Wi-Fi every week), Sideloadly (computer, free ID), iloader (MIT, imports any IPA, manages certs/App IDs [V]). A paid Developer Program account ($99/yr) gives 1-year signing and NE entitlement but is out of scope.

**Free-account limits:** about 3 active sideloaded apps per device and about 10 new App IDs per 7 days, 7-day profile expiry. [S] The Apple forum thread confirms the "10 per 7 days" error exists for free accounts but cites no official number and does not mention the 3-app limit [V thread/705834], so the figures are community-reported; confirm in the spike. Practical rule: never change the app's bundle ID or capabilities weekly; refresh re-uses the same App ID.

## 6. Risks, unknowns, spike, build plan

### Risks / unknowns
1. **Persistence under iOS background rules** (biggest). Silent-audio + location keepalive is a known community hack; iOS 26/27 may kill it; App Store policy irrelevant for us but battery use is high. Mitigation: 4 s re-send, status UI, notification on drop.
2. **Apple changes.** StikDebug lists 17.0 to 17.3 unsupported (different protocol), 17.4 to 18.x "Stable", 26.0+ "Limited App Availability", and its build requires Xcode 27 [V README]. It also notes StikDebug is no longer on the App Store. So Parrot-iPhone support floor is **iOS 17.4**, and each iOS point release can break lockdown/tunnel behavior (mirror warns lockdownd "dropping connections" [S]).
3. **rppairing file creation on a Mac** is not available from pmd3 without conversion; use iloader or idevice tools; verify format in spike.
4. **DDI source/personalization on-device** (files, TSS, license) unresolved; fallback to a one-time Mac mount.
5. Passcode change/reset invalidates pairing [V]. iOS reboot clears DDI mount and fake location.
6. **Licensing/IP:** idevice MIT fine; StikDebug/SideStore AGPL (do not copy); LocalDevVPN/StosVPN third-party (do not bundle). Binary size ~ large xcframework; the device slice alone is much smaller than the 214 MB zip.
7. **Policy:** location spoofing can violate terms of games/apps and laws in some contexts; keep Parrot's existing disclaimer.
8. Apple guidance: DTS does not support this kind of use [V]. Fine for sideload, no App Store.
9. Xcode 27 may be required to build for iOS 27 devices; owner's Xcode version unknown (CLT is the active developer dir).

### Spike (about 45 minutes, owner does it; no code from us)
Goal: prove the full path with off-the-shelf pieces before writing any app.
1. On the phone: Settings > Privacy & Security > turn on Developer Mode (restart). Note iOS version (needs 17.4+).
2. On the Mac: install iloader (github.com/nab138/iloader). Sign in with the free Apple ID. Install **StikDebug** (use its AltSource/IPA) through iloader. Use "Manage Pairing File > Place" for StikDebug. Note any errors.
3. On the phone: install LocalDevVPN from the App Store, turn it on, accept the VPN profile.
4. Open StikDebug > Settings: check "Developer Disk Image" mounts (note if it downloads and mounts successfully without the Mac).
5. Use StikDebug's Location Simulator: set a pin, tap Simulate. Open Apple Maps and confirm the blue dot moved. Record: did it work with Wi-Fi off? With LTE only?
6. Lock the phone for 5 minutes, then unlock: still moved? Switch to other apps for 10 minutes: still moved? Note battery drop and whether a notification/indicator is shown.
7. Force-quit StikDebug and confirm the real location returns (proves persistence rule). Tap Stop and confirm clear.
8. Disconnect the Mac cable the whole time after step 2 (and shut the Mac) to confirm "no Mac present".
9. Wait until day 7 or inspect the profile expiry: note the refresh behavior (use SideStore if installed).
10. Report back: iOS version, results of 5 to 7, and which of the two pairing files StikDebug accepted. If 5 and 6 pass, we proceed; if 6 fails, redesign around foreground-only use.

### Phased build plan (Claude agent swarm; Claude = contracts/config/glue, per saved role split)
- **Round 0 (planner, Claude):** repo scaffolding: `project.yml` iOS target `ParrotPhone` (min iOS 17.4), local binary package for `IDevice.xcframework` v0.1.68 with checksum script `scripts/fetch-idevice.sh`, Info.plist (`UIBackgroundModes` audio+location, `NSLocalNetworkUsageDescription`, `NSBonjourServices`, `NSLocationWhenInUse`), protocol contracts: `DeviceLink` (connect/mount/set/clear/status), `PairingStore`, `KeepAlive`.
- **Round 1 (parallel):** (A) Swift wrapper over idevice FFI with a fake/mock for tests; (B) PairingStore (document picker import, Keychain, validation of both plist shapes, forget); (C) KeepAlive (silent audio, background location, drop notifications); (D) UI reuse from `App/ParrotPhone` (map picker, saved places, status); (E) Mac-side helper script/UI to export the pairing file (`scripts/make-pairing.sh` using pmd3 `lockdown save-pair-record` or iloader instructions) and owner setup guide.
- **Round 2:** integration: tunnel (rppairing first, lockdown fallback), DDI/developer-mode status checks and guidance, RSD, DVT location set/clear, 4 s resend, reconnect/backoff, VPN-reachability check.
- **Round 3 (needs the owner's phone):** run device test matrix from the spike on iOS 17.4/18/26/27 as available; tune keepalive; battery measurements; fix.
- **Round 4:** optional: DDI mounting on the phone, iOS 27 on-device pairing, routes/joystick reuse from Mac Parrot, SideStore source JSON for friends, `docs/setup-guide.md` for non-technical users.
- **Always:** after each round, `/codex:review` (or adversarial review for the tunnel/keepalive code); security pass on pairing storage.

## Sources
- idevice repo: https://github.com/jkcoxson/idevice (README, LICENSE.txt MIT, `ffi/Cargo.toml`, `ffi/build.rs`, `ffi/src/*.rs`, `idevice/src/services/dvt/location_simulation.rs`, `idevice/src/pairing_file.rs`, `idevice/src/remote_pairing/rp_pairing_file.rs`, `justfile`, `swift/Package.swift`, `AI.md`); release v0.1.68: https://github.com/jkcoxson/idevice/releases/tag/v0.1.68
- StikDebug (AGPL-3.0): https://github.com/StephenDev0/StikDebug (README, `PAIRING.md`, `Info.plist`, `Services/LocationSimulationSession.swift`, `Services/BackgroundAudioManager.swift`, `Services/BackgroundLocationManager.swift`, `Device/JITEnableContext.swift`, `Device/DeviceConnectionContext.swift`, `Services/DeveloperDiskImageService.swift`, `Support/PairingFileStore.swift`). Read for understanding only.
- SideStore (AGPLv3): https://github.com/SideStore/SideStore ; iloader (MIT): https://github.com/nab138/iloader ; LocalDevVPN: https://github.com/seomin0610/LocalDevVPN and https://apps.apple.com/app/id6755608044 ; StosVPN: https://github.com/Alz97/StosVPN
- Apple Developer Forums: https://developer.apple.com/forums/thread/853760 (DTS: not supported) ; https://developer.apple.com/forums/thread/705834 (free account App ID limit)
- Local: pymobiledevice3 11.69.1 source in `engine/.venv/lib/*/site-packages/pymobiledevice3` (`cli/lockdown.py` `save-pair-record`, `pair_records.py`, `lockdown.py` `pair`, `remote/tunnel_service.py` `save_pair_record`, `services/dvt/instruments/location_simulation.py`).
- Secondary/community (marked [S]): StikJIT docs on DDI persistence until reboot; SideStore/LiveContainer free-account limit guides found via search; iCTRL DDI mounting.
