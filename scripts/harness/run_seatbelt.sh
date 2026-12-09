#!/bin/zsh
# Compiles the real CodeSessionSandbox.swift with a harness main and runs it on the host.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-sbh.XXXXXX)
# Round 14: every throwaway (the build dir, the fake home under /Users/Shared and the workspace under /private/tmp, both named by the harness's pid) is
# removed on ANY exit, including a crash or Ctrl-C (a `defer` in the harness does not run on exit()); 76 leftover fake homes piled up before.
HP=""
cleanup() { [ -n "$HP" ] && kill "$HP" 2>/dev/null; [ -n "$HP" ] && rm -rf "/Users/Shared/ari-sb-fakehome-$HP" "/private/tmp/ari-seatbelt-ws-$HP"; rm -rf "$OUT"; }
trap cleanup EXIT INT TERM
# Optional $1: another copy of CodeSessionSandbox.swift (e.g. `git show <old>:Ari/CodeSession/CodeSessionSandbox.swift`) to show
# that the same checks fail on the earlier profile.
cp "${1:-Ari/CodeSession/CodeSessionSandbox.swift}" "$OUT/CodeSessionSandbox.swift"
cp scripts/harness/seatbelt_main.swift "$OUT/main.swift"
swiftc ${=SWIFTC_FLAGS:--DROUND10_API -DROUND11_API -DROUND12_API -DROUND13_API -DROUND14_API} -o "$OUT/h" "$OUT/CodeSessionSandbox.swift" "$OUT/main.swift" 2>&1 | grep -v "^$"
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h" & HP=$!
wait $HP; rc=$?
exit $rc
