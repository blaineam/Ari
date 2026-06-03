#!/usr/bin/env zsh
# Capture Ari Helper iOS screenshots via the no-MLX AriScreenshots target.
#
# The AriScreenshots target excludes MLX (which can't build for the iOS
# simulator here) and renders the real UI with fictional demo data driven by
# `-AriScreenshotMode 1 -AriScreenshotScene <scene>`. Output PNGs land in
# screenshots/<DEVICE_KEY>/NN-<scene>.png ready for Monkr framing.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICE_NAME="${DEVICE_NAME:-iPhone 17 Pro Max}"
DEVICE_KEY="${DEVICE_KEY:-iphone-6.9}"
BUNDLE_ID="com.blaineam.Ari"
DD=".build-screenshots-iphone"
OUT="screenshots/$DEVICE_KEY"
# App Store order (image/vision require demo assets in Assets.xcassets).
SCENES=(chat model-management sidebar api-settings image vision)

UDID=$(xcrun simctl list devices available | grep -F "$DEVICE_NAME (" | head -1 | grep -oE "[0-9A-F-]{36}")
[[ -z "$UDID" ]] && { echo "No available '$DEVICE_NAME' simulator"; exit 1; }
echo "• Simulator: $DEVICE_NAME ($UDID)"

echo "• Building AriScreenshots (no-MLX) for iphonesimulator…"
xcodebuild -project Ari.xcodeproj -scheme AriScreenshots -sdk iphonesimulator \
  -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
  -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO build >/dev/null
APP=$(find "$DD/Build/Products" -name "AriScreenshots.app" -maxdepth 3 | head -1)

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP"
xcrun simctl status_bar "$UDID" override --time "9:41" \
  --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 2>/dev/null || true

mkdir -p "$OUT"; rm -f "$OUT"/*.png 2>/dev/null || true
i=1
for scene in "${SCENES[@]}"; do
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -AriScreenshotMode 1 -AriScreenshotScene "$scene" >/dev/null 2>&1
  sleep 4
  printf -v n "%02d" "$i"
  xcrun simctl io "$UDID" screenshot "$OUT/$n-$scene.png" >/dev/null 2>&1
  echo "  ✓ $n-$scene.png"
  i=$((i+1))
done
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
echo "• Done → $OUT"
