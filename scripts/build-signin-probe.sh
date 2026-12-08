#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != --test ) ]]; then
    echo 'Usage: build-signin-probe.sh [--test]' >&2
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
swift build "${swift_args[@]}" --product parrot-anisette
swift_bin="$(swift build "${swift_args[@]}" --show-bin-path)/parrot-anisette"

# Read the pin directly from the checked-in manifest. Build an isolated copy so
# the pinned source can accommodate a local provider without a maintained fork.
manifest="$root/installer/signin-probe/Cargo.toml"
upstream="$(sed -n 's/^isideload = { git = "\([^"]*\)".*/\1/p' "$manifest")"
revision="$(sed -n 's/^isideload = .*rev = "\([^"]*\)".*/\1/p' "$manifest")"
stage="$(mktemp -d "$build/source.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
install -m 755 "$swift_bin" "$stage/parrot-anisette"
helper_sha256="$(shasum -a 256 "$stage/parrot-anisette")"
helper_sha256="${helper_sha256%% *}"

git init -q "$stage/vendor"
git -C "$stage/vendor" fetch -q --depth=1 "$upstream" "$revision"
git -C "$stage/vendor" checkout -q --detach FETCH_HEAD
test "$(git -C "$stage/vendor" rev-parse HEAD)" = "$revision"

mkdir "$stage/probe"
cp -R "$root/installer/signin-probe/src" "$stage/probe/"
python3 - "$stage" "$manifest" <<'PY'
from pathlib import Path
import re
import sys

stage, manifest = map(Path, sys.argv[1:])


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
probe.write_text(source)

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
PY

cp "$root/installer/signin-probe/Cargo.lock" "$stage/probe/Cargo.lock"
export PARROT_ANISETTE_SHA256="$helper_sha256"
if [[ ${1:-} == --test ]]; then
    cargo test --offline --locked --manifest-path "$stage/probe/Cargo.toml" --target-dir "$build/rust"
fi
cargo build --locked --release --manifest-path "$stage/probe/Cargo.toml" --target-dir "$build/rust"
install -m 755 "$stage/parrot-anisette" "$build/parrot-anisette"
install -m 755 "$build/rust/release/parrot-signin-probe" "$build/parrot-signin-probe"
install -m 755 "$build/rust/release/parrot-provision-probe" "$build/parrot-provision-probe"
install -m 755 "$build/rust/release/parrot-install-probe" "$build/parrot-install-probe"
