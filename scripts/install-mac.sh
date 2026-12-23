#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_SRC="$ROOT/macos/build/Beamline.app"
DEST="/Applications/Beamline.app"

if [[ ! -d "$APP_SRC" ]]; then
    echo "==> Building Beamline.app first..."
    "$ROOT/macos/build_app.sh"
fi

echo "==> Installing Beamline.app to $DEST..."
rm -rf "$DEST"
cp -R "$APP_SRC" "$DEST"
echo "==> Done! Launch with: open /Applications/Beamline.app"
echo "    Tip: Copy /Applications/Beamline.app via AirDrop or Thunderbolt cable to your MacBook Air M1 as well."
