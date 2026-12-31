#!/usr/bin/env bash
#
# One Ari suite (unit | ui | direct-build | mac-build) in the silent QA guest, for Soren. On the owner's Mac this hands
# itself to gate-in-guest, which syncs the repo to the guest and runs this same script there.
set -euo pipefail

if [[ -z "${GATE_IN_GUEST:-}" && -z "${GATE_LOCAL:-}" ]]; then
    [ -x "$HOME/.local/bin/gate-in-guest" ] || { echo "no gate-in-guest helper; not running simulators here"; exit 2; }
    exec "$HOME/.local/bin/gate-in-guest" "$0" "$@"
fi

SUITE="${1:?usage: guest-suite.sh unit|ui|direct-build|mac-build}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
free=$(df -g / | awk 'NR==2 {print $4}')
[ "$free" -ge 3 ] || { echo "FAIL: ${free} GB free on the guest system disk; not recording a run under 3 GB"; exit 1; }
B="${TMPDIR:-/tmp}/ari-gate"
[ -d /Volumes/QA/tmp ] && B=/Volumes/QA/tmp/ari-gate
mkdir -p "$B/tmp"
export TMPDIR="$B/tmp/"
cd "$ROOT"
TRUST="-skipMacroValidation -skipPackagePluginValidation"
LOG="$B/$SUITE.log"
RESULT="$B/$SUITE.xcresult"
rm -rf "$RESULT"
rc=0

case "$SUITE" in
direct-build|mac-build)
    if [ "$SUITE" = direct-build ]; then args="-scheme Ari-Direct -configuration Release-Direct ARCHS=arm64"; else args="-scheme Ari"; fi
    xcodebuild build -project Ari.xcodeproj $args -destination 'platform=macOS' $TRUST \
        -derivedDataPath "$B/dd-$SUITE" CODE_SIGNING_ALLOWED=NO > "$LOG" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then grep -E "error:|\*\* BUILD" "$LOG" | sort -u | head -30 | cut -c1-300; exit 1; fi
    echo "** BUILD SUCCEEDED **"
    exit 0 ;;
unit) only="-only-testing:AriTests -skip-testing:AriTests/CustomOpenAIEndpointLiveTests"; floor=74 ;;
ui)   only="-only-testing:AriUITests -skip-testing:AriUITests/AriUITestsLaunchTests"; floor=17 ;;
*) echo "unknown suite $SUITE"; exit 2 ;;
esac

SIM="$(xcrun simctl create "Ari gate $SUITE" "iPhone 17 Pro")"
trap 'xcrun simctl shutdown "$SIM" >/dev/null 2>&1; xcrun simctl delete "$SIM" >/dev/null 2>&1' EXIT
xcrun simctl bootstatus "$SIM" -b >/dev/null
xcodebuild test -project Ari.xcodeproj -scheme Ari -destination "platform=iOS Simulator,id=$SIM" $only \
    -parallel-testing-enabled NO $TRUST -collect-test-diagnostics never -enableCodeCoverage YES \
    -derivedDataPath "$B/dd" -resultBundlePath "$RESULT" CODE_SIGNING_ALLOWED=NO > "$LOG" 2>&1 || rc=$?

# Counts from the result bundle, and the same line-coverage floor the soren suite held (Ari's own targets).
xcrun xcresulttool get test-results summary --path "$RESULT" > "$B/$SUITE.summary.json"
xcrun xccov view --report --json "$RESULT" > "$B/$SUITE.cov.json"
python3 -I - "$B/$SUITE.summary.json" "$B/$SUITE.cov.json" "$floor" "$rc" <<'PY' || { grep -E "error:|^Test Case .*' failed|\*\* TEST|✘" "$LOG" | sort -u | head -40 | cut -c1-300; exit 1; }
import json, re, sys
summary, cov, floor, rc = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), float(sys.argv[3]), int(sys.argv[4])
passed, failed = summary.get("passedTests", 0), summary.get("failedTests", 0)
declined = summary.get("skippedTests", 0)
vendored = re.compile(r"/(Vendored?|ThirdParty|third[_-]party|Pods|Carthage|SourcePackages|\.build/checkouts)/", re.I)
tests = re.compile(r"Tests?(\.xctest)?$|UITests|\.xctest$|^(Swift|Cxx)|Tests?Support", re.I)
packages = re.compile(r"^(StableDiffusionKit|MLXDiffusionKit|CheckpointKit|MLXLLM|MLXVLM|MLXLMCommon)(\.(framework|dylib))?$")
covered = lines = 0
for t in cov.get("targets", []):
    if tests.search(t["name"]) or packages.search(t["name"]):
        continue
    out = [f for f in t.get("files", []) if vendored.search(f.get("path", ""))]
    covered += t["coveredLines"] - sum(f["coveredLines"] for f in out)
    lines += t["executableLines"] - sum(f["executableLines"] for f in out)
percent = round(covered / lines * 100, 1) if lines else 0.0
print(f"Executed {passed + failed} tests, with {failed} failures ({declined} declined to run); line coverage {percent}% (floor {floor}%)")
if rc or failed or not passed or percent < floor:
    sys.exit(1)
PY
rm -rf "$RESULT"
