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
# Stamp file keyed to the source version that produced the cached archive. Lives next
# to the archive (not inside it) so xcodebuild doesn't clobber it.
CACHE_STAMP_FILE="$BUILD_DIR/.Ari-Direct.cache-version"
LOGS_DIR="$BUILD_DIR/logs"
mkdir -p "$BUILD_DIR" "$LOGS_DIR"

# Local "latest stable" copy of the signed app + zip, refreshed every run.
#
# This deliberately lives OUTSIDE ~/Documents. The repo is in iCloud Drive, and
# fileproviderd stamps com.apple.FinderInfo onto every node of a bundle stored
# there, so `codesign --verify --deep --strict` on the copy fails with "resource
# fork, Finder information, or similar detritus not allowed". That is not a bad
# build -- the signature is fine -- but it makes the local copy unverifiable and
# useless as a recovery artifact. Stripping in place does not work: the xattrs
# come back within seconds, faster than `xattr -cr; codesign --verify` runs as a
# single command. Outside the synced tree one strip holds.
#
# Override with LOCAL_DIST_DIR=... if you want it elsewhere; just keep it off
# ~/Documents and ~/Desktop.
LOCAL_DIST_DIR="${LOCAL_DIST_DIR:-$HOME/Builds/Ari/DirectDistribution}"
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
# If a previously-exported .app is still on disk AND it was built from the same
# MARKETING_VERSION/CURRENT_PROJECT_VERSION as the current source, skip both
# steps so a failed notarize/publish run can resume in seconds. Mismatched
# versions (e.g. a release-time version bump after a prior local build) force
# a rebuild so we never ship stale binaries. Set FORCE_REBUILD=1 to ignore the
# cache entirely.
# ---------------------------------------------------------------------------

# Read MARKETING_VERSION + CURRENT_PROJECT_VERSION from the project's
# Release-Direct settings. This is what `xcodebuild archive` will stamp into
# the produced Info.plist, so it's the right key for our cache.
CURRENT_VER=$(xcodebuild -project "$XCODEPROJ" -scheme "$DIRECT_SCHEME" -configuration "$DIRECT_CONFIG" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '
        /^[[:space:]]+MARKETING_VERSION = / {mv=$2}
        /^[[:space:]]+CURRENT_PROJECT_VERSION = / {cv=$2}
        END {gsub(/^[ \t]+|[ \t]+$/, "", mv); gsub(/^[ \t]+|[ \t]+$/, "", cv); print mv "/" cv}')
[[ -n "$CURRENT_VER" && "$CURRENT_VER" != "/" ]] || die "could not read MARKETING_VERSION/CURRENT_PROJECT_VERSION from $DIRECT_SCHEME ($DIRECT_CONFIG)"

# The version numbers alone are not a cache key: a security fix committed without a
# version bump would find the old exported .app and stamp, then notarize and publish the
# previous (vulnerable) binary. Key on the source commit and the Package.resolved hash too,
# and never reuse a cache built from a tree with uncommitted changes.
SRC_ROOT=$(git -C "${0:A:h}" rev-parse --show-toplevel 2>/dev/null || true)
SRC_DIRTY=0
if [[ -n "$SRC_ROOT" ]]; then
    SRC_HEAD=$(git -C "$SRC_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
    RESOLVED_HASH=$(cat "$SRC_ROOT"/Package.resolved "$SRC_ROOT"/*.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved 2>/dev/null | shasum -a 256 | cut -c1-12)
    CURRENT_VER="$CURRENT_VER@$SRC_HEAD+$RESOLVED_HASH"
    [[ -z "$(git -C "$SRC_ROOT" status --porcelain 2>/dev/null)" ]] || SRC_DIRTY=1
else
    SRC_DIRTY=1
fi
if [[ "$SRC_DIRTY" == "1" ]]; then
    warn "working tree has uncommitted changes (or is not a git checkout) — not reusing a cached archive"
    FORCE_REBUILD=1
fi

# EXISTING_APP probe — guarded for missing dir.
# `find` on a non-existent dir exits non-zero, which combined with
# `set -o pipefail` kills the parent shell. Skip the find entirely
# when the dir doesn't exist (also the common case after a cache wipe).
if [[ -d "$DIRECT_EXPORT_DIR" ]]; then
    EXISTING_APP=$(find "$DIRECT_EXPORT_DIR" -maxdepth 2 -name "*.app" 2>/dev/null | head -1 || true)
else
    EXISTING_APP=""
fi
CACHE_HIT=0
if [[ -n "$EXISTING_APP" && -d "$DIRECT_ARCHIVE" && "${FORCE_REBUILD:-0}" != "1" ]]; then
    CACHED_VER=$(cat "$CACHE_STAMP_FILE" 2>/dev/null || true)
    if [[ -n "$CACHED_VER" && "$CACHED_VER" == "$CURRENT_VER" ]]; then
        CACHE_HIT=1
    elif [[ -n "$CACHED_VER" ]]; then
        warn "cached archive is for $CACHED_VER but source is now $CURRENT_VER — rebuilding"
    else
        warn "cached archive has no version stamp — rebuilding to avoid shipping stale binary"
    fi
fi

if [[ "$CACHE_HIT" == "1" ]]; then
    ok "reusing existing archive + export  ($CURRENT_VER, set FORCE_REBUILD=1 to redo)"
    ok "  archive: $DIRECT_ARCHIVE"
    ok "  app:     $EXISTING_APP"
    EXPORTED_APP="$EXISTING_APP"
else
    log "archive  (this is the slow step — full Release-Direct build, version $CURRENT_VER)"
    rm -rf "$DIRECT_ARCHIVE" "$CACHE_STAMP_FILE"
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
$( if [[ -n "${DIRECT_SIGNING_CERTIFICATE:-}" ]]; then
    # With several same-name Developer ID certs installed, automatic signing
    # picks its own (possibly not in the Xcode-managed Direct profile) and
    # then tries a cloud "repair" that API keys aren't allowed to perform for
    # Developer ID. Pin cert (SHA-1) + profile via .local-ci.conf and sign
    # manually instead. The app's APNs/iCloud entitlements make the profile
    # mandatory, so the mapping must name a profile that contains the cert.
    printf '    <key>signingStyle</key>\n    <string>manual</string>\n'
    printf '    <key>signingCertificate</key>\n    <string>%s</string>\n' "$DIRECT_SIGNING_CERTIFICATE"
    # Every signed bundle needs its own entry: the Photos editing extension
    # has its own identifier and its own profile. DIRECT_EXTENSION_PROFILES
    # is "bundle.id=Profile Name" pairs separated by ";".
    printf '    <key>provisioningProfiles</key>\n    <dict>\n'
    printf '        <key>%s</key>\n        <string>%s</string>\n' \
        "${DIRECT_BUNDLE_ID:-com.blaineam.Ari}" \
        "${DIRECT_PROVISIONING_PROFILE:-Mac Team Direct Provisioning Profile: com.blaineam.Ari}"
    for pair in ${(s:;:)${DIRECT_EXTENSION_PROFILES:-}}; do
        printf '        <key>%s</key>\n        <string>%s</string>\n' "${pair%%=*}" "${pair#*=}"
    done
    printf '    </dict>\n'
else
    printf '    <key>signingStyle</key>\n    <string>automatic</string>\n'
fi )
</dict>
</plist>
EOF

    EXPORT_LOG="$LOGS_DIR/Ari-Direct-export.log"
    # API-key auth: uploads sign xcodebuild out of the Xcode account, so
    # -allowProvisioningUpdates alone can't regenerate a stale Developer ID
    # profile (e.g. one that predates a renewed Developer ID certificate).
    if ! xcodebuild \
        -exportArchive \
        -archivePath "$DIRECT_ARCHIVE" \
        -exportOptionsPlist "$DIRECT_OPTS_PLIST" \
        -exportPath "$DIRECT_EXPORT_DIR" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$ASC_API_KEY_PATH" \
        -authenticationKeyID "$ASC_API_KEY_ID" \
        -authenticationKeyIssuerID "$ASC_API_ISSUER_ID" >"$EXPORT_LOG" 2>&1
    then
        err "export failed — see $EXPORT_LOG"
        tail -60 "$EXPORT_LOG" >&2
        exit 1
    fi

    EXPORTED_APP=$(find "$DIRECT_EXPORT_DIR" -maxdepth 2 -name "*.app" | head -1)
    [[ -n "$EXPORTED_APP" ]] || die "export ran but no .app was produced — see $EXPORT_LOG"
    ok "export ok  ($EXPORTED_APP)"

    # Stamp the cache so the next run can detect version drift and re-archive.
    # Written only after BOTH archive + export succeed so a half-finished cache
    # doesn't get reused.
    print -- "$CURRENT_VER" > "$CACHE_STAMP_FILE"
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
#
# Apple's notarytool submit + --wait pipeline is flaky for ~GB uploads — we
# see two distinct failure modes against the same network:
#   (a) S3 abortedUpload mid-multipart (Apple-side InternalError)
#   (b) HTTPError -1001 / -2102 on the post-upload status poll
# In case (b), the submission is already accepted server-side; the client
# just lost the connection. So on failure we:
#   1. Extract the submission ID from the partial JSON output (if any).
#   2. If we have an ID, poll `notarytool info <id>` directly until terminal
#      status — recovers (b) without burning another upload.
#   3. If no ID, the upload truly aborted; retry the whole submit.
# Three submit attempts total before we give up.
# ---------------------------------------------------------------------------

# Extract a submission ID from notarytool's (potentially-partial) output.
# notarytool prints {"id":"...","status":"...","message":"..."} on submit. Even
# when --wait fails, the initial submit response may already be in the log.
# Try a few formats: pure JSON, prose with embedded JSON, key-value table, and
# — critically — error messages whose URL path embeds the submission ID
# (e.g. https://.../notary/v2/submissions/<uuid>?).
extract_submission_id() {
    python3 - <<'PYEOF' "$1" 2>/dev/null || true
import json, re, sys
try:
    txt = open(sys.argv[1]).read()
except Exception:
    sys.exit(0)
# Pure JSON object?
try:
    obj = json.loads(txt)
    if isinstance(obj, dict) and "id" in obj:
        print(obj["id"]); sys.exit(0)
except Exception:
    pass
# Embedded {"id":"..."}
m = re.search(r'"id"\s*:\s*"([0-9a-fA-F-]{30,})"', txt)
if m:
    print(m.group(1)); sys.exit(0)
# Tabular "id: <uuid>" from --output-format text
m = re.search(r'^\s*id\s*[:=]\s*([0-9a-fA-F-]{30,})', txt, re.MULTILINE)
if m:
    print(m.group(1)); sys.exit(0)
# URL in an error message: .../notary/v2/submissions/<uuid>
m = re.search(r'/notary/v\d+/submissions/([0-9a-fA-F-]{30,})', txt)
if m:
    print(m.group(1)); sys.exit(0)
PYEOF
}

extract_submission_status() {
    python3 - <<'PYEOF' "$1" 2>/dev/null || true
import json, re, sys
try:
    txt = open(sys.argv[1]).read()
except Exception:
    sys.exit(0)
try:
    obj = json.loads(txt)
    if isinstance(obj, dict) and "status" in obj:
        print(obj["status"]); sys.exit(0)
except Exception:
    pass
m = re.search(r'"status"\s*:\s*"([^"]+)"', txt)
if m:
    print(m.group(1)); sys.exit(0)
m = re.search(r'^\s*status\s*[:=]\s*([A-Za-z ]+)', txt, re.MULTILINE)
if m:
    print(m.group(1).strip()); sys.exit(0)
PYEOF
}

# Poll an existing submission until it's terminal. Returns:
#   0 = Accepted
#   1 = Invalid/Rejected (terminal failure, no point retrying)
#   2 = polling exhausted (caller may want to re-submit)
poll_submission_until_terminal() {
    local SUB_ID="$1"
    local POLL_LOG="$LOGS_DIR/Ari-Direct-notarize-poll.log"
    local MAX_POLLS=30  # ~30 min at 60s intervals
    local i
    for i in $(seq 1 $MAX_POLLS); do
        if xcrun notarytool info "$SUB_ID" \
            --key "$ASC_API_KEY_PATH" \
            --key-id "$ASC_API_KEY_ID" \
            --issuer "$ASC_API_ISSUER_ID" \
            --output-format json >"$POLL_LOG" 2>&1
        then
            local STATUS
            STATUS=$(extract_submission_status "$POLL_LOG")
            case "$STATUS" in
                Accepted)
                    ok "  poll $i/$MAX_POLLS: $STATUS"
                    return 0
                    ;;
                Invalid|Rejected)
                    err "  poll $i/$MAX_POLLS: $STATUS"
                    return 1
                    ;;
                *)
                    log "  poll $i/$MAX_POLLS: ${STATUS:-(unknown)}"
                    ;;
            esac
        else
            warn "  poll $i/$MAX_POLLS: notarytool info errored, retrying"
        fi
        sleep 60
    done
    err "polling exhausted after $MAX_POLLS attempts"
    return 2
}

notarize_with_retry() {
    local SUBMIT_ZIP="$1"
    local NOTARIZE_LOG="$2"
    local MAX_ATTEMPTS=3
    local attempt

    for attempt in $(seq 1 $MAX_ATTEMPTS); do
        log "notarytool submit (attempt $attempt/$MAX_ATTEMPTS, --wait --timeout 30m)"
        local SUBMIT_OK=0
        if xcrun notarytool submit "$SUBMIT_ZIP" \
            --key "$ASC_API_KEY_PATH" \
            --key-id "$ASC_API_KEY_ID" \
            --issuer "$ASC_API_ISSUER_ID" \
            --team-id "$TEAM_ID" \
            --wait \
            --timeout 30m \
            --output-format json >"$NOTARIZE_LOG" 2>&1
        then
            SUBMIT_OK=1
        fi

        local STATUS
        STATUS=$(extract_submission_status "$NOTARIZE_LOG")
        if [[ "$SUBMIT_OK" == "1" && "$STATUS" == "Accepted" ]]; then
            ok "notarize accepted (attempt $attempt)"
            return 0
        fi

        local SUB_ID
        SUB_ID=$(extract_submission_id "$NOTARIZE_LOG")

        if [[ -n "$SUB_ID" ]]; then
            warn "submit attempt $attempt failed (status=${STATUS:-?}) — submission $SUB_ID exists, polling"
            local PR=0
            poll_submission_until_terminal "$SUB_ID" || PR=$?
            case "$PR" in
                0)
                    ok "notarize accepted (poll recovery on attempt $attempt)"
                    return 0
                    ;;
                1)
                    err "notarization terminally rejected — see developer log:"
                    xcrun notarytool log "$SUB_ID" \
                        --key "$ASC_API_KEY_PATH" \
                        --key-id "$ASC_API_KEY_ID" \
                        --issuer "$ASC_API_ISSUER_ID" \
                        "$LOGS_DIR/Ari-Direct-notarize-detail.json" >&2 || true
                    cat "$LOGS_DIR/Ari-Direct-notarize-detail.json" >&2 || true
                    return 1
                    ;;
                *)
                    warn "polling exhausted; re-submitting"
                    ;;
            esac
        else
            warn "submit attempt $attempt failed and no submission id was captured — upload likely aborted, re-submitting"
            tail -20 "$NOTARIZE_LOG" >&2
        fi

        if [[ $attempt -lt $MAX_ATTEMPTS ]]; then
            log "waiting 60s before next submit attempt"
            sleep 60
        fi
    done

    err "notarize failed after $MAX_ATTEMPTS attempts — see $NOTARIZE_LOG"
    tail -40 "$NOTARIZE_LOG" >&2
    return 1
}

if [[ "$SKIP_NOTARIZE" == "1" ]]; then
    warn "SKIP_NOTARIZE=1 — skipping notarize+staple (build is NOT publishable)"
else
    SUBMIT_ZIP="$BUILD_DIR/Ari-Direct-notarize.zip"
    log "creating zip for notarization submission…"
    rm -f "$SUBMIT_ZIP"
    # /usr/bin/ditto preserves extended attributes and resource forks — required
    # for codesign'd bundles to survive a round-trip through zip.
    ditto -c -k --keepParent --sequesterRsrc "$EXPORTED_APP" "$SUBMIT_ZIP"

    NOTARIZE_LOG="$LOGS_DIR/Ari-Direct-notarize.log"
    if ! notarize_with_retry "$SUBMIT_ZIP" "$NOTARIZE_LOG"; then
        exit 1
    fi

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

# Refresh the local DirectDistribution copies so there is always a verifiable
# stapled build on disk (see LOCAL_DIST_DIR above -- deliberately not in-tree).
log "refreshing local DirectDistribution copies"
mkdir -p "$LOCAL_DIST_DIR"
rm -rf "$LOCAL_APP_DEST"
ditto "$EXPORTED_APP" "$LOCAL_APP_DEST"
cp -f "$FINAL_ZIP" "$LOCAL_ZIP_DEST"
ok "local dist refreshed  ($LOCAL_DIST_DIR)"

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
