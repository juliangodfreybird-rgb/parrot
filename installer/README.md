# Parrot macOS sign-in probe

The standalone probe signs in to Apple, handles trusted-device or SMS verification, and lists developer teams. It makes no developer portal changes. It uses the installed Mac’s AuthKit/AOSKit through the local helper. The probe sends sign-in requests directly to Apple over TLS.

## Build and run

Use a Mac with Xcode or Command Line Tools and a macOS 14–26 SDK, a current stable Rust toolchain, Git and Python 3. The build fetches the pinned Git revisions and Cargo dependencies. If the default SDK is macOS 27 or later, set `SDKROOT` to an installed macOS 14–26 SDK before building. The MacAnisette revision rejects newer SDKs at compile time.

```sh
./scripts/build-signin-probe.sh
./installer/build/parrot-signin-probe
```

The probe looks for `parrot-anisette` next to its own executable. Set `PARROT_ANISETTE_HELPER` to override the path with a trusted local executable. Run the probe in a terminal and enter your own Apple ID, password and verification code when prompted. The helper’s stdout contains sensitive authentication headers and is consumed through a private pipe. Use the probe as the entry point.

The probe does not save credentials, session tokens or anisette data. Password and verification code entry are hidden. The probe wipes its owned password and code buffers where practical. The HTTP library owns additional request buffers. Tracing stays disabled. Errors print a category and a fixed hint, and team IDs appear in masked form.

## Pinned dependency adaptation

The build stages isideload at the revision in `signin-probe/Cargo.toml`, then applies a small source adaptation before compiling. The pinned trait is public, but the `AnisetteData` fields are private and there is no public constructor. The adaptation adds a constructor, wipes the verification code allocation transferred to isideload, confines the GrandSlam client to direct HTTPS requests and checks dynamic endpoints from Apple’s URL bag. Use the build script so the constructor and transport restrictions are present.

The pin uses `idevice` unconditionally in some modules and needs its `tokio-mt` feature to compile the non-WASM WebSocket implementation. The probe enables those two required features and leaves keyring storage disabled. Its only developer-service call is `TeamsApi::list_teams`. Local anisette refresh preserves the initial identity, and a resync or provision request terminates with `anisette_unavailable`.

MacAnisette supplies the machine ID, one-time password, device ID, routing info, local user ID and client description. The helper constructs the user agent from the running Darwin release. The pinned engine sends the machine ID, one-time password and device ID from its anisette data and adds client info and user agent through GrandSlam. Routing info and local user ID are preserved in the provider mapping and identity check.

## Live verification

Test trusted-device and SMS sign-in with your own account on each intended macOS release. Confirm the team table shows the expected Personal Team with a masked ID. Cancel with `q` at a verification prompt. If Apple requires a developer agreement, review it separately in your Apple Developer account.
