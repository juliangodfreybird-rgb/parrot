#!/usr/bin/env bash
set -euo pipefail

version=v0.1.68
sha256=c9eccdd1942de756d746a2569d93302774ab0eff1cff314ec8118f768b3d8dc7
asset="idevice-xcframework-${version}.zip"
url="https://github.com/jkcoxson/idevice/releases/download/${version}/${asset}"
package="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/Packages/IDevice"
framework="$package/IDevice.xcframework"
stamp="$package/.idevice-release"
cache="$package/.${asset}"

mkdir -p "$package"
if [[ -f "$framework/Info.plist" && -f "$stamp" && "$(cat "$stamp")" == "$sha256" ]]; then
    printf 'IDevice %s is already installed.\n' "$version"
    exit 0
fi

staging="$(mktemp -d "$package/.fetch-XXXXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
archive="$staging/$asset"
if [[ -f "$cache" ]]; then
    archive="$cache"
else
    curl --proto '=https' --proto-redir '=https' --fail --location --retry 2 --show-error \
        --output "$archive" "$url"
fi
printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
unzip -q "$archive" 'swift/IDevice.xcframework/*' -d "$staging"
test -f "$staging/swift/IDevice.xcframework/Info.plist"

if [[ -d "$framework" ]]; then
    mv -- "$framework" "$staging/previous.xcframework"
fi
if ! mv -- "$staging/swift/IDevice.xcframework" "$framework"; then
    if [[ -d "$staging/previous.xcframework" ]]; then
        mv -- "$staging/previous.xcframework" "$framework"
    fi
    exit 1
fi
printf '%s\n' "$sha256" > "$stamp"
if [[ "$archive" == "$cache" ]]; then
    rm -- "$cache"
fi
printf 'Installed IDevice %s in Packages/IDevice.\n' "$version"
