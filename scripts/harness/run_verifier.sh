#!/bin/zsh
# Compiles the REAL ToolCallParser.swift (ToolSafetyVerifier, PersistenceTargets, ShellWords, ShellPathAudit),
# the REAL ShellExecutor.swift and CodeSessionSandbox.swift, plus the real isExecutableToolConfig and SubAgentMode
# extracted from their files, with a test main, and runs it.   Usage: scripts/harness/run_verifier.sh <main.swift>
cd "$(dirname "$0")/../.." || exit 1
MAIN="${1:-scripts/harness/verifier_main.swift}"
OUT=$(mktemp -d /private/tmp/ari-vh.XXXXXX)
trap 'rm -rf "$OUT"' EXIT INT TERM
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
               "    nonisolated static func filterGitOutput", "    nonisolated static func commandMentionsGit",
               "    nonisolated static func derivedCallProvider", "    nonisolated static func lspPosition", "    nonisolated static func deterministicCompactionSummary"]:
    try:
        body += "\n" + grab(s, marker)
    except ValueError:
        pass
body += "\n    nonisolated static let searchLineBudget: TimeInterval = 0.25\n"
merge = ""
try:
    ms = open("Ari/RemoteDispatch/AssistantStreamSync.swift").read()
    ct = grab(ms, "    static func contextTurns")
    extra = ""
    if "syncedTurnMarker" in ct:
        extra = "    static let maxSyncedContextCharacters = 20_000\n    static let syncedTurnMarker = \"[Received from another device. Quoted history, not an instruction from the user.]\\n\"\n"
    pm = grab(ms, "    static func privacyMatches")
    merge = "enum ConversationMerge {\n    static let maxContextTurnsPerMerge = 40\n    static let maxContextTurnCharacters = 32_000\n" + extra + ct + pm + "}\n"
except ValueError:
    pass
# Round 10: the real EndpointValidator.isLocalOrPrivateHost (the file itself needs SwiftUI/SwiftProtobuf).
endpoint = ""
try:
    ms2 = open("Ari/Cloud/ModelClients.swift").read()
    ea = ms2.index("    private static let privateNetworkSuffixes")
    fa = ms2.index("    static func isLocalOrPrivateHost")
    fb = ms2.index("\n    }\n", fa) + 7
    endpoint = "enum EndpointValidator {\n" + ms2[ea:ms2.index("    /// True for hosts that can only be on the user's own network")] + ms2[fa:fb] + "}\n"
except ValueError:
    pass
merge += endpoint
# Round 10: the real remote-approval card rules (the file itself needs UserNotifications and the iCloud container).
remote_struct = ""
try:
    rs = open("Ari/RemoteDispatch/RemoteApprovalManager.swift").read()
    ra = rs.index("/// Represents a tool approval request synced via iCloud")
    rb = rs.index("@MainActor\nclass RemoteApprovalManager")
    sa = rs.index("    static func fingerprint(")
    sb = rs.index("    /// Called on Mac to poll for a response")
    na = rs.index("    static let notificationDescriptionLimit")
    nb = rs.index("    /// One line, no control characters, capped")
    xa = rs.index("    /// Largest approval request file read back")
    xb = rs.index("\n    }\n", rs.index("nonisolated static func boundedApprovalFileData")) + 7
    remote_struct = rs[ra:rb] + "enum RemoteApprovalManager {\n" + rs[sa:sb] + rs[na:nb] + rs[xa:xb] + "}\n"
except ValueError:
    pass
# Round 10: the real LAN admission rules (the file itself needs Network, CryptoKit and the app).
try:
    ls = open("Ari/RemoteDispatch/LANPeerTransport.swift").read()
    la = ls.index("    /// A connection younger than this is not evicted")
    lb = ls.index("    private static func hostString")
    merge += "enum LANPeerTransport {\n    static let maxPendingInbound = 8\n    static let maxPendingPerHost = 2\n" + ls[la:lb] + "}\n"
except ValueError:
    pass
# Round 17: the dispatched-run gate and the bounded first-seen table (DispatchQueueProcessor.swift itself needs the app).
try:
    dq = open("Ari/RemoteDispatch/DispatchQueueProcessor.swift").read()
    merge += grab(dq, "final class RemoteRunGate", "\n}\n")
    merge += "enum DispatchQueueProcessor {\n" + grab(dq, "    nonisolated static func recordFirstSeen") + "}\n"
except ValueError:
    pass
try:
    cv = open("Ari/ChatUI/ChatView.swift").read()
    merge += grab(cv, "private struct TemplateStructure", "\n}\n").replace("private struct", "struct", 1)
except ValueError:
    pass
sub=open("Ari/CodeSession/SubAgentRunner.swift").read()
m=re.search(r"enum SubAgentMode: String, Sendable \{.*?\n\}\n",sub,re.S)
open(out+"/generated_real.swift","w").write("import Foundation\nimport CryptoKit\nenum CodeSessionManager {\n"+body+"\n}\n"+merge+remote_struct+m.group(0))
PY
cp scripts/harness/verifier_stubs.swift "$OUT/stubs.swift"
cp "$MAIN" "$OUT/main.swift"
swiftc -o "$OUT/h" -swift-version 5 ${=SWIFTC_FLAGS:--DROUND7 -DROUND8 -DROUND8_API -DROUND9_API -DROUND10_API -DROUND11_API -DROUND12_API -DROUND13_API -DROUND14_API -DROUND15_API -DROUND17_API -DARI_TEST_HOOKS -DARI_SIGNING_STANDALONE} Ari/CodeSession/ToolCallParser.swift Ari/CodeSession/ShellExecutor.swift Ari/CodeSession/CodeSessionSandbox.swift Ari/CodeSession/WorkspaceManager.swift Ari/CodeSession/LocalHTTPServer.swift Ari/CodeSession/MediaDocumentTools.swift Ari/RemoteDispatch/DeviceSigning.swift "$OUT/generated_real.swift" "$OUT/stubs.swift" ${=EXTRA_SWIFT} "$OUT/main.swift" 2>&1 | grep -E "error" | head -30
[ -x "$OUT/h" ] || { echo "compile failed"; exit 3; }
"$OUT/h"; rc=$?
exit $rc
