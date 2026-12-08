# Parrot macOS installer probes

The standalone probe signs in to Apple, handles trusted-device or SMS verification, and lists developer teams. Read-only means the probe makes no developer-portal changes. Signing in can issue a session token and send 2FA challenges. It uses the installed Mac’s AuthKit/AOSKit through the local helper. The probe sends sign-in requests directly to Apple over TLS.

## Build and run

Use a Mac with Xcode or Command Line Tools and a macOS 14–26 SDK, a current stable Rust toolchain, Git and Python 3. The build fetches the pinned Git revisions and Cargo dependencies. If the default SDK is macOS 27 or later, set `SDKROOT` to an installed macOS 14–26 SDK before building. The MacAnisette revision rejects newer SDKs at compile time.

```sh
./scripts/build-signin-probe.sh
./installer/build/parrot-signin-probe
```

For a universal release, install the Rust targets with
`rustup target add aarch64-apple-darwin x86_64-apple-darwin`. The release script
uses full Xcode to compile both Swift slices with the macOS 26.5 SDK from
Command Line Tools. Set `DEVELOPER_DIR` to use a different Xcode installation,
or `SDKROOT` to select another supported SDK for the installer helpers.

The probe looks for `parrot-anisette` next to its own executable. Keep the probes and helper from the same build in a directory you or root own, with group and world write access disabled on the helper and directory. The probe rejects symlinks, opens the helper through the checked directory, and hashes a copy in a private 0700 temporary directory. It executes that copy only if its SHA-256 matches the digest baked into the probe. This keeps macOS path-based execution from reopening the original helper after verification.

Run the probe in a terminal and enter your own Apple ID, password and verification code when prompted. Password and verification code entry are hidden. The helper returns authentication headers through a private pipe and refuses to write to a terminal.

The probe does not save credentials, session tokens or anisette data. It wipes its owned email, password, verification code and parsed anisette buffers where practical. The staged isideload adaptation also wipes its owned anisette data and client strings on drop. isideload can retain the address and token and create other copies in plist and HTTP request buffers. Swift, Foundation and Apple's frameworks can also hold copies. These upstream allocations are outside the probe's zeroization guarantee. Tracing stays disabled. Errors print a category and a fixed hint. When Apple returns an authentication error message, the final line includes the Apple error code and message with sensitive text redacted. Team IDs appear in masked form.

## Step 2 provisioning

The same build also produces `installer/build/parrot-provision-probe`. Connect an unlocked iPhone by USB or use a paired iPhone on the same Wi-Fi, then run:

```sh
./installer/build/parrot-provision-probe
```

The probe checks the iPhone connection and installed app inventory before sign-in. It uses the same local sign-in and 2FA flow as step 1 and selects an active Personal Team. If several eligible teams are available, choose by masked ID. The App ID is `app.parrot.ParrotPhone.<TEAMID>`. The terminal masks the suffix because it contains the full team ID. Step 2 leaves installed apps untouched.

Each portal write has its own prompt. Enter the exact text `yes` to approve that operation. The probe checks existing device, certificate and App ID records before creating anything. After an uncertain create it re-lists the corresponding records. If Apple still hasn’t confirmed the result, wait for the records to update before rerunning. The probe checks them again on the next run. At the certificate limit it lists existing certificates and their likely tools based on their names. Pick a specific certificate and type `yes` at its revocation prompt only if you want to revoke it. Apps signed with a revoked certificate may stop running.

The login Keychain holds the RSA key and issued certificate under the `Parrot Installer (<masked team>)` identity. The probe signs the CSR through Security.framework and keeps the private key in Keychain across retries. The probe saves the verified development profile under `~/Library/Application Support/Parrot/installer/` with file mode 0600 and directory mode 0700. The filename is derived from the team and phone without embedding their IDs. The final output shows the masked identifiers, certificate disposition and profile expiration.

Step 2 uses Apple’s Personal Team metadata to distinguish free provisioning from a paid individual membership. It treats Apple’s App ID quota response as authoritative and stops if the weekly limit is reached. [SideSign team parsing](https://github.com/SideStore/SideSign/blob/main/Sources/Models/Team.swift) · [AltSign App ID response mapping](https://github.com/rileytestut/AltSign/blob/master/AltSign/Apple%20API/ALTAppleAPI.m#L347-L360)

Run `./scripts/build-signin-probe.sh --test` to run the staged `cargo test --offline --locked` suite before building the release binaries. The unit tests use local fixtures and a transient RSA key. The build still needs access to its pinned sources or an existing cache.

## Steps 3 and 4 signing and installation

After step 2, connect the same unlocked iPhone by USB or Wi-Fi and run the install probe from the same build:

```sh
./installer/build/parrot-install-probe
```

The probe uses the same Apple sign-in and 2FA flow. It checks Apple’s current certificate list, matches the existing tagged Keychain identity to the saved development profile, and checks the profile’s team, bundle ID, iPhone, certificate and expiry. If the identity or profile is missing, expired, or changed, rerun step 2. Allow macOS to use the existing signing key if Keychain prompts.

The default input is `~/Downloads/Parrot-test-tools/Parrot-iPhone.ipa`, pinned to the SHA-256 of the supplied unsigned Release build. Use `--ipa PATH` for a copy elsewhere. For a different trusted Release build, pass both `--ipa PATH` and `--sha256 SHA256` with the expected hash from that build. For an unsigned build with requested entitlements, include the expanded plist as `archived-expanded-entitlements.xcent` in the app bundle. The signing probe handles frameworks and dylibs. Embedded apps, app extensions and plugins require separate signing plans and are rejected. Input stays read-only. The probe cleans up its private staging on exit.

Use `--dry-run` to sign, verify and repack locally. The dry run still checks the connected iPhone, Apple account, Keychain identity and saved profile. To install, review the masked bundle ID and type `yes` when prompted. The first install creates a new app called Parrot beside any iloader copy. The installer offers to transfer a pairing file to the new app. A repeat install for the same bundle ID upgrades that app in place. Free Apple accounts allow up to three sideloaded apps on the device.

The probe uploads the signed IPA over AFC, requests installation or upgrade through Installation Proxy and looks up the installed bundle and version. On the iPhone, Developer Mode must be enabled. If iOS says Untrusted Developer, trust your Apple ID in the iPhone’s Settings under **General**.

## Step 5 pairing transfer

After installation, approve the separate pairing transfer prompt. The probe uses the trusted USB pairing record from usbmuxd or the readable macOS Lockdown cache. For a new USB trust relationship, open the unlocked iPhone in Finder and approve **Trust** on the Mac and iPhone before retrying. It uses the USB remote-pairing service to generate a remote record for Parrot and transfers it over House Arrest. The probe enables Wi-Fi connections and debugging if needed and restores changed settings if the transfer fails. If remote pairing is unavailable, retry the USB handoff or import a remote pairing file manually in Parrot. The probe keeps the export in memory and leaves any pending transfer for Parrot to process.

Open Parrot on the iPhone to import the file. If a different record is already saved, choose **Use** or **Keep current**. If the container is unavailable, finish with Parrot’s manual pairing importer.

To retry on an unlocked USB iPhone without signing in to Apple or reinstalling:

```sh
./installer/build/parrot-install-probe --stage-pairing-only
```

## Pinned dependency adaptation

The build stages isideload at the revision in `signin-probe/Cargo.toml`, then applies a small source adaptation before compiling. The pinned trait is public, but the `AnisetteData` fields are private and there is no public constructor. The adaptation adds a constructor, wipes the verification code allocation transferred to isideload, confines the GrandSlam client to direct HTTPS requests and checks dynamic endpoints from Apple’s URL bag. The build script copies the checked-in `signin-probe/Cargo.lock` into the staged layout and builds with `--locked`. Use the build script so the staged dependency and transport restrictions are present.

The pin uses `idevice` unconditionally in some modules and needs its `tokio-mt` feature to compile the non-WASM WebSocket implementation. The probe enables those two required features and leaves keyring storage disabled. The sign-in probe’s only developer-service call is `TeamsApi::list_teams`. Local anisette refresh preserves the initial identity, and a resync or provision request terminates with `anisette_unavailable`.

MacAnisette supplies the machine ID, one-time password, device ID, routing info and local user ID. The helper builds the client info from the Mac model and macOS product and build versions using the `Mac OS X` and `com.apple.AuthKit/1 (com.apple.akd/1.0)` identifiers. The user agent includes the running Darwin release and the installed CFNetwork bundle version when its plist is readable. The pinned engine sends the machine ID, one-time password and device ID from its anisette data and adds client info and user agent through GrandSlam. Routing info and local user ID are preserved in the provider mapping and identity check.

## Sign-in errors

Apple error `-20970` during login appears as `apple_rejected_credentials`. If GrandSlam returns HTTP 503 or 403 from `gsa.apple.com` during login, the probe reports `apple_refused_request` and suggests trying again later or using iloader if it persists. The `network` category covers transport failures such as connection, DNS, TLS or timeout errors.

## Live sign-in verification

Test trusted-device and SMS sign-in with your own account on each intended macOS release. Confirm the team table shows the expected Personal Team with a masked ID. Cancel with `q` at a verification prompt. If Apple requires a developer agreement, review it separately in your Apple Developer account.

## Mac app installer and renewal

Use **Install on iPhone…** in the main window or the File menu. Connect an
unlocked iPhone over USB or use a paired iPhone on the same Wi-Fi. Parrot prefers
USB when choosing a phone for a new install. If USB preflight fails, Parrot can
still find that same iPhone on Wi-Fi. To switch to a different wireless iPhone,
disconnect the USB phone and retry. Enable **Show this iPhone when on Wi-Fi**
in Finder if wireless discovery is off. Sign in, then select a verification method
if Apple asks. The optional pairing handoff requires USB because it uses the USB
remote-pairing service and enables Wi-Fi connections and debugging.
Open Parrot on the iPhone to finish pairing. iOS may require you to enable
Developer Mode and trust your Apple ID before you can open it.

If Parrot can't find your iPhone on this Wi-Fi, open **Advanced** and enter an
IP address or hostname in **iPhone's Wi-Fi address (optional)**. A link-local
IPv6 address can include the Mac's interface name, for example `fe80::1%en0`.
Trust this Mac on the iPhone over USB first. If iOS withholds the device ID,
install once over USB or on the same Wi-Fi so Parrot can use the saved
provisioning profile to identify the iPhone on later renewals.

The **Remember for automatic renewal** checkbox saves the Apple ID and password
in this Mac’s Keychain. Parrot checks expiry while the Mac app is running and
starts checking 48 hours before expiry. Parrot looks for the recorded iPhone by
USB first, then on the same Wi-Fi, then at its saved address. USB renewal keeps
the saved address for later use. Disconnected phones do not
consume an Apple sign-in attempt. The budget covers all phones enrolled with
the same Apple account, including phones enrolled under different aliases.
Parrot allows one automatic retry after a known transient provisioning result
and at most one automatic attempt for an expired install. Apple refusal, a
verification challenge or an unconfirmed sign-in stops automatic renewal for
that account. Use the notification’s **Renew** action to sign in manually.
Clearing the checkbox disables renewal for that iPhone. If Keychain fails to
delete the password, retry its removal from the installer sheet without
starting an install.

If Parrot loses the installation result, restart and check the affected
iPhone before trying again. Parrot checks that phone’s installation state and
cleans up any recorded staging directory before it signs in again.

For a Debug build with the installer, run the probe build above before Xcode
builds the app. Place the pinned unsigned IPA at
`~/Downloads/Parrot-test-tools/Parrot-iPhone.ipa` or set `PARROT_IPA` to its path.
The app build checks the IPA digest and copies it to Resources. It copies the
matching helpers to Contents/Helpers and embeds both SHA-256 digests in the
Mac executable. The app starts verified private copies of the helpers. Debug builds without the assets report
that the installer is missing. Release builds require all three assets. The
release script builds universal helpers and requires Rust targets
`aarch64-apple-darwin` and `x86_64-apple-darwin` on the build machine.

The installer starts the probe with `--json`. The first stdin line is a
`start` object containing `email`, `password`, and optional `stage_pairing`, `address`,
`automatic`, `target`, `previous_expiry`, `account_key` and `reconcile` fields.
Automatic jobs require a target, the last installed expiry in Unix seconds
and the opaque account key from the last successful sign-in. A target contains opaque `device` and `scope`
keys returned by a previous install. Subsequent lines respond to
`need_device_choice` or `need_team_choice` with a `select` object and zero-based
`index`, or to `need_2fa` with a `verify` object and an `action` of
`trusted_device`, `resend`, `sms` (with `index`), or `code` (with `code`).
Each message has a `type` field. Probe events carry protocol `version` 1.
Readers accept additional fields and stop at the first terminal event. The
probe emits `progress` events with a step and percentage. It waits for
`auth_ack` before Apple sign-in and `install_ack` before sending an install
to iOS. Its final event is `done` after iOS confirms installation, or
`error` with a fixed error code. Automatic jobs stop on a verification prompt.
The Terminal probe uses the original interactive flow.
