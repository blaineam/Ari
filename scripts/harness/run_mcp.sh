#!/bin/zsh
# MCP harness (round 15): hostile tools/list text must not reach the system prompt raw; a failed Keychain read must not delete stored secrets.
# The pre-round-15 tree has no codeAgentPromptSection / keychainReader, so this does not compile there; the old behaviour is shown by the XCTests' source diff.
cd "$(dirname "$0")/../.." || exit 1
OUT=$(mktemp -d /private/tmp/ari-mcph.XXXXXX)
trap 'rm -rf "$OUT"' EXIT INT TERM
cp scripts/harness/mcp_main.swift "$OUT/main.swift"
swiftc -o "$OUT/h" Ari/MCP/MCPManager.swift Ari/MCP/MCPClient.swift Ari/MCP/MCPOAuth.swift Ari/KeychainManager.swift scripts/harness/mcp_stubs.swift "$OUT/main.swift" 2>&1 | grep -E "error" | head -20
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"
