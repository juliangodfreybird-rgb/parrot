#!/bin/bash
# Build, ad-hoc sign and package Parrot (Release). Output: dist/Parrot-<ver>.{zip,dmg}
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="$(awk -F'"' '/MARKETING_VERSION/ {print $2; exit}' project.yml)"
DD="$ROOT/build/release"
DIST="$ROOT/dist"
APP="$DD/Build/Products/Release/Parrot.app"

xcodegen generate
rm -rf "$DD" "$DIST"
mkdir -p "$DIST"
xcodebuild -project Parrot.xcodeproj -scheme Parrot -configuration Release \
  -derivedDataPath "$DD" -destination 'generic/platform=macOS' \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build | tail -n 5
[ -d "$APP" ] || { echo "Build failed: $APP missing" >&2; exit 1; }
ARCHS_BUILT="$(lipo -archs "$APP/Contents/MacOS/Parrot")"
case " $ARCHS_BUILT " in
  *" arm64 "*) ;; *) echo "Build is missing arm64 (got: $ARCHS_BUILT)" >&2; exit 1 ;;
esac
case " $ARCHS_BUILT " in
  *" x86_64 "*) ;; *) echo "Build is missing x86_64 for Intel Macs (got: $ARCHS_BUILT)" >&2; exit 1 ;;
esac
echo "Architectures: $ARCHS_BUILT"

# Ad-hoc sign (no hardened runtime: the app launches a Python child process).
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

ZIP="$DIST/Parrot-$VERSION.zip"
DMG="$DIST/Parrot-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "$ZIP"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Parrot.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname Parrot -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

# Copy of the app for install-parrot.sh
ditto "$APP" "$DIST/Parrot.app"

echo "Artifacts:"
ls -lh "$ZIP" "$DMG" | awk '{print $5, $9}'
shasum -a 256 "$ZIP" "$DMG"
