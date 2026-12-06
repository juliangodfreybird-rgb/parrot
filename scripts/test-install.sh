#!/bin/bash
# Smoke test for install-parrot.sh using a temp destination (needs dist/Parrot.app).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
"$ROOT/scripts/install-parrot.sh" --dest "$D" | grep -q "Set up iPhone connection"
codesign --verify --deep --strict "$D/Parrot.app"
! xattr -lr "$D/Parrot.app" | grep -q com.apple.quarantine
if "$ROOT/scripts/install-parrot.sh" --dest "$D" </dev/null 2>/dev/null; then echo "FAIL: replaced without confirmation"; exit 1; fi
echo "install-parrot.sh OK"
