#!/usr/bin/env zsh
# Capture Ari Helper iOS + watchOS screenshots via the no-MLX AriScreenshots
# target (iPhone) and the AriWatch app's own screenshot mode (watch).
#
# The AriScreenshots target excludes MLX (which can't build for the iOS
# simulator here) and renders the real UI with fictional demo data driven by
# `-AriScreenshotMode 1 -AriScreenshotScene <scene>`. Output PNGs land in
# screenshots/<DEVICE_KEY>/NN-<scene>.png ready for Monkr framing.
set -euo pipefail
cd "$(dirname "$0")/.."

# Shared capture helpers — used here for status-bar hygiene: these simulators
# are shared with ~20 other apps, and an app left running can stamp a
# "back to <App>" breadcrumb into our status bar. See capture-lib.sh.
source "$(cd "$(dirname "$0")/../../../_shared/screenshots" && pwd)/capture-lib.sh"

DEVICE_NAME="${DEVICE_NAME:-iPhone 17 Pro Max}"
DEVICE_KEY="${DEVICE_KEY:-iphone-6.9}"
BUNDLE_ID="com.blaineam.Ari"
DD=".build-screenshots-iphone"
OUT="screenshots/$DEVICE_KEY"
# App Store order (image/vision require demo assets in Assets.xcassets).
SCENES=(chat model-management sidebar api-settings image vision)

# Mute the Mac during capture (sim chimes / any stray audio from scene
# renders) and ALWAYS restore the previous volume, even on failure.
SAVED_VOLUME=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo "")
restore_volume() {
  [[ -n "$SAVED_VOLUME" ]] && osascript -e "set volume output volume $SAVED_VOLUME" 2>/dev/null || true
}
trap restore_volume EXIT
[[ -n "$SAVED_VOLUME" ]] && osascript -e 'set volume output volume 0' 2>/dev/null || true

UDID=$(xcrun simctl list devices available | grep -F "$DEVICE_NAME (" | head -1 | grep -oE "[0-9A-F-]{36}")
[[ -z "$UDID" ]] && { echo "No available '$DEVICE_NAME' simulator"; exit 1; }
echo "• Simulator: $DEVICE_NAME ($UDID)"

echo "• Building AriScreenshots (no-MLX) for iphonesimulator…"
xcodebuild -project Ari.xcodeproj -scheme AriScreenshots -sdk iphonesimulator \
  -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
  -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO build >/dev/null
APP=$(find "$DD/Build/Products" -name "AriScreenshots.app" -maxdepth 3 | head -1)

# Strip the bundled multi-GB local model from the install candidate — the
# screenshot scenes never run inference and the copy/install otherwise takes
# minutes (see screenshot-constraints memory).
for model_dir in "$APP"/*gemma*(N) "$APP"/Models(N) "$APP"/*.gguf(N); do
  [[ -e "$model_dir" ]] && { echo "  – stripping $(basename "$model_dir") from .app"; rm -rf "$model_dir"; }
done

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP"
cap_clean_statusbar "$UDID"

mkdir -p "$OUT"; rm -f "$OUT"/*.png 2>/dev/null || true
i=1
for scene in "${SCENES[@]}"; do
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -AriScreenshotMode 1 -AriScreenshotScene "$scene" >/dev/null 2>&1
  sleep 4
  printf -v n "%02d" "$i"
  xcrun simctl io "$UDID" screenshot "$OUT/$n-$scene.png" >/dev/null 2>&1
  cap_verify_statusbar "$OUT/$n-$scene.png" || { echo "  ✗ $n-$scene.png rejected — status bar leak" >&2; exit 1; }
  echo "  ✓ $n-$scene.png"
  i=$((i+1))
done
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
echo "• Done → $OUT"

# ---------------------------------------------------------------------------
# Apple Watch leg (watch-46mm): the AriWatch app has its own screenshot mode
# (WatchSessionClient.isScreenshotMode) with canned, fictional demo chats —
# no WCSession, no speech. Raw PNGs land in screenshots/watch-46mm/ for the
# Ari-watch.monkr frame (416x496 → APP_WATCH_SERIES_10).
# ---------------------------------------------------------------------------
WATCH_DEVICE_NAME="${WATCH_DEVICE_NAME:-Apple Watch Series 11 (46mm)}"
WATCH_KEY="watch-46mm"
WATCH_BUNDLE_ID="com.blaineam.Ari.watchkitapp"
WATCH_DD=".build-screenshots-watch"
WATCH_OUT="screenshots/$WATCH_KEY"
WATCH_SCENES=(chat queued)

WUDID=$(xcrun simctl list devices available | grep -F "$WATCH_DEVICE_NAME (" | head -1 | grep -oE "[0-9A-F-]{36}")
[[ -z "$WUDID" ]] && { echo "No available '$WATCH_DEVICE_NAME' simulator"; exit 1; }
echo "• Watch simulator: $WATCH_DEVICE_NAME ($WUDID)"

echo "• Building AriWatch for watchsimulator…"
xcodebuild -project Ari.xcodeproj -scheme AriWatch -sdk watchsimulator \
  -destination "platform=watchOS Simulator,id=$WUDID" -configuration Debug \
  -derivedDataPath "$WATCH_DD" CODE_SIGNING_ALLOWED=NO build >/dev/null
WATCH_APP=$(find "$WATCH_DD/Build/Products" -name "AriWatch.app" -maxdepth 3 | head -1)
[[ -z "$WATCH_APP" ]] && { echo "AriWatch.app not found after build"; exit 1; }

xcrun simctl boot "$WUDID" 2>/dev/null || true
xcrun simctl bootstatus "$WUDID" -b >/dev/null 2>&1 || true
xcrun simctl install "$WUDID" "$WATCH_APP"
# Watch: sweep foreign apps (same breadcrumb risk) but keep the watch-specific
# override — the watch status bar has no cellular/wifi affordances to pin.
cap_terminate_foreign "$WUDID"
xcrun simctl status_bar "$WUDID" override --time "9:41" 2>/dev/null || true

mkdir -p "$WATCH_OUT"; rm -f "$WATCH_OUT"/*.png 2>/dev/null || true
i=1
for scene in "${WATCH_SCENES[@]}"; do
  xcrun simctl terminate "$WUDID" "$WATCH_BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$WUDID" "$WATCH_BUNDLE_ID" -AriScreenshotMode 1 -AriScreenshotScene "$scene" >/dev/null 2>&1
  sleep 4
  printf -v n "%02d" "$i"
  xcrun simctl io "$WUDID" screenshot "$WATCH_OUT/$n-$scene.png" >/dev/null 2>&1
  echo "  ✓ $WATCH_KEY/$n-$scene.png"
  i=$((i+1))
done
xcrun simctl terminate "$WUDID" "$WATCH_BUNDLE_ID" 2>/dev/null || true
echo "• Done → $WATCH_OUT"
