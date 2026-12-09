#!/bin/zsh
# Compiles the REAL ToolCallParser.swift (ToolSafetyVerifier, PersistenceTargets, ShellWords, ShellPathAudit),
# the REAL ShellExecutor.swift and CodeSessionSandbox.swift, plus the real isExecutableToolConfig and SubAgentMode
# extracted from their files, with a test main, and runs it.   Usage: scripts/harness/run_verifier.sh <main.swift>
cd "$(dirname "$0")/../.." || exit 1
MAIN="${1:-scripts/harness/verifier_main.swift}"
OUT=$(mktemp -d /private/tmp/ari-vh.XXXXXX)
python3 -I - "$OUT" <<'PY'
import re,sys
out=sys.argv[1]
s=open("Ari/CodeSession/CodeSessionManager.swift").read()
a=s.index("    nonisolated static func isExecutableToolConfig")
# end of function: next "\n    }\n" at 4-space indent
b=s.index("\n    }\n",a)+7
body=s[a:b]
pa=s.index("    nonisolated static func parseBrowserBatch")
pb=s.index("\n    }\n",pa)+7
body+="\n"+s[pa:pb]
# Round 8: the "Always allow" / remote whitelist rules (absent in the earlier tree this script can be pointed at).
try:
    ia=s.index("    nonisolated static func isArbitraryExecutionBinary")
    ib=s.index("    /// Reject ALL pending tool calls")
    body+="\n"+s[ia:ib]
except ValueError:
    pass
# Round 9: search_files regex guards and the git output redaction, extracted the same way.
def grab(src, marker, tail="\n    }\n"):
    a = src.index(marker)
    return src[a:src.index(tail, a) + len(tail)]
for marker in ["    nonisolated static func hasRepeatedOverlappingAlternation", "    nonisolated static func isCatastrophicRegex",
               "    nonisolated static func firstMatchWithin", "    nonisolated static func diffHeaderNamesCredentialFile",
               "    nonisolated static func filterGitOutput", "    nonisolated static func commandMentionsGit"]:
    try:
        body += "\n" + grab(s, marker)
    except ValueError:
        pass
body += "\n    nonisolated static let searchLineBudget: TimeInterval = 0.25\n"
merge = ""
try:
    ms = open("Ari/RemoteDispatch/AssistantStreamSync.swift").read()
    merge = "enum ConversationMerge {\n    static let maxContextTurnsPerMerge = 40\n    static let maxContextTurnCharacters = 32_000\n" + grab(ms, "    static func contextTurns") + "}\n"
except ValueError:
    pass
sub=open("Ari/CodeSession/SubAgentRunner.swift").read()
m=re.search(r"enum SubAgentMode: String, Sendable \{.*?\n\}\n",sub,re.S)
open(out+"/generated_real.swift","w").write("import Foundation\nenum CodeSessionManager {\n"+body+"\n}\n"+merge+m.group(0))
PY
cp scripts/harness/verifier_stubs.swift "$OUT/stubs.swift"
cp "$MAIN" "$OUT/main.swift"
swiftc -o "$OUT/h" -swift-version 5 ${=SWIFTC_FLAGS} Ari/CodeSession/ToolCallParser.swift Ari/CodeSession/ShellExecutor.swift Ari/CodeSession/CodeSessionSandbox.swift Ari/CodeSession/WorkspaceManager.swift Ari/CodeSession/LocalHTTPServer.swift Ari/CodeSession/MediaDocumentTools.swift "$OUT/generated_real.swift" "$OUT/stubs.swift" "$OUT/main.swift" 2>&1 | grep -E "error" | head -30
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"; rc=$?
rm -rf "$OUT"; exit $rc
