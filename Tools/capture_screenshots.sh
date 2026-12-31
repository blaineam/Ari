#!/usr/bin/env bash
# Capture Ari Helper iOS + watchOS App Store screenshots.
#
# iPhone + iPad run through the shared, status-bar-guarded capture library
# (_shared/screenshots/capture-lib.sh): it sweeps every OTHER third-party app
# off the shared simulator before install, relaunches the target if a
# "back to <App>" breadcrumb is detected, and OCRs the top strip so a
# contaminated frame FAILS the run instead of shipping. (An "◀ Enter Space"
# breadcrumb reached the live iPhone + iPad hero shots before this existed.)
#
# The AriScreenshots target excludes MLX (which can't build for the iOS
# simulator here) and renders the real UI with fictional demo data. Demo mode
# is switched on via seeded UserDefaults — AriScreenshotMode (Bool) and
# AriScreenshotScene (String) both fall back to UserDefaults.standard — so the
# shared cap_seed/cap_launch/cap_screenshot helpers drive it directly.
#
# Output: screenshots/<DEVICE_KEY>/NN-<scene>.png ready for Monkr framing via
# ../../_shared/update-screenshots.sh (see .local-screenshots.conf).
set -euo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
source "../../_shared/screenshots/capture-lib.sh"

BUNDLE_ID="com.blaineam.Ari"
SCHEME="AriScreenshots"
PROJECT="Ari.xcodeproj"
# iPadOS prints the FOREGROUND app's own name in the status bar; name it so the
# guard treats only OTHER apps' names as leaks.
export CAP_APP_NAME="Ari"
# The live camera's status pill ("Ready") sits in the top strip on iPad.
export CAP_STATUSBAR_ALLOW="Bereit,Listo,Pronto,Prêt,Ready,就绪,準備完了,준비됨"

# ASC display order. Ari 7 leads with the live camera and its two studios
# after chat; the rest
# keep the 5.8.1 listing's order. image/vision require demo assets in
# Assets.xcassets.
SCENES=(chat live-camera photo-studio film-studio model-management sidebar api-settings image vision soundboard)

# device name | output key
# Partial retakes (all optional, default = everything):
#   SHOT_SCENES="01-chat 02-live-camera"   only those iPhone/iPad scenes (file stems); other frames stay
#   SHOT_DEVICES="iphone-6.9"              only those device keys (iphone-6.9 ipad-13 watch-46mm)
# A partial run overlays existing frames instead of wiping the device dir.
shot_wanted() { # <NN-scene>
  [ -z "${SHOT_SCENES:-}" ] && return 0
  case " $SHOT_SCENES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
device_wanted() { # <key>
  [ -z "${SHOT_DEVICES:-}" ] && return 0
  case " $SHOT_DEVICES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# IPHONE_SIM: a dedicated capture simulator (never the stock one other apps' rigs share).
DEVICES=(
  "${IPHONE_SIM:-iPhone 17 Pro Max}:iphone-6.9"
  "iPad Pro 13-inch (M4):ipad-13"
)

# Mute the Mac during capture (sim chimes / stray audio from scene renders) and
# ALWAYS restore the previous volume, even on failure.
SAVED_VOLUME=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo "")
restore_volume() {
  [[ -n "$SAVED_VOLUME" ]] && osascript -e "set volume output volume $SAVED_VOLUME" 2>/dev/null || true
}
trap restore_volume EXIT
[[ -n "$SAVED_VOLUME" ]] && osascript -e 'set volume output volume 0' 2>/dev/null || true

# Build the no-MLX AriScreenshots target once; the sim binary is universal and
# installs on both the iPhone and iPad simulators.
DD="/tmp/ari-shots-dd-iphone"
echo "• Building AriScreenshots (no-MLX) for iphonesimulator…"
mkdir -p "$DD"
BUILD_UDID="${IPHONE_UDID:-$(cap_resolve_udid "${IPHONE_SIM:-iPhone 17 Pro Max}")}"
# A concrete simulator destination: the generic one leaves SwiftTerm's build-info plugin
# without its generator tool ("Build input file cannot be found ... SwiftTermBuildInfoGenerator").
xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
  -destination "id=$BUILD_UDID" -configuration Debug \
  -derivedDataPath "$DD" -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO build >"$DD/build.log" 2>&1 || {
    echo "  build failed; tail of log:"; tail -40 "$DD/build.log"; exit 1; }
APP=$(find "$DD/Build/Products" -name "AriScreenshots.app" -maxdepth 3 | head -1)
[[ -z "$APP" ]] && { echo "AriScreenshots.app not found after build"; exit 1; }

# Strip the bundled multi-GB local model from the install candidate — the
# screenshot scenes never run inference and the copy/install otherwise takes
# minutes (see screenshot-constraints memory).
find "$APP" -maxdepth 1 \( -iname '*gemma*' -o -name 'Models' -o -name '*.gguf' \) -print0 2>/dev/null \
  | while IFS= read -r -d '' model_dir; do
      echo "  – stripping $(basename "$model_dir") from .app"; rm -rf "$model_dir"
    done

for entry in "${DEVICES[@]}"; do
  DEVICE_NAME="${entry%%:*}"
  DEVICE_KEY="${entry##*:}"
  device_wanted "$DEVICE_KEY" || continue
  OUT="screenshots/$DEVICE_KEY"
  echo ""
  echo "• $DEVICE_NAME → $OUT"
  if [ "$DEVICE_KEY" = "iphone-6.9" ] && [ -n "${IPHONE_UDID:-}" ]; then UDID="$IPHONE_UDID"; else UDID=$(cap_resolve_udid "$DEVICE_NAME"); fi
  cap_boot "$UDID"
  # Pin Light appearance so the set is coherent across devices (the shared
  # simulators can carry different Light/Dark settings; the listing is Light).
  xcrun simctl ui "$UDID" appearance light >/dev/null 2>&1 || true
  # Sweep foreign apps (breadcrumb source) + pin the App-Store-clean status bar.
  cap_clean_statusbar "$UDID" "$BUNDLE_ID"

  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl install "$UDID" "$APP"

  # Demo mode on; scene selected per-shot below.
  cap_seed_bool "$UDID" "$BUNDLE_ID" AriScreenshotMode true

  [ -n "${SHOT_SCENES:-}" ] || rm -rf "$OUT"; mkdir -p "$OUT"
  i=1
  for scene in "${SCENES[@]}"; do
    printf -v n "%02d" "$i"
    shot_wanted "$n-$scene" || { i=$((i+1)); continue; }
    cap_seed "$UDID" "$BUNDLE_ID" AriScreenshotScene "$scene" >/dev/null
    cap_launch "$UDID" "$BUNDLE_ID"
    cap_screenshot "$UDID" "$OUT/$n-$scene.png"
    i=$((i+1))
  done

  # Localized hero captures (CAP_LOCALES=big8) → <DEVICE_KEY>/<locale>/
  if [ -n "$(cap_locales)" ]; then
    for LOCALE in $(cap_locales); do
      echo "  — locale $LOCALE"
      mkdir -p "$OUT/$LOCALE"
      export CAP_EXTRA_LAUNCH_ARGS="$(cap_locale_args "$LOCALE")"
      li=1
      for scene in "${SCENES[@]}"; do
        printf -v ln "%02d" "$li"
        shot_wanted "$ln-$scene" || { li=$((li+1)); continue; }
        cap_seed "$UDID" "$BUNDLE_ID" AriScreenshotScene "$scene" >/dev/null
        cap_launch "$UDID" "$BUNDLE_ID"
        cap_screenshot "$UDID" "$OUT/$LOCALE/$ln-$scene.png"
        li=$((li+1))
      done
      unset CAP_EXTRA_LAUNCH_ARGS
    done
  fi

  cap_teardown "$UDID" "$BUNDLE_ID"
  echo "• Done → $OUT"
done

# ---------------------------------------------------------------------------
# Apple Watch leg (watch-46mm): the AriWatch app has its own screenshot mode
# (WatchSessionClient.isScreenshotMode) with canned, fictional demo chats —
# no WCSession, no speech. Raw PNGs land in screenshots/watch-46mm/ for the
# Ari-watch.monkr frame (416x496 → APP_WATCH_SERIES_10). watchOS has no
# "back to <App>" breadcrumb and a different status bar, so the iOS OCR guard
# does not apply here.
# ---------------------------------------------------------------------------
device_wanted watch-46mm || { echo "• Watch leg skipped (SHOT_DEVICES)"; exit 0; }
WATCH_DEVICE_NAME="${WATCH_DEVICE_NAME:-Apple Watch Series 11 (46mm)}"
WATCH_KEY="watch-46mm"
WATCH_BUNDLE_ID="com.blaineam.Ari.watchkitapp"
WATCH_DD="/tmp/ari-shots-dd-watch"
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
