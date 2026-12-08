#!/bin/bash
# Xcode build phase, run before signing the app.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
products="$root/installer/build"
if [[ ${1:-} == --pin ]]; then
    mkdir -p "$DERIVED_FILE_DIR"
    pin="$DERIVED_FILE_DIR/parrot-installer.sha256"
    : > "$pin"
    for helper in parrot-install-probe parrot-anisette; do
        if [[ -f "$products/$helper" ]]; then
            digest="$(shasum -a 256 "$products/$helper")"
            printf '%s' "${digest%% *}" >> "$pin"
        else
            printf 'missing' >> "$pin"
        fi
    done
    exit 0
fi
ipa="${PARROT_IPA:-$HOME/Downloads/Parrot-test-tools/Parrot-iPhone.ipa}"
bundle="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
for asset in "$products/parrot-install-probe" "$products/parrot-anisette" "$ipa"; do
    if [[ ! -f "$asset" ]]; then
        if [[ "$CONFIGURATION" == Release ]]; then
            echo "error: Missing iPhone installer asset: $asset" >&2
            exit 1
        fi
        rm -f "$bundle/Helpers/parrot-install-probe" "$bundle/Helpers/parrot-anisette" \
            "$bundle/Resources/Parrot-iPhone.ipa"
        echo "warning: iPhone installer assets are missing. See installer/README.md." >&2
        exit 0
    fi
done

expected="$(sed -n 's/^const DEFAULT_SHA256: &str = "\([a-f0-9]*\)";$/\1/p' \
    "$root/installer/signin-probe/src/install.rs")"
actual="$(shasum -a 256 "$ipa")"
[[ -n "$expected" && "${actual%% *}" == "$expected" ]] || {
    echo "error: Parrot-iPhone.ipa does not match the pinned SHA-256." >&2
    exit 1
}

for helper in parrot-install-probe parrot-anisette; do
    for arch in $ARCHS; do
        /usr/bin/lipo -verify_arch "$arch" "$products/$helper" || {
            echo "error: $helper is missing $arch. Build universal installer helpers for a universal app." >&2
            exit 1
        }
    done
done

mkdir -p "$bundle/Helpers" "$bundle/Resources"
install -m 755 "$products/parrot-install-probe" "$products/parrot-anisette" "$bundle/Helpers"
pins="$(
    for helper in parrot-install-probe parrot-anisette; do
        digest="$(shasum -a 256 "$bundle/Helpers/$helper")"
        printf '%s' "${digest%% *}"
    done
)"
[[ "$pins" == "$(cat "$DERIVED_FILE_DIR/parrot-installer.sha256")" ]] || {
    echo "error: iPhone installer changed during the build." >&2
    exit 1
}
install -m 644 "$ipa" "$bundle/Resources/Parrot-iPhone.ipa"
