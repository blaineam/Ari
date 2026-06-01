#!/bin/zsh
# build-direct-distribution.sh
#
# Build, sign, notarize, and publish the Developer-ID-signed direct-distribution
# build of Ari (Ari-Direct scheme, Release-Direct configuration) so it can be
# downloaded outside of the App Store from the work machine.
#
# Pipeline:
#   1. xcodebuild archive   — Ari-Direct scheme, Release-Direct config
#   2. xcodebuild -exportArchive with method=developer-id (Developer ID signing)
#   3. xcrun notarytool submit --wait  (uses ASC API key already present)
#   4. xcrun stapler staple
#   5. ditto into a single zip
#   6. atomic-copy to PUBLISH_PATH (default: PCloud shared apps folder)
#
# Designed to be invoked either standalone:
#     ~/Documents/mine/Personal/Apps/Ari/Ari/scripts/build-direct-distribution.sh
# or as the POSTBUILD_CMD of the shared local-ci-archive.sh pipeline.
#
# Required env (or set in ../.local-ci.conf — sourced by local-ci-archive.sh):
#   ASC_API_KEY_PATH   absolute path to AuthKey_*.p8
#   ASC_API_KEY_ID     key id (the suffix of the .p8 filename)
#   ASC_API_ISSUER_ID  ASC issuer UUID
#   TEAM_ID            Developer team id (auto-detected by the shared script)
#
# Optional env:
#   PUBLISH_PATH       output zip destination
#                      default: $HOME/Library/CloudStorage/EnterSpace-EnterSpace/PCloud/Shared/Apps/Ari.zip
#   DIRECT_SCHEME      Xcode scheme         default: Ari-Direct
#   DIRECT_CONFIG      build configuration  default: Release-Direct
#   SKIP_NOTARIZE      1 to skip notarize+staple (faster iteration; not for publish)
#

set -euo pipefail

log()  { print -P "%F{cyan}▶%f $*" >&2; }
ok()   { print -P "%F{green}✓%f $*" >&2; }
warn() { print -P "%F{yellow}⚠%f $*" >&2; }
err()  { print -P "%F{red}✗%f $*" >&2; }
die()  { err "$@"; exit 1; }

# ---------------------------------------------------------------------------
# Locate the project — script lives at <project>/scripts/build-direct-distribution.sh
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
XCODEPROJ="$PROJECT_DIR/Ari.xcodeproj"
[[ -d "$XCODEPROJ" ]] || die "Ari.xcodeproj not found at $XCODEPROJ"

DIRECT_SCHEME="${DIRECT_SCHEME:-Ari-Direct}"
DIRECT_CONFIG="${DIRECT_CONFIG:-Release-Direct}"
PUBLISH_PATH="${PUBLISH_PATH:-$HOME/Library/CloudStorage/EnterSpace-EnterSpace/PCloud/Shared/Apps/Ari.zip}"

BUILD_DIR="$PROJECT_DIR/build/local-ci"
DIRECT_ARCHIVE="$BUILD_DIR/Ari-Direct.xcarchive"
DIRECT_EXPORT_DIR="$BUILD_DIR/Ari-Direct-export"
DIRECT_OPTS_PLIST="$BUILD_DIR/Ari-Direct-ExportOptions.plist"
LOGS_DIR="$BUILD_DIR/logs"
mkdir -p "$BUILD_DIR" "$LOGS_DIR"

# Local "latest stable" copy lives next to existing DirectDistribution/Ari.app
# so the in-tree app/zip stay current after every run.
LOCAL_DIST_DIR="$PROJECT_DIR/../DirectDistribution"
LOCAL_APP_DEST="$LOCAL_DIST_DIR/Ari.app"
LOCAL_ZIP_DEST="$LOCAL_DIST_DIR/Ari.zip"

# ---------------------------------------------------------------------------
# Resolve TEAM_ID (matches the shared script's auto-detect)
# ---------------------------------------------------------------------------
if [[ -z "${TEAM_ID:-}" ]]; then
    TEAM_ID=$(xcodebuild -project "$XCODEPROJ" -showBuildSettings 2>/dev/null \
        | awk -F' = ' '/^[[:space:]]+DEVELOPMENT_TEAM = / {print $2; exit}' \
        | xargs)
fi
[[ -n "$TEAM_ID" ]] || die "could not detect DEVELOPMENT_TEAM — set TEAM_ID in .local-ci.conf"

# ---------------------------------------------------------------------------
# Resolve ASC API credentials (required for notarytool — same key the App
# Store upload step uses, so they're already loaded when this runs as a
# POSTBUILD_CMD).
# ---------------------------------------------------------------------------
SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
    if [[ -z "${ASC_API_KEY_PATH:-}" ]]; then
        for DIR in "$HOME/.appstoreconnect/private_keys" "$HOME/private_keys"; do
            CAND=$(ls "$DIR"/AuthKey_*.p8 2>/dev/null | head -1 || true)
            [[ -n "$CAND" ]] && ASC_API_KEY_PATH="$CAND" && break
        done
    fi
    [[ -n "${ASC_API_KEY_PATH:-}" ]] || die "no App Store Connect API key for notarytool — drop a .p8 at ~/.appstoreconnect/private_keys/ or set SKIP_NOTARIZE=1"
    if [[ -z "${ASC_API_KEY_ID:-}" ]]; then
        FN="$(basename "$ASC_API_KEY_PATH")"
        ASC_API_KEY_ID="${FN#AuthKey_}"; ASC_API_KEY_ID="${ASC_API_KEY_ID%.p8}"
    fi
    [[ -n "${ASC_API_ISSUER_ID:-}" ]] || die "ASC_API_ISSUER_ID is required for notarytool"
fi

print -P "\n%F{magenta}%B=== direct distribution: $DIRECT_SCHEME ($DIRECT_CONFIG) ===%b" >&2
ok "team:      $TEAM_ID"
ok "scheme:    $DIRECT_SCHEME"
ok "config:    $DIRECT_CONFIG"
ok "publish:   $PUBLISH_PATH"

# ---------------------------------------------------------------------------
# 1+2. Archive + Export with Developer ID method
#
# If a previously-exported .app is still on disk, skip both steps so a failed
# notarize/publish run can resume in seconds instead of redoing the ~10-min
# archive. Set FORCE_REBUILD=1 to ignore the cache and start from scratch.
# ---------------------------------------------------------------------------
EXISTING_APP=$(find "$DIRECT_EXPORT_DIR" -maxdepth 2 -name "*.app" 2>/dev/null | head -1)
if [[ -n "$EXISTING_APP" && -d "$DIRECT_ARCHIVE" && "${FORCE_REBUILD:-0}" != "1" ]]; then
    ok "reusing existing archive + export  (set FORCE_REBUILD=1 to redo)"
    ok "  archive: $DIRECT_ARCHIVE"
    ok "  app:     $EXISTING_APP"
    EXPORTED_APP="$EXISTING_APP"
else
    log "archive  (this is the slow step — full Release-Direct build)"
    rm -rf "$DIRECT_ARCHIVE"
    ARCHIVE_LOG="$LOGS_DIR/Ari-Direct-archive.log"
    if ! xcodebuild \
        -project "$XCODEPROJ" \
        -scheme "$DIRECT_SCHEME" \
        -configuration "$DIRECT_CONFIG" \
        -destination "platform=macOS" \
        -archivePath "$DIRECT_ARCHIVE" \
        -allowProvisioningUpdates \
        -skipMacroValidation \
        -skipPackagePluginValidation \
        archive >"$ARCHIVE_LOG" 2>&1
    then
        err "archive failed — see $ARCHIVE_LOG"
        tail -40 "$ARCHIVE_LOG" >&2
        exit 1
    fi
    ok "archive ok  ($DIRECT_ARCHIVE)"

    log "export Developer ID"
    rm -rf "$DIRECT_EXPORT_DIR"
    cat > "$DIRECT_OPTS_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
    <key>destination</key>
    <string>export</string>
    <key>signingStyle</key>
    <string>automatic</string>
</dict>
</plist>
EOF

    EXPORT_LOG="$LOGS_DIR/Ari-Direct-export.log"
    if ! xcodebuild \
        -exportArchive \
        -archivePath "$DIRECT_ARCHIVE" \
        -exportOptionsPlist "$DIRECT_OPTS_PLIST" \
        -exportPath "$DIRECT_EXPORT_DIR" \
        -allowProvisioningUpdates >"$EXPORT_LOG" 2>&1
    then
        err "export failed — see $EXPORT_LOG"
        tail -60 "$EXPORT_LOG" >&2
        exit 1
    fi

    EXPORTED_APP=$(find "$DIRECT_EXPORT_DIR" -maxdepth 2 -name "*.app" | head -1)
    [[ -n "$EXPORTED_APP" ]] || die "export ran but no .app was produced — see $EXPORT_LOG"
    ok "export ok  ($EXPORTED_APP)"
fi

# Sanity-check: must be Developer ID signed (notarytool will reject ad-hoc).
# Capture into a var first, then parse — piping into `awk … exit` makes awk
# close the pipe early, codesign dies with SIGPIPE, and `set -o pipefail`
# would trip the whole script.
CODESIGN_OUT=$(codesign -dvv "$EXPORTED_APP" 2>&1 || true)
SIGN_AUTH=$(printf '%s\n' "$CODESIGN_OUT" | grep '^Authority=' | head -1 | sed 's/^Authority=//' || true)
case "$SIGN_AUTH" in
    "Developer ID Application"*)
        ok "signature: $SIGN_AUTH"
        ;;
    *)
        warn "unexpected signing authority: '$SIGN_AUTH' — notarization may fail"
        ;;
esac

# ---------------------------------------------------------------------------
# 3. Notarize + staple  (skippable for fast smoke-test runs)
# ---------------------------------------------------------------------------
if [[ "$SKIP_NOTARIZE" == "1" ]]; then
    warn "SKIP_NOTARIZE=1 — skipping notarize+staple (build is NOT publishable)"
else
    SUBMIT_ZIP="$BUILD_DIR/Ari-Direct-notarize.zip"
    log "creating zip for notarization submission…"
    rm -f "$SUBMIT_ZIP"
    # /usr/bin/ditto preserves extended attributes and resource forks — required
    # for codesign'd bundles to survive a round-trip through zip.
    ditto -c -k --keepParent --sequesterRsrc "$EXPORTED_APP" "$SUBMIT_ZIP"

    log "notarytool submit  (waits for verdict — can take several minutes)"
    NOTARIZE_LOG="$LOGS_DIR/Ari-Direct-notarize.log"
    if ! xcrun notarytool submit "$SUBMIT_ZIP" \
        --key "$ASC_API_KEY_PATH" \
        --key-id "$ASC_API_KEY_ID" \
        --issuer "$ASC_API_ISSUER_ID" \
        --team-id "$TEAM_ID" \
        --wait \
        --output-format json >"$NOTARIZE_LOG" 2>&1
    then
        err "notarize failed — see $NOTARIZE_LOG"
        tail -40 "$NOTARIZE_LOG" >&2
        # Pull the submission id and fetch the developer log for triage.
        SUB_ID=$(python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1]))["id"])
except Exception:
    pass' "$NOTARIZE_LOG" 2>/dev/null || true)
        if [[ -n "$SUB_ID" ]]; then
            err "fetching notarytool log for submission $SUB_ID"
            xcrun notarytool log "$SUB_ID" \
                --key "$ASC_API_KEY_PATH" \
                --key-id "$ASC_API_KEY_ID" \
                --issuer "$ASC_API_ISSUER_ID" \
                "$LOGS_DIR/Ari-Direct-notarize-detail.json" >&2 || true
            cat "$LOGS_DIR/Ari-Direct-notarize-detail.json" >&2 || true
        fi
        exit 1
    fi
    ok "notarize accepted"

    log "stapling ticket onto .app"
    if ! xcrun stapler staple "$EXPORTED_APP" >>"$NOTARIZE_LOG" 2>&1; then
        err "staple failed — see $NOTARIZE_LOG"
        tail -20 "$NOTARIZE_LOG" >&2
        exit 1
    fi
    if ! xcrun stapler validate "$EXPORTED_APP" >>"$NOTARIZE_LOG" 2>&1; then
        warn "stapler validate failed — Gatekeeper may still flag on first launch"
    else
        ok "staple validated"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Zip + publish
# ---------------------------------------------------------------------------
FINAL_ZIP="$BUILD_DIR/Ari.zip"
log "creating publish zip"
rm -f "$FINAL_ZIP"
ditto -c -k --keepParent --sequesterRsrc "$EXPORTED_APP" "$FINAL_ZIP"
ZIP_SIZE=$(du -h "$FINAL_ZIP" | awk '{print $1}')
ok "zip ok  ($FINAL_ZIP, $ZIP_SIZE)"

# Refresh the in-tree DirectDistribution copies so the repo always has the
# latest stapled build.
log "refreshing in-tree DirectDistribution copies"
mkdir -p "$LOCAL_DIST_DIR"
rm -rf "$LOCAL_APP_DEST"
ditto "$EXPORTED_APP" "$LOCAL_APP_DEST"
cp -f "$FINAL_ZIP" "$LOCAL_ZIP_DEST"
ok "in-tree refreshed  ($LOCAL_DIST_DIR)"

# Publish to the cloud-sync path — atomic write so a partially-copied file is
# never visible to readers polling the folder.
log "publishing to $PUBLISH_PATH"
PUBLISH_PARENT="$(dirname "$PUBLISH_PATH")"
if [[ ! -d "$PUBLISH_PARENT" ]]; then
    warn "publish parent does not exist: $PUBLISH_PARENT"
    warn "skipping cloud publish (cloud drive likely offline) — local copy is at $LOCAL_ZIP_DEST"
else
    TMP_PATH="$PUBLISH_PARENT/.Ari.zip.$$"
    cp -f "$FINAL_ZIP" "$TMP_PATH"
    mv -f "$TMP_PATH" "$PUBLISH_PATH"
    ok "published  ($PUBLISH_PATH)"
fi

print -P "\n%F{green}%B=== direct distribution done ===%b" >&2
print "Local app: $LOCAL_APP_DEST"
print "Local zip: $LOCAL_ZIP_DEST"
print "Published: $PUBLISH_PATH"
