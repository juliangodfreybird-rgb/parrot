# Parrot macOS sign-in probe

The standalone probe signs in to Apple, handles trusted-device or SMS verification, and lists developer teams. Read-only means the probe makes no developer-portal changes. Signing in can issue a session token and send 2FA challenges. It uses the installed Mac’s AuthKit/AOSKit through the local helper. The probe sends sign-in requests directly to Apple over TLS.

## Build and run

Use a Mac with Xcode or Command Line Tools and a macOS 14–26 SDK, a current stable Rust toolchain, Git and Python 3. The build fetches the pinned Git revisions and Cargo dependencies. If the default SDK is macOS 27 or later, set `SDKROOT` to an installed macOS 14–26 SDK before building. The MacAnisette revision rejects newer SDKs at compile time.

```sh
./scripts/build-signin-probe.sh
./installer/build/parrot-signin-probe
```

The probe looks for `parrot-anisette` next to its own executable. Keep both binaries from the same build in a directory you or root own, with group and world write access disabled on the helper and directory. The probe rejects symlinks, opens the helper through the checked directory, and hashes a copy in a private 0700 temporary directory. It executes that copy only if its SHA-256 matches the digest baked into the probe. This keeps macOS path-based execution from reopening the original helper after verification.

Run the probe in a terminal and enter your own Apple ID, password and verification code when prompted. Password and verification code entry are hidden. The helper returns authentication headers through a private pipe and refuses to write to a terminal.

The probe does not save credentials, session tokens or anisette data. It wipes its owned email, password, verification code and parsed anisette buffers where practical. The staged isideload adaptation also wipes its owned anisette data and client strings on drop. isideload can retain the address and token and create other copies in plist and HTTP request buffers. Swift, Foundation and Apple's frameworks can also hold copies. These upstream allocations are outside the probe's zeroization guarantee. Tracing stays disabled. Errors print a category and a fixed hint. When Apple returns an authentication error message, the final line includes the Apple error code and message with sensitive text redacted. Team IDs appear in masked form.

## Pinned dependency adaptation

The build stages isideload at the revision in `signin-probe/Cargo.toml`, then applies a small source adaptation before compiling. The pinned trait is public, but the `AnisetteData` fields are private and there is no public constructor. The adaptation adds a constructor, wipes the verification code allocation transferred to isideload, confines the GrandSlam client to direct HTTPS requests and checks dynamic endpoints from Apple’s URL bag. The build script copies the checked-in `signin-probe/Cargo.lock` into the staged layout and builds with `--locked`. Use the build script so the staged dependency and transport restrictions are present.

The pin uses `idevice` unconditionally in some modules and needs its `tokio-mt` feature to compile the non-WASM WebSocket implementation. The probe enables those two required features and leaves keyring storage disabled. Its only developer-service call is `TeamsApi::list_teams`. Local anisette refresh preserves the initial identity, and a resync or provision request terminates with `anisette_unavailable`.

MacAnisette supplies the machine ID, one-time password, device ID, routing info and local user ID. The helper builds the client info from the Mac model and macOS product and build versions using the `Mac OS X` and `com.apple.AuthKit/1 (com.apple.akd/1.0)` identifiers. The user agent includes the running Darwin release and the installed CFNetwork bundle version when its plist is readable. The pinned engine sends the machine ID, one-time password and device ID from its anisette data and adds client info and user agent through GrandSlam. Routing info and local user ID are preserved in the provider mapping and identity check.

## Sign-in errors

Apple error `-20970` during login appears as `apple_rejected_credentials`. If GrandSlam returns HTTP 503 or 403 from `gsa.apple.com` during login, the probe reports `apple_refused_request` and suggests trying again later or using iloader if it persists. The `network` category covers transport failures such as connection, DNS, TLS or timeout errors.

## Live verification

Test trusted-device and SMS sign-in with your own account on each intended macOS release. Confirm the team table shows the expected Personal Team with a masked ID. Cancel with `q` at a verification prompt. If Apple requires a developer agreement, review it separately in your Apple Developer account.
