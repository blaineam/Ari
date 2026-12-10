#!/bin/zsh
# Round 20: executes DependencyCleaner (plan, card text, execute) against real folders and symlinks in a throwaway directory.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-ch.XXXXXX)
trap 'rm -rf "$OUT"' EXIT INT TERM
cp Ari/CodeSession/DependencyCleaner.swift "$OUT/"; cp scripts/harness/cleaner_main.swift "$OUT/main.swift"
swiftc -warnings-as-errors -o "$OUT/h" "$OUT/DependencyCleaner.swift" "$OUT/main.swift" 2>&1 | grep -E "error|warning" | head
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"
