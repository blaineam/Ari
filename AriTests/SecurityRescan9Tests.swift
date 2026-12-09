//
//  SecurityRescan9Tests.swift
//  AriTests
//
//  Regression tests for the ninth security round. Round 8's fixes broke legitimate use (a hard block on `$(date)`,
//  git in the Local Sandbox, build tools under the profile, cross-device context, LAN pairing) and left new gaps
//  (terminal keys, memory tools, `.git/commondir`, Shortcuts switching to a cloud model, language servers running
//  project code). Each test pairs the exploit input (still refused) with the legitimate one (still allowed).
//  The same corpus runs against the real sources in scripts/harness (run_verifier.sh, run_seatbelt.sh).
//

import XCTest
@testable import Ari

final class SecurityRescan9Tests: XCTestCase {

    // MARK: LAN pairing

    func testAdmitInboundEvictsOldestInsteadOfRefusingNewcomer() {
        let a = UUID(), b = UUID(), c = UUID()
        let waiting: [(id: UUID, host: String)] = [(a, "10.0.0.5"), (b, "10.0.0.5")]
        let r = LANPeerTransport.admitInbound(waiting: waiting, from: "10.0.0.5", maxTotal: 8, maxPerHost: 2)
        XCTAssertTrue(r.admit)
        XCTAssertEqual(r.evict, a, "a flood from one host evicts its own oldest connection")
        let other = LANPeerTransport.admitInbound(waiting: waiting, from: "10.0.0.9", maxTotal: 8, maxPerHost: 2)
        XCTAssertTrue(other.admit)
        XCTAssertNil(other.evict, "a different host is not affected by the first host's connections")
        _ = c
    }

    // MARK: Context of synced conversations

    func testContextTurnsCarryNewAnswersAndAreCapped() {
        let known = Message(content: "question", isCurrentUser: true)
        var answer = Message(content: "answer", isCurrentUser: false)
        answer.timestamp = known.timestamp.addingTimeInterval(1)
        let turns = ConversationMerge.contextTurns(forNewMessagesIn: [known, answer], knownLocally: [known.id], localHistory: [], localContent: [known.id: known.content])
        XCTAssertEqual(turns.map(\.content), ["question", ConversationMerge.syncedTurnMarker + "answer"])  // round 10: new answers are quoted
        XCTAssertTrue(ConversationMerge.contextTurns(forNewMessagesIn: [known, answer], knownLocally: [known.id, answer.id], localHistory: []).isEmpty)
        let flood = (0..<500).map { i -> Message in
            var m = Message(content: String(repeating: "x", count: 100_000), isCurrentUser: false)
            m.timestamp = Date(timeIntervalSince1970: Double(i)); return m
        }
        let capped = ConversationMerge.contextTurns(forNewMessagesIn: flood, knownLocally: [], localHistory: [])
        XCTAssertFalse(capped.isEmpty)
        XCTAssertLessThanOrEqual(capped.count, ConversationMerge.maxContextTurnsPerMerge)
        XCTAssertLessThanOrEqual(capped.reduce(0) { $0 + $1.content.count }, ConversationMerge.maxSyncedContextCharacters)  // round 10: per conversation, not per merge
    }

    // MARK: Search regexes and diff redaction

    func testRepeatedOverlappingAlternationIsCatastrophicButPlainAlternationIsNot() {
        XCTAssertTrue(CodeSessionManager.isCatastrophicRegex("(a|aa)+$"))
        XCTAssertFalse(CodeSessionManager.isCatastrophicRegex("foo|bar"))
        XCTAssertFalse(CodeSessionManager.isCatastrophicRegex("(foo|bar)+"))
    }

    func testFirstMatchWithinStopsRunawayMatch() {
        let re = try! NSRegularExpression(pattern: "(a|aa)+$")
        let start = Date()
        XCTAssertNil(CodeSessionManager.firstMatchWithin(re, String(repeating: "a", count: 60) + "!", seconds: 0.25))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let ok = try! NSRegularExpression(pattern: "foo|bar")
        XCTAssertEqual(CodeSessionManager.firstMatchWithin(ok, "xxbarxx", seconds: 0.25), true)
    }

    // MARK: Git in the Local Sandbox

    /// Round 13: renamed and rewritten. The round 9 test claimed "rm -rf of a vendored repository must stay possible" and passed on the substring
    /// `file-write-unlink`, which the deny rules also contain. What is true now: commondir/gitdir are protected, git internals cannot be unlinked, and
    /// the real behaviour (a vendored `.git` cannot be removed, its other files can) is exercised by `scripts/harness/run_seatbelt.sh`.
    func testProfileProtectsCommondirAndGitdirAndDeniesUnlinkOfGitInternals() {
        let profile = WorkspaceSeatbelt.profile(workspaceRoot: "/tmp/ari-ws")
        XCTAssertTrue(profile.contains("commondir"), ".git/commondir redirects the hooks and config lookup")
        XCTAssertTrue(profile.contains("gitdir"))
        XCTAssertTrue(profile.contains("(deny file-write-unlink"), "git internals can never be unlinked")
        XCTAssertFalse(profile.contains("(allow file-write-unlink"), "...and no allowance re-opens it")
    }

    #if os(macOS)  // the iOS ShellExecutor is an unavailable stub
    func testGitSandboxDenialHint() {
        XCTAssertTrue(ShellExecutor.isGitSandboxDenial(stderr: "fatal: could not write config file /w/.git/config: Operation not permitted", command: "git init"))
        XCTAssertFalse(ShellExecutor.isGitSandboxDenial(stderr: "ls: nothing: No such file", command: "ls nothing"))
    }
    #endif

    func testRefComponentValidation() {
        for good in ["main", "feature-x", "ari/agent/t1", "release-1.2"] {
            XCTAssertTrue(GitService.isPlainRefComponent(good), good)
        }
        for bad in ["", "-x", "a:b", "a..b", "a b", "a*", "x.lock", "/x", "x/", "a@{1}", "a\\b", "a^", "a~1"] {
            XCTAssertFalse(GitService.isPlainRefComponent(bad), bad)
        }
    }

    // MARK: Tool verdicts

    private func verdict(_ tool: String, _ params: [String: String] = [:], mode: CodeSessionAutoMode = .smart) -> ToolSafetyVerdict {
        ToolSafetyVerifier.evaluate(ToolCall(tool: tool, parameters: params), mode: mode, context: ToolSafetyContext(
            isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("..") && !$0.isEmpty },
            isSafeReadOnlyCommand: { _ in false },
            isWhitelistedBinary: { _ in false },
            isDangerousBinary: { _ in false },
            envProtection: true,
            openWebBrowsingEnabled: false
        ))
    }

    func testLanguageServerIsHeldForApprovalButReadsStayAutomatic() {
        XCTAssertFalse(verdict("lsp", ["operation": "diagnostics", "path": "a.swift"]).isAutoApprovable)
        XCTAssertFalse(verdict("lsp", ["operation": "diagnostics", "path": "a.swift"], mode: .off).isAutoApprovable)
        XCTAssertTrue(verdict("read_file", ["path": "a.swift"]).isAutoApprovable)
        XCTAssertTrue(verdict("git_status").isAutoApprovable)
    }

    func testMemoryWritesNeedApproval() {
        for tool in ["memory_add", "memory_update", "memory_delete"] {
            XCTAssertFalse(verdict(tool, ["content": "x", "id": "1"]).isAutoApprovable, tool)
        }
        XCTAssertTrue(verdict("memory_list").isAutoApprovable)
    }

    func testAppOpenIsAnAllowlistOfPassiveDocuments() {
        XCTAssertFalse(ToolSafetyVerifier.opensAsProgram("notes.md"))
        XCTAssertFalse(ToolSafetyVerifier.opensAsProgram("photo.png"))
        for exploit in ["x.terminal", "x.command", "x.app", "x.dmg", "x.workflow", "x.webloc", "x.jar", "x.unknownext"] {
            XCTAssertTrue(ToolSafetyVerifier.opensAsProgram(exploit), exploit)
        }
    }

    // MARK: Shortcuts

    func testShortcutsCannotSwitchToCloudModels() {
        XCTAssertNotNil(AriSettingsCatalog.shortcutRefusal(for: "UseSelectedModel", value: .boolean(true)))
        XCTAssertNotNil(AriSettingsCatalog.shortcutRefusal(for: "SelectedCloudProvider", value: .string(ModelProvider.openai.rawValue)))
        XCTAssertNil(AriSettingsCatalog.shortcutRefusal(for: "UseSelectedModel", value: .boolean(false)))
        XCTAssertNil(AriSettingsCatalog.shortcutRefusal(for: "SelectedCloudProvider", value: .string(ModelProvider.local.rawValue)))
    }

    // MARK: Luma look link

    func testLumaLookIsBounded() {
        let long = String(repeating: "a", count: AriURLRoute.maxLumaLookCharacters + 1)
        XCTAssertNil(AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=\(long)")!))
        let ok = AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=warm%20glow&intensity=70")!)
        XCTAssertEqual(ok?.look, "warm glow")
        XCTAssertEqual(ok?.intensity, 70)
        let clamped = AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=x&intensity=9999")!)
        XCTAssertEqual(clamped?.intensity, 100)
    }
}
