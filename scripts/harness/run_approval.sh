#!/bin/zsh
# Round 20 approval harness: compiles ApprovalLedger.swift (the pure approve/trust decision) with CodeSessionSandbox.swift (WorkspaceTrust) and
# approval_main.swift, and runs it against real git repositories in a throwaway folder. Exit 0 only if every check passes.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-ah.XXXXXX)
trap 'rm -rf "$OUT"' EXIT INT TERM
cp Ari/CodeSession/ApprovalLedger.swift Ari/CodeSession/CodeSessionSandbox.swift "$OUT/"
cp scripts/harness/approval_main.swift "$OUT/main.swift"
swiftc -DROUND13_API -DROUND14_API -DROUND15_API -warnings-as-errors -o "$OUT/h" "$OUT/ApprovalLedger.swift" "$OUT/CodeSessionSandbox.swift" "$OUT/main.swift" 2>&1 | grep -E "error|warning" | head -20
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"
