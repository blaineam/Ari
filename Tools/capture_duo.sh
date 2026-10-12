#!/usr/bin/env bash
#
# Captures Ari on the iPhone Duo: the COVER panel (1398x2034, folded) and the INNER panel
# (2853x2007 landscape, unfolded) — App Store slot APP_IPHONE_DUO.
#
# Mirrors Tools/capture_screenshots.sh's iPhone leg (AriScreenshots target, no-MLX, demo mode via
# seeded UserDefaults AriScreenshotMode + AriScreenshotScene), but runs on the Duo pair. Each scene
# is captured ONLY on the panel DUO_PLAN (in .local-screenshots.conf) assigns it.
#
# PRECONDITION: two booted iPhone Duo simulators, one folded (cover live) and one unfolded (inner
# live). A fresh boot always comes up folded and the fold cannot be scripted, so unfold one in
# Xcode's device hub once; this script never boots, reboots or shuts a Duo sim down (that would
# drop the posture). See _shared/screenshots/capture-lib.sh (cap_duo_*).
#
# Output: screenshots/iphone-duo-cover/ and screenshots/iphone-duo-inner/ (+ <locale>/ when
# CAP_LOCALES is set; localization is by launch arguments only). Set CAP_SKIP_CLEAN=1 to keep
# existing captures (e.g. to add one locale without wiping the others).
# Usage: ./Tools/capture_duo.sh
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
# shellcheck disable=SC1091
source "$PROJECT_ROOT/../../_shared/screenshots/capture-lib.sh"

BUNDLE_ID="com.blaineam.Ari"
SCHEME="AriScreenshots"
export CAP_APP_NAME="Ari"
# The live camera's status pill ("Ready") sits in the top strip.
export CAP_STATUSBAR_ALLOW="Bereit,Listo,Pronto,Prêt,Ready,就绪,準備完了,준비됨"
export CAP_STATUSBAR_STRIP=0.032   # wide panels: keep the OCR leak band shallow
OUT_DIR="$PROJECT_ROOT/screenshots"

# Same scenes + order as capture_screenshots.sh (NN = position in that list, 1-based).
SCENES=(chat live-camera photo-studio film-studio model-management sidebar api-settings image vision)

# Mute the Mac during capture and ALWAYS restore the previous volume.
SAVED_VOLUME=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo "")
restore_volume() {
  [[ -n "$SAVED_VOLUME" ]] && osascript -e "set volume output volume $SAVED_VOLUME" 2>/dev/null || true
}
trap restore_volume EXIT
[[ -n "$SAVED_VOLUME" ]] && osascript -e 'set volume output volume 0' 2>/dev/null || true

# Persistent DerivedData (not /tmp). AriScreenshots does not embed the watch app, so the default
# forced -sdk iphonesimulator is fine (same as the iPhone rig).
cap_duo_prepare "Ari.xcodeproj" "$SCHEME" "$BUNDLE_ID" \
    "$HOME/Library/Developer/Xcode/DerivedData/ari-shots-duo"

# Each screen is shown ONCE, opened (inner) or folded (cover) — the plan lives in .local-screenshots.conf.
# shellcheck disable=SC1091
source "$PROJECT_ROOT/.local-screenshots.conf"
plan_posture() { local e; for e in "${DUO_PLAN[@]}"; do [ "${e%%:*}" = "$1" ] && { echo "${e##*:}"; return; }; done; }

for POSTURE in cover inner; do
    [ -z "${CAP_SKIP_CLEAN:-}" ] && rm -rf "$OUT_DIR/iphone-duo-$POSTURE"
    mkdir -p "$OUT_DIR/iphone-duo-$POSTURE"
    # Demo mode on (scene is set per shot below); persists in the sim's defaults.
    cap_seed_bool "$(cap_duo_udid "$POSTURE")" "$BUNDLE_ID" AriScreenshotMode true
done

capture_locale() {  # capture_locale <locale or "" for the English base>
    local locale="$1" scene file nn posture udid dir i=0
    local args=""; [ -n "$locale" ] && args="$(cap_locale_args "$locale")"
    echo "  — ${locale:-en-US}"
    for scene in "${SCENES[@]}"; do
        i=$((i+1)); printf -v nn "%02d" "$i"; file="$nn-$scene"
        posture="$(plan_posture "$nn")"
        [ -n "$posture" ] || { echo "  ✗ $file is not in DUO_PLAN" >&2; return 1; }
        udid="$(cap_duo_udid "$posture")"
        dir="$OUT_DIR/iphone-duo-$posture"; [ -n "$locale" ] && dir="$dir/$locale"; mkdir -p "$dir"
        cap_seed "$udid" "$BUNDLE_ID" AriScreenshotScene "$scene" >/dev/null
        cap_terminate_foreign "$udid" "$BUNDLE_ID"
        # Launch arguments only — a system-language change would reboot the sim and drop the posture.
        CAP_EXTRA_LAUNCH_ARGS="$args" cap_launch "$udid" "$BUNDLE_ID"
        cap_duo_shot "$posture" "$dir/$file.png" 4
    done
}

capture_locale ""
for LOCALE in $(cap_locales); do capture_locale "$LOCALE"; done
for POSTURE in cover inner; do xcrun simctl terminate "$(cap_duo_udid "$POSTURE")" "$BUNDLE_ID" >/dev/null 2>&1 || true; done
echo "✓ Duo captures: $OUT_DIR/iphone-duo-{cover,inner}"
