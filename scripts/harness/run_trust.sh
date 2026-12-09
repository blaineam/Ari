#!/bin/zsh
# Round 13 workspace-trust harness: hostile repositories + the real /usr/bin/git + marker files (see trust_main.swift).
# Optional $1: an earlier CodeSessionSandbox.swift (e.g. `git show a29b50c:Ari/CodeSession/CodeSessionSandbox.swift > /tmp/old.swift`),
# compiled WITHOUT the round 13 API: the same exploit corpus must fail there.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-th.XXXXXX)
cp "${1:-Ari/CodeSession/CodeSessionSandbox.swift}" "$OUT/CodeSessionSandbox.swift"
cp scripts/harness/trust_main.swift "$OUT/main.swift"
FLAGS="-DROUND13_API"; [ -n "$1" ] && FLAGS="-DROUND12_API"
swiftc ${=SWIFTC_FLAGS:-$FLAGS} -o "$OUT/h" "$OUT/CodeSessionSandbox.swift" "$OUT/main.swift" 2>&1 | grep -E "error" | head -20
[ -x "$OUT/h" ] || { echo "compile failed"; rm -rf "$OUT"; exit 3; }
"$OUT/h"; rc=$?
rm -rf "$OUT"; exit $rc
