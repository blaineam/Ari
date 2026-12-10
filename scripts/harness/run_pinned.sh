#!/bin/zsh
# Round 20: executes DNS pinning (PinnedDNS.swift): address classification, one-shot vetting, the HTTP/1.1 parser, the pinned client against a local
# server (redirects re-vetted, resolver consulted once), a real public HTTPS fetch (skipped offline), and the loopback CONNECT proxy.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-pn.XXXXXX); trap 'rm -rf "$OUT"' EXIT INT TERM
cp Ari/CodeSession/PinnedDNS.swift "$OUT/"; cp scripts/harness/pinned_main.swift "$OUT/main.swift"; cp scripts/harness/pinned_server.py "$OUT/server.py"
swiftc -warnings-as-errors -o "$OUT/h" "$OUT/PinnedDNS.swift" "$OUT/main.swift" 2>&1 | grep -E "error|warning" | head -20
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h" "$OUT/server.py"
