#!/bin/bash
# Install Parrot.app. Usage: install-parrot.sh [--dest DIR] [--app PATH/Parrot.app]
# Never uses sudo. Does not kill a running Parrot.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST=/Applications
SRC="$ROOT/dist/Parrot.app"
while [ $# -gt 0 ]; do
  case "$1" in
    --dest) DEST="${2:?--dest needs a directory}"; shift 2 ;;
    --app) SRC="${2:?--app needs a path}"; shift 2 ;;
    -h|--help) sed -n 2,3p "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -d "$SRC" ] || { echo "Parrot.app not found at $SRC (run scripts/build-release.sh first)." >&2; exit 1; }
[ -d "$DEST" ] || { echo "Destination $DEST does not exist." >&2; exit 1; }
if [ ! -w "$DEST" ]; then
  echo "$DEST is not writable by your account. Not using sudo. Install into a writable folder with --dest DIR, or drag Parrot.app in manually." >&2
  exit 1
fi
TARGET="$DEST/Parrot.app"

if pgrep -f "$TARGET/Contents/MacOS/Parrot" >/dev/null 2>&1; then
  echo "Parrot is running from $TARGET. Please quit Parrot, then run this script again." >&2
  exit 1
fi

if [ -e "$TARGET" ]; then
  if [ -t 0 ]; then
    read -r -p "$TARGET exists. Move it to the Trash and replace it? [y/N] " ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "Cancelled."; exit 1 ;; esac
  else
    echo "$TARGET exists and no terminal is available to confirm. Cancelled." >&2
    exit 1
  fi
  if [ "$DEST" = /Applications ]; then
    osascript -e "tell application \"Finder\" to delete POSIX file \"$TARGET\"" >/dev/null
  else
    TRASH="$HOME/.Trash"; mkdir -p "$TRASH"
    mv "$TARGET" "$TRASH/Parrot-$(date +%Y%m%d-%H%M%S).app"
  fi
fi

ditto "$SRC" "$TARGET"
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
echo "Installed $TARGET"
echo "Next: open Parrot and press \"Set up iPhone connection\" if this is a new Mac."
