#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != --test && "${1:-}" != --universal ) ]]; then
    echo 'Usage: build-signin-probe.sh [--test | --universal]' >&2
    exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/installer/build"
swift_package="$root/installer/anisette-helper"
mkdir -p "$build"

# The pinned MacAnisette source rejects SDKs at or above macOS 27.
sdk="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
sdk_version="$(xcrun --sdk "$sdk" --show-sdk-version)"
if (( ${sdk_version%%.*} >= 27 )); then
    echo 'Set SDKROOT to an installed macOS 26.x or earlier SDK.' >&2
    exit 1
fi
export SDKROOT="$sdk"
swift_args=(--package-path "$swift_package" --scratch-path "$build/swift" --sdk "$sdk" -c release)
stage="$(mktemp -d "$build/source.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

if [[ ${1:-} == --universal ]]; then
    # Use Xcode's Intel Swift compatibility libraries and keep the selected SDK.
    # SwiftBuild can select Xcode's bundled SDK instead of an external SDK.
    xcode_developer_dir="${PARROT_XCODE_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
    slices=()
    for arch in arm64 x86_64; do
        slice_args=(--package-path "$swift_package" --scratch-path "$build/swift-universal"
                    --sdk "$sdk" -c release --build-system native --arch "$arch")
        DEVELOPER_DIR="$xcode_developer_dir" \
            swift build "${slice_args[@]}" --product parrot-anisette
        slice_dir="$(DEVELOPER_DIR="$xcode_developer_dir" \
            swift build "${slice_args[@]}" --show-bin-path)"
        slices+=("$slice_dir/parrot-anisette")
    done
    lipo -create -output "$stage/parrot-anisette" "${slices[@]}"
    # Sign both slices before baking the helper's digest into the Rust probes.
    codesign --force --sign - "$stage/parrot-anisette"
else
    swift build "${swift_args[@]}" --product parrot-anisette
    swift_bin="$(swift build "${swift_args[@]}" --show-bin-path)/parrot-anisette"
    install -m 755 "$swift_bin" "$stage/parrot-anisette"
fi
helper_sha256="$(shasum -a 256 "$stage/parrot-anisette")"
helper_sha256="${helper_sha256%% *}"

# Read the pin directly from the checked-in manifest. Build an isolated copy so
# the pinned source can accommodate a local provider without a maintained fork.
manifest="$root/installer/signin-probe/Cargo.toml"
upstream="$(sed -n 's/^isideload = { git = "\([^"]*\)".*/\1/p' "$manifest")"
revision="$(sed -n 's/^isideload = .*rev = "\([^"]*\)".*/\1/p' "$manifest")"
git init -q "$stage/vendor"
git -C "$stage/vendor" fetch -q --depth=1 "$upstream" "$revision"
git -C "$stage/vendor" checkout -q --detach FETCH_HEAD
test "$(git -C "$stage/vendor" rev-parse HEAD)" = "$revision"

mkdir "$stage/probe"
cp -R "$root/installer/signin-probe/src" "$stage/probe/"
# Work from the registry archive, checking the pin before patching a scratch copy.
idevice_version=0.1.68
idevice_archive="idevice-$idevice_version.crate"
cached_archives=("${CARGO_HOME:-$HOME/.cargo}"/registry/cache/*/"$idevice_archive")
if [[ -f "${cached_archives[0]}" ]]; then
    cp "${cached_archives[0]}" "$stage/$idevice_archive"
else
    curl --fail --silent --show-error --location \
        "https://static.crates.io/crates/idevice/$idevice_archive" -o "$stage/$idevice_archive"
fi
lockfile="$root/installer/signin-probe/Cargo.lock"
expected="$(sed -n '/^name = "idevice"$/,+3 s/^checksum = "\([a-f0-9]*\)"$/\1/p' "$lockfile")"
actual="$(shasum -a 256 "$stage/$idevice_archive")"
test "${actual%% *}" = "$expected"
tar -xf "$stage/$idevice_archive" -C "$stage/vendor"
python3 - "$stage" "$manifest" "$lockfile" "$idevice_version" <<'PY'
from pathlib import Path
import re
import sys

stage, manifest, lockfile = map(Path, sys.argv[1:4])
idevice_version = sys.argv[4]


def replace(path, old, new, expected=1):
    source = path.read_text()
    if source.count(old) != expected:
        raise SystemExit(f"Unexpected pinned source layout in {path.name}")
    path.write_text(source.replace(old, new))


probe = stage / "probe/Cargo.toml"
source, count = re.subn(
    r'git = "[^"]+", rev = "[^"]+"',
    'path = "../vendor/isideload"',
    manifest.read_text(),
)
if count != 1:
    raise SystemExit("Expected one pinned git dependency")
probe.write_text(source + f'\n[patch.crates-io]\nidevice = {{ path = "../vendor/idevice-{idevice_version}" }}\n')

# Preserve the checked-in resolution while reflecting the staged path sources
# and the additional dependency in isideload's patched manifest.
lock = lockfile.read_text()
for package in ("idevice", "isideload"):
    pattern = rf'(\[\[package\]\]\nname = "{package}"\nversion = "[^"]+"\n)source = "[^"]+"\n(?:checksum = "[^"]+"\n)?'
    lock, count = re.subn(pattern, r'\1', lock)
    if count != 1:
        raise SystemExit(f"Expected one locked {package} package")
lock, count = re.subn(
    r'(name = "isideload"\nversion = "[^"]+"\ndependencies = \[\n(?: "[^"]+",\n)* "zip",\n)(\])',
    r'\1 "zeroize",\n\2',
    lock,
)
if count != 1:
    raise SystemExit("Unexpected locked isideload dependencies")
probe.with_name("Cargo.lock").write_text(lock)


crate = stage / "vendor/isideload"
replace(crate / "src/anisette/mod.rs", "impl AnisetteData {", """impl AnisetteData {
    /// Construct fresh anisette supplied by the host Mac.
    pub fn from_local_headers(
        machine_id: String,
        one_time_password: String,
        routing_info: String,
        device_description: String,
        device_unique_identifier: String,
        local_user_id: String,
    ) -> Self {
        Self {
            machine_id,
            one_time_password,
            routing_info,
            _device_description: device_description,
            device_unique_identifier,
            _local_user_id: local_user_id,
            generated_at: SystemTime::now(),
        }
    }
""")

# Wipe the owned values transferred to isideload when its data is dropped.
replace(crate / "src/anisette/mod.rs", "impl AnisetteData {", """impl Drop for AnisetteData {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.machine_id.zeroize();
        self.one_time_password.zeroize();
        self.routing_info.zeroize();
        self._device_description.zeroize();
        self.device_unique_identifier.zeroize();
        self._local_user_id.zeroize();
    }
}

impl Drop for AnisetteClientInfo {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.client_info.zeroize();
        self.user_agent.zeroize();
    }
}

impl AnisetteData {""")

# Forward the routing info and local user ID supplied by the Mac helper.
replace(crate / "src/anisette/mod.rs",
        '            // ("X-Apple-I-MD-RINFO".to_string(), self.routing_info.clone()),',
        '            ("X-Apple-I-MD-RINFO".to_string(), self.routing_info.clone()),')
replace(crate / "src/anisette/mod.rs",
        '            // ("X-Apple-I-MD-LU".to_string(), self.local_user_id.clone()),',
        '            ("X-Apple-I-MD-LU".to_string(), self._local_user_id.clone()),')

# Only take dynamic endpoints from Apple's TLS-protected URL bag, and prevent
# redirects, proxy use, or plaintext HTTP in the probe's GrandSlam client.
replace(crate / "src/auth/grandslam.rs", """        let url = self
            .url_bag
            .get_string(key)
            .context("Unable to find key in URL bag")?;
        Ok(url)""", """        let url = self
            .url_bag
            .get_string(key)
            .context("Unable to find key in URL bag")?;
        let parsed = reqwest::Url::parse(&url)?;
        if parsed.scheme() != "https"
            || parsed.port_or_known_default() != Some(443)
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || !parsed.host_str().is_some_and(|host| {
                host == "apple.com" || host.ends_with(".apple.com")
            })
        {
            bail!("Unexpected Apple authentication endpoint");
        }
        Ok(url)""")
replace(crate / "src/auth/grandslam.rs", "            .http1_title_case_headers()", """            .https_only(true)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(std::time::Duration::from_secs(45))
            .http1_title_case_headers()""")
replace(crate / "src/auth/grandslam.rs", '            .context("Failed to fetch URL Bag")?', """            .context("Failed to fetch URL Bag")?
            .error_for_status()
            .context("Apple URL Bag request failed")?""")

# SubmitCode transfers ownership of a plain String to isideload. Wipe its
# allocation there too, while allowing the HTTP library to own request bytes.
# Membership names distinguish free provisioning from paid individual teams.
replace(crate / "src/dev/teams.rs", "    pub status: Option<String>,",
        "    pub status: Option<String>,\n    pub memberships: Option<plist::Value>,\n    pub team_type: Option<plist::Value>,")
replace(crate / "Cargo.toml", '[dependencies]\n', '[dependencies]\nzeroize = "1"\n')
replace(crate / "src/auth/apple_account.rs",
        'bail!("Additional authentication required: {}", s);',
        'bail!(crate::SideloadError::AuthWithMessage(0, s));')
two_factor = crate / "src/auth/two_factor.rs"
replace(two_factor, "    ) -> Result<LoginState, Report> {\n        let anisette_data",
        "    ) -> Result<LoginState, Report> {\n        let code = zeroize::Zeroizing::new(code);\n        let anisette_data", expected=2)
replace(two_factor, '"code": code', '"code": code.as_str()')
replace(two_factor, '.header("security-code", code)', '.header("security-code", code.as_str())')
# Device protocol payloads include pairing identifiers and credentials.
idevice = stage / f"vendor/idevice-{idevice_version}/src"
replace(idevice / "lib.rs", "use plist_macro::{plist, pretty_print_dictionary, pretty_print_plist};",
        "use plist_macro::plist;")
replace(idevice / "lib.rs", 'debug!("Sending plist: {}", pretty_print_plist(&message));',
        'debug!("Sending plist");', expected=2)
replace(idevice / "lib.rs", 'debug!("Received plist: {}", pretty_print_dictionary(&res));',
        'debug!("Received plist");')
replace(idevice / "usbmuxd/mod.rs", 'debug!("Getting pair record for {udid}");',
        'debug!("Getting USB pair record");')
replace(idevice / "usbmuxd/mod.rs", 'debug!("Read from muxer: {}", crate::pretty_print_dictionary(&res));',
        'debug!("Read response from muxer");')
replace(idevice / "remote_pairing/rp_pairing_file.rs", 'debug!("Read dictionary for rppairingfile: {p:#?}");',
        'debug!("Read remote pairing record");')
# A network peer can send Lockdown frames before its identity is verified.
replace(idevice / "lib.rs",
        "            let len = u32::from_be_bytes(buf);\n            let mut buf = vec![0; len as usize];",
        """            let len = u32::from_be_bytes(buf);
            if self.label == "Parrot Installer (network)" && len > 16 * 1024 * 1024 {
                return Err(IdeviceError::UnexpectedResponse("device plist exceeds 16 MiB".into()));
            }
            let mut buf = vec![0; len as usize];""")
# Network connections can cross untrusted links. Authenticate the peer against the device
# certificate from the local pairing record and verify handshake signatures.
replace(idevice / "lib.rs",
        "let config = sni::create_client_config(pairing_file)?;",
        'let config = sni::create_client_config(pairing_file, self.label == "Parrot Installer (network)")?;')
sni = idevice / "sni.rs"
replace(sni, "    inner: Arc<WebPkiServerVerifier>,",
        "    inner: Arc<WebPkiServerVerifier>,\n    pinned: Option<CertificateDer<'static>>,")
replace(sni, "        Self { inner }", "        Self { inner, pinned: None }")
replace(sni, "        _end_entity: &CertificateDer<'_>,", "        end_entity: &CertificateDer<'_>,")
replace(sni, "        Ok(ServerCertVerified::assertion())",
        """        if self.pinned.as_ref().is_some_and(|cert| cert != end_entity) {
            return Err(rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure));
        }
        Ok(ServerCertVerified::assertion())""")
for version in (12, 13):
    start = f"    fn verify_tls{version}_signature("
    path = sni.read_text()
    offset = path.index(start)
    end = path.index("    }", offset)
    block = path[offset:end]
    replace(sni, block, block.replace("_message", "message").replace("_cert", "cert").replace("_dss", "dss")
        .replace("        Ok(HandshakeSignatureValid::assertion())", f"""        if self.pinned.is_some() {{
            let algorithms = &rustls::crypto::CryptoProvider::get_default().unwrap().signature_verification_algorithms;
            return rustls::crypto::verify_tls{version}_signature(message, cert, dss, algorithms);
        }}
        Ok(HandshakeSignatureValid::assertion())"""))
replace(sni, "pub fn create_client_config(pairing_file: &PairingFile)",
        "pub fn create_client_config(pairing_file: &PairingFile, verify_peer: bool)")
replace(sni, "let verifier = Arc::new(NoServerNameVerification::new(inner));",
        """let mut verifier = NoServerNameVerification::new(inner);
    if verify_peer {
        verifier.pinned = Some(pairing_file.device_certificate.clone());
    }
    let verifier = Arc::new(verifier);""")
# Lockdown may return either spelling even in builds without the pair feature.
replace(idevice / "lib.rs",
        '            #[cfg(feature = "pair")]\n            "PasswordProtected" => Some(Self::PasswordProtected),',
        '            #[cfg(feature = "pair")]\n            "PasswordProtected" => Some(Self::PasswordProtected),\n'
        '            #[cfg(not(feature = "pair"))]\n            "PasswordProtected" => Some(Self::DeviceLocked),')
remote = idevice / "remote_pairing/mod.rs"
for label, field in [
    ("Verify TLV", "data:#?"),
    ("Received pairingData response", "tlv:#?"),
    ("Proof response", "response:#?"),
    ("Decrypted plaintext TLV", "tlv:?"),
]:
    replace(remote, f'debug!("{label}: {{{field}}}");', f'debug!("{label}");')

# This helper is used by pair setup and by the installer regression test.
replace(remote, """        let nonce = Nonce::from_slice(b"\\x00\\x00\\x00\\x00PS-Msg06");

        let plaintext = cipher
            .decrypt(
                nonce,
                Payload {
                    msg: &encrypted_data,
                    aad: b"",
                },
            )
            .expect("decryption failure!");""",
        "        let plaintext = decrypt_pair_setup_response(key, &encrypted_data)?;")
with remote.open("a") as output:
    output.write(r"""
#[doc(hidden)]
pub fn decrypt_pair_setup_response(
    key: &Key,
    encrypted_data: &[u8],
) -> Result<Vec<u8>, IdeviceError> {
    ChaCha20Poly1305::new(key)
        .decrypt(
            Nonce::from_slice(b"\x00\x00\x00\x00PS-Msg06"),
            Payload { msg: encrypted_data, aad: b"" },
        )
        .map_err(|error| RemotePairingError::ChachaEncryption(error).into())
}

""")
PY
export PARROT_ANISETTE_SHA256="$helper_sha256"
if [[ ${1:-} == --test ]]; then
    cargo test --offline --locked --manifest-path "$stage/probe/Cargo.toml" --target-dir "$build/rust"
fi
cargo_args=(--locked --release --manifest-path "$stage/probe/Cargo.toml" --target-dir "$build/rust")
binaries=(parrot-signin-probe parrot-provision-probe parrot-install-probe)
if [[ ${1:-} == --universal ]]; then
    for arch in aarch64 x86_64; do
        cargo build "${cargo_args[@]}" --target "$arch-apple-darwin"
    done
    for bin in "${binaries[@]}"; do
        lipo -create -output "$stage/$bin" \
            "$build/rust/aarch64-apple-darwin/release/$bin" \
            "$build/rust/x86_64-apple-darwin/release/$bin"
        codesign --force --sign - "$stage/$bin"
    done
else
    cargo build "${cargo_args[@]}"
    for bin in "${binaries[@]}"; do
        install -m 755 "$build/rust/release/$bin" "$stage/$bin"
    done
fi
install -m 755 "$stage/parrot-anisette" "$build/parrot-anisette"
for bin in "${binaries[@]}"; do
    install -m 755 "$stage/$bin" "$build/$bin"
done
