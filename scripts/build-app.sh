#!/bin/bash
# Builds build/dejaVu.app.
#
# Signing: macOS ties the Screen Recording permission to the app's signature.
# - With a real signing identity the permission survives rebuilds.
# - With ad-hoc signing ("-") you must grant it again after every rebuild.
# Set CODESIGN_IDENTITY to choose one. By default the script uses the first
# identity in your keychain, and falls back to ad-hoc signing.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/dejaVu"

APP="build/dejaVu.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/dejaVu"
cp Resources/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk 'NR==1 && $2 ~ /^[0-9A-F]{40}$/ {print $2}')"
fi
codesign --force --sign "${IDENTITY:--}" --identifier io.github.bayshores.dejavu "$APP"

echo "Built $APP"
echo "Start it with: open $APP"
