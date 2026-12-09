#!/bin/zsh
# Compiles the real CodeSessionSandbox.swift with a harness main and runs it on the host.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-sbh.XXXXXX)
# Optional $1: another copy of CodeSessionSandbox.swift (e.g. `git show <old>:Ari/CodeSession/CodeSessionSandbox.swift`) to show
# that the same checks fail on the earlier profile.
cp "${1:-Ari/CodeSession/CodeSessionSandbox.swift}" "$OUT/CodeSessionSandbox.swift"
cp scripts/harness/seatbelt_main.swift "$OUT/main.swift"
swiftc ${=SWIFTC_FLAGS:--DROUND10_API -DROUND11_API -DROUND12_API -DROUND13_API} -o "$OUT/h" "$OUT/CodeSessionSandbox.swift" "$OUT/main.swift" 2>&1 | grep -v "^$"
[ -x "$OUT/h" ] || { echo "compile failed"; rm -rf "$OUT"; exit 3; }
"$OUT/h"; rc=$?
rm -rf "$OUT"; exit $rc
