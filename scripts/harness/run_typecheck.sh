#!/bin/zsh
# Round 15: files nothing else here compiles, typechecked standalone with one-line stubs for what they reference (round 14 pasted a second
# CKContainerBackend into CloudKitSignalService.swift and every other check still passed, because none of them compiled that file).
# Also parses every Swift file changed since a base (default: the last 40 commits) so a syntax slip cannot ride in.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-tc.XXXXXX)
trap 'rm -rf "$OUT"' EXIT INT TERM
rc=0
echo 'enum DeviceIdentification { static var deviceID: String { "x" } }' > "$OUT/stub.swift"
if swiftc -typecheck Ari/RemoteDispatch/CloudKitSignalService.swift "$OUT/stub.swift" 2>&1 | grep -E "error"; then echo "FAIL CloudKitSignalService.swift"; rc=1; else echo "PASS CloudKitSignalService.swift typechecks"; fi
n=$(grep -c "struct CKContainerBackend" Ari/RemoteDispatch/CloudKitSignalService.swift)
[ "$n" = 1 ] && echo "PASS exactly one CKContainerBackend" || { echo "FAIL $n CKContainerBackend declarations"; rc=1; }
bad=0
for f in $(git diff --name-only HEAD~${1:-40} -- '*.swift' 2>/dev/null); do
  [ -f "$f" ] || continue
  swiftc -parse "$f" >/dev/null 2>&1 || { echo "FAIL parse $f"; bad=1; }
done
[ $bad = 0 ] && echo "PASS every changed Swift file parses" || rc=1
exit $rc
