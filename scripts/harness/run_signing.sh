#!/bin/zsh
# Round 20: executes DeviceSigning + QueuedPrompt signing (HMAC per device, master in a store) against tampered and round-tripped queue files.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-sg.XXXXXX); trap 'rm -rf "$OUT"' EXIT INT TERM
cp Ari/RemoteDispatch/DeviceSigning.swift Ari/RemoteDispatch/QueuedPrompt.swift "$OUT/"; cp scripts/harness/signing_main.swift "$OUT/main.swift"
swiftc -DARI_SIGNING_STANDALONE -warnings-as-errors -o "$OUT/h" "$OUT/DeviceSigning.swift" "$OUT/QueuedPrompt.swift" "$OUT/main.swift" 2>&1 | grep -E "error|warning" | head
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"
