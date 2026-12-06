#!/usr/bin/env bash
set -euo pipefail

version=v0.1.68
sha256=c9eccdd1942de756d746a2569d93302774ab0eff1cff314ec8118f768b3d8dc7
asset="idevice-xcframework-${version}.zip"
url="https://github.com/jkcoxson/idevice/releases/download/${version}/${asset}"
package="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/Packages/IDevice"
framework="$package/IDevice.xcframework"
cache="$package/.${asset}"

mkdir -p "$package"
staging="$(mktemp -d "$package/.fetch-XXXXXXXX")"
lock="$package/.fetch-install-lock"
locked=0
cleanup() {
    if [[ "$locked" == 1 ]]; then
        if [[ ( -e "$staging/previous.xcframework" || -L "$staging/previous.xcframework" ) && ! -e "$framework" && ! -L "$framework" ]]; then
            mv -- "$staging/previous.xcframework" "$framework" || {
                printf 'The previous framework is at %s.\n' "$staging/previous.xcframework" >&2
                rmdir -- "$lock"
                return 1
            }
        fi
        rmdir -- "$lock"
    fi
    rm -rf -- "${staging:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
archive="$staging/$asset"
if [[ -f "$cache" ]]; then
    # Check and extract the same private copy, even if the shared cache changes.
    cp -- "$cache" "$archive"
else
    curl --disable --proto '=https' --proto-redir '=https' --fail --location --retry 2 --show-error \
        --output "$archive" "$url"
fi
(cd -- "$staging" && printf '%s  %s\n' "$sha256" "$asset" | shasum -a 256 -c -)
unzip -q "$archive" 'swift/IDevice.xcframework/*' -d "$staging"
test -f "$staging/swift/IDevice.xcframework/Info.plist"

if ! mkdir -- "$lock"; then
    printf 'Another idevice installation is in progress.\n' >&2
    exit 1
fi
locked=1
if [[ -e "$framework" || -L "$framework" ]]; then
    mv -- "$framework" "$staging/previous.xcframework"
fi
mv -- "$staging/swift/IDevice.xcframework" "$framework"
if [[ ! -f "$cache" ]]; then
    mv -- "$archive" "$cache"
fi
printf 'Installed IDevice %s in Packages/IDevice.\n' "$version"
