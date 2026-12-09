#!/bin/zsh
# Workspace-trust harness (rounds 13 and 14): hostile repositories + the real /usr/bin/git + marker files (see trust_main.swift).
# Optional $1: an earlier CodeSessionSandbox.swift (e.g. `git show 4cb7849:Ari/CodeSession/CodeSessionSandbox.swift > /tmp/old.swift`),
# compiled WITHOUT the round 14 API: the same exploit corpus must fail there. Optional $2: its flags (default -DROUND13_API; use -DROUND12_API for a29b50c).
# Throwaway folders (build dir, /Users/Shared/ari-trust-<pid>) are removed on every exit, including a crash or Ctrl-C.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-th.XXXXXX)
HP=""
cleanup() { [ -n "$HP" ] && kill "$HP" 2>/dev/null; [ -n "$HP" ] && rm -rf "/Users/Shared/ari-trust-$HP"; rm -rf "$OUT"; }
trap cleanup EXIT INT TERM
cp "${1:-Ari/CodeSession/CodeSessionSandbox.swift}" "$OUT/CodeSessionSandbox.swift"
cp scripts/harness/trust_main.swift "$OUT/main.swift"
FLAGS="-DROUND13_API -DROUND14_API -DROUND15_API"; [ -n "$1" ] && FLAGS="${2:--DROUND13_API}"
swiftc ${=SWIFTC_FLAGS:-$FLAGS} -o "$OUT/h" "$OUT/CodeSessionSandbox.swift" "$OUT/main.swift" 2>&1 | grep -E "error" | head -20
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h" & HP=$!
wait $HP; rc=$?
exit $rc
