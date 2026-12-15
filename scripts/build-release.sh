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

# Use the supported SDK for the installer helpers and the full Xcode Swift
# toolchain for the universal anisette build.
env DEVELOPER_DIR="${PARROT_INSTALLER_DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" \
  PARROT_XCODE_DEVELOPER_DIR="$DEVELOPER_DIR" \
  SDKROOT="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}" \
  bash scripts/build-signin-probe.sh --universal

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

# Preserve the signed anisette helper bytes pinned by the Rust installer.
# A stable identity keeps saved Keychain items readable across updates.
codesign --force --sign "${PARROT_SIGN_IDENTITY:-Parrot Local Signing}" \
  --preserve-metadata=identifier,entitlements,flags,runtime "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

ZIP="$DIST/Parrot-$VERSION.zip"
DMG="$DIST/Parrot-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "$ZIP"

# --- DMG: branded Finder window (background art + AppleScript layout) ---
WORK="$(mktemp -d)"
VOLNAME="Parrot-build-$$"  # unique while laying out (another "Parrot" volume may be mounted); renamed below
MNT=""
cleanup() {
  [ -n "$MNT" ] && hdiutil detach "$DEV" -force >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

swift "$ROOT/scripts/dmg/make-background.swift" "$WORK/bg"
tiffutil -cathidpicheck "$WORK/bg.png" "$WORK/bg@2x.png" -out "$WORK/background.tiff"

RW="$WORK/rw.dmg"
hdiutil create -size 80m -fs HFS+ -volname "$VOLNAME" -ov "$RW" >/dev/null
ATTACH="$(hdiutil attach "$RW" -readwrite -noverify -noautoopen)"
MNT="$(echo "$ATTACH" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
DEV="$(echo "$ATTACH" | awk '/Apple_HFS/{print $1; exit}')"
[ -d "$MNT" ] || { echo "Failed to mount temp dmg" >&2; exit 1; }
ditto "$APP" "$MNT/Parrot.app"
ln -s /Applications "$MNT/Applications"
mkdir "$MNT/.background"
cp "$WORK/background.tiff" "$MNT/.background/background.tiff"
cp "$APP/Contents/Resources/AppIcon.icns" "$MNT/.VolumeIcon.icns" 2>/dev/null \
  && SetFile -a C "$MNT" 2>/dev/null || true

DISK="$(basename "$MNT")"
osascript <<OSA
tell application "Finder"
  tell disk "$DISK"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 548}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Parrot.app" of container window to {175, 230}
    set position of item "Applications" of container window to {485, 230}
    update without registering applications
    delay 2
    close
  end tell
end tell
OSA
diskutil rename "$MNT" Parrot >/dev/null
sync
sleep 2
hdiutil detach "$DEV" >/dev/null || hdiutil detach "$DEV" -force >/dev/null
MNT=""
rm -f "$DMG"
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null

# Copy of the app for install-parrot.sh
ditto "$APP" "$DIST/Parrot.app"

echo "Artifacts:"
ls -lh "$ZIP" "$DMG" | awk '{print $5, $9}'
shasum -a 256 "$ZIP" "$DMG"
