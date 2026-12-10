//
//  SecurityRescan12Tests.swift
//  AriTests
//
//  Regression tests for the twelfth security round. Each pairs the exploit input (refused) with the legitimate input (still works).
//  The same corpus runs against the real sources in scripts/harness (run_verifier.sh, run_seatbelt.sh), where it fails on c74b4b5.
//

import XCTest
@testable import Ari

@MainActor
final class SecurityRescan12Tests: XCTestCase {

    private func context(untrusted: String? = nil) -> ToolSafetyContext {
        var c = ToolSafetyContext(isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("..") && !$0.isEmpty },
                                  isSafeReadOnlyCommand: { _ in true }, isWhitelistedBinary: { _ in false }, isDangerousBinary: { _ in false },
                                  envProtection: true, openWebBrowsingEnabled: false)
        c.gitStateUntrusted = untrusted
        return c
    }

    // MARK: Endpoint hosts: an IPv6 zone id exists only on an IPv6 literal

    func testPercentInANameIsNotAZoneId() {
        for h in ["nas%.attacker.com", "10.0.0.1%.evil.com", "localhost%.evil.com", "mac-studio%x.example.org", "192.168.1.5%.evil.com", "nas%",
                  "fe80::1%", "fe80::1%en0/../x", "fe80::1%a b"] {
            XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost(h), h)
        }
        for h in ["fe80::1%en0", "[fe80::1%en0]", "fe80::1%25en0", "nas", "nas.local", "192.168.1.5"] {
            XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost(h), h)
        }
        XCTAssertNil(EndpointValidator.validateLocalServiceURL("http://nas%25.attacker.com/v1"))
        XCTAssertNotNil(EndpointValidator.validateLocalServiceURL("http://nas.local:11434/v1"))
        XCTAssertFalse(SelfHostMatcher.isLoopback("localhost%.evil.com"))
        XCTAssertTrue(SelfHostMatcher.isLoopback("::1%lo0"))
    }

    // MARK: One git hold, decided on the words the shell runs

    func testGitIsRecognisedThroughQuotingWrappersAndExpansions() {
        let c = context(untrusted: "x/.git: a new git repository appeared")
        for cmd in ["'git' log", "g\"\"it status", "\\git status", "env X=1 git diff", "xcrun git status", "command git log", "sudo -u nobody git status",
                    "/usr/bin/git status", "GIT status", "x=1 git diff", "(git status)", "echo hi; git status", "$G status", "sh -c 'git status'",
                    "find . -exec git status \\;", "echo $(git status)"] {
            let call = ToolCall(tool: "run_command", parameters: ["command": cmd])
            XCTAssertTrue(ToolSafetyVerifier.isGitCall(call), cmd)
            for mode in CodeSessionAutoMode.allCases {
                if case .needsApproval = ToolSafetyVerifier.evaluate(call, mode: mode, context: c) {} else { XCTFail("\(mode) \(cmd)") }
            }
        }
        for cmd in ["echo git", "ls .github", "cat gitignore.txt", "grep git README.md", "swift build", "echo digit"] {
            XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "run_command", parameters: ["command": cmd]), context: c), cmd)
        }
    }

    func testOnlyAGitInvocationCanAcknowledge() {
        for cmd in ["echo git", "ls git", "grep git f", "echo 'git status'", "find . -name git"] {
            XCTAssertFalse(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "run_command", parameters: ["command": cmd])), cmd)
        }
        for cmd in ["git status", "env X=1 git diff", "xcrun git log", "'git' log"] {
            XCTAssertTrue(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "run_command", parameters: ["command": cmd])), cmd)
        }
        XCTAssertTrue(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "git_status", parameters: [:])))
    }

    func testAcknowledgementIsScopedToTheReportTheCardShowed() {
        let root = "/private/tmp/ari-r12-ack-\(UUID().uuidString.prefix(6))", other = "/private/tmp/ari-r12-ack2-\(UUID().uuidString.prefix(6))"
        GitIntegrity.markUntrusted(root: root, reason: "a")
        GitIntegrity.markUntrusted(root: other, reason: "b")
        let shown = GitIntegrity.untrustedGenerations(roots: [root])
        GitIntegrity.markUntrusted(root: root, reason: "a newer finding")
        GitIntegrity.acknowledge(generations: shown)
        XCTAssertEqual(GitIntegrity.untrustedReason(roots: [root]), "a newer finding", "a card for an older report cannot clear a newer one")
        XCTAssertEqual(GitIntegrity.untrustedReason(roots: [other]), "b", "another folder's report stays")
        GitIntegrity.acknowledge(generations: GitIntegrity.untrustedGenerations(roots: [root]))
        XCTAssertNil(GitIntegrity.untrustedReason(roots: [root]))
        GitIntegrity.acknowledge(roots: [other])
    }

    func testReadOnlyGitAfterCdIsNotAutoApproved() {
        let c = context()
        for cmd in ["cd a/b/evil && git diff", "cd sub && git status", "pushd x && git log"] {
            XCTAssertFalse(ToolSafetyVerifier.isReadOnlyShellCommand(cmd, context: c), cmd)
        }
        XCTAssertTrue(ToolSafetyVerifier.isReadOnlyShellCommand("git status", context: c))
    }

    // MARK: The default Off mode: toggles no longer skip the hold; executor refuses an approval from before the report

    func testOffModeTogglesAndTheExecutorHonourTheGitHold() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ari-r12-hold-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let m = CodeSessionManager.shared
        let saved = m.saveCurrentState()
        defer { m.restoreState(saved); GitIntegrity.acknowledge(roots: [WorkspaceSeatbelt.realPath(workspace.path)]) }
        m.restoreState(CodeSessionManager.CodeSessionState(
            isActive: true, workspaceURLs: [workspace], activeConversationID: nil, workspaceManagers: [workspace: WorkspaceManager(url: workspace)],
            shellExecutors: [:], workspaceBookmarks: [:], pendingToolCalls: [], executedResults: []))
        m.autoMode = .off
        m.autoApproveReads = true
        m.autoApproveReadCommands = true
        func line(_ tool: String, _ params: [String: String] = [:]) -> String {
            var obj = params; obj["tool"] = tool
            return String(data: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), encoding: .utf8)!
        }
        // trusted: the toggles auto-approve git_status and a read-only git command
        _ = m.parseAndQueueToolCalls(from: line("git_status"))
        XCTAssertEqual(m.pendingToolCalls.last?.status, .approved, "control: trusted workspace keeps the toggle behaviour")
        GitIntegrity.markUntrusted(root: WorkspaceSeatbelt.realPath(workspace.path), reason: "evil: a new git repository appeared")
        _ = m.parseAndQueueToolCalls(from: line("git_status"))
        XCTAssertEqual(m.pendingToolCalls.last?.status, .pending, "Off-mode toggle must not approve git_status while the git state is untrusted")
        #if os(macOS)  // run_command does not exist on iOS (ShellExecutor is an unavailable stub there)
        _ = m.parseAndQueueToolCalls(from: line("run_command", ["command": "'git' status"]))
        XCTAssertEqual(m.pendingToolCalls.last?.status, .pending)
        _ = m.parseAndQueueToolCalls(from: line("run_command", ["command": "echo git"]))
        // approving a card for `echo git` does not acknowledge
        if let c = m.pendingToolCalls.last { m.approveToolCall(c) }
        #endif
        XCTAssertNotNil(GitIntegrity.untrustedReason(roots: [WorkspaceSeatbelt.realPath(workspace.path)]), "a command that only mentions git cannot acknowledge")
        // a remote / bulk approval runs the call once and leaves the hold
        _ = m.parseAndQueueToolCalls(from: line("git_status"))
        m.approveAllPendingCalls()
        XCTAssertNotNil(GitIntegrity.untrustedReason(roots: [WorkspaceSeatbelt.realPath(workspace.path)]), "bulk or remote approval never acknowledges")
        // the person approves the git card in the app: acknowledged
        _ = m.parseAndQueueToolCalls(from: line("git_status"))
        if let c = m.pendingToolCalls.last { m.approveToolCall(c) }
        XCTAssertNil(GitIntegrity.untrustedReason(roots: [WorkspaceSeatbelt.realPath(workspace.path)]))
    }

    // MARK: Git config is read like git reads it

    func testHeaderLineKeysContinuationsAndQuotesAreProgramLaunches() {
        for evil in ["[core] fsmonitor = /tmp/x\n", "[alias] st = !sh -c x\n", "[diff \"x\"] textconv = /tmp/x\n", "[filter \"x\"] smudge = /tmp/x\n",
                     "[core]\n\tfsmonitor = \\\n\t/tmp/x\n", "[core]\n\tfsmonitor = \"/tmp/x\"\n", "[core]\n\tFSMonitor=/tmp/x # c\n", "[core\n", "[remote.o] uploadpack = /tmp/x\n"] {
            XCTAssertTrue(GitIntegrity.configRunsPrograms(evil), evil)
        }
        for fine in ["[core]\n\tbare = false\n\tfsmonitor = false\n", "[core] fsmonitor = false\n", "[user]\n\tname = \"A B\"\n; comment\n# comment\n",
                     "[remote \"origin\"]\n\turl = https://example.com/a.git\n", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n"] {
            XCTAssertFalse(GitIntegrity.configRunsPrograms(fine), fine)
        }
    }

    func testConfigReadsAreBounded() throws {
        let fm = FileManager.default
        let g = WorkspaceSeatbelt.realPath(NSTemporaryDirectory()) + "/ari-r12-cfg-\(UUID().uuidString.prefix(8))"
        try fm.createDirectory(atPath: g + "/r/.git", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: g) }
        try String(repeating: "# padding line to make this file big\n", count: 20_000).write(toFile: g + "/r/.git/config", atomically: true, encoding: .utf8)
        XCTAssertTrue(GitIntegrity.discoveredConfigRunsPrograms(directory: g + "/r", root: g + "/r"), "a file over the size cap counts as running programs")
        var incl = "[core]\n\tbare = false\n"
        for i in 0..<40 {
            incl += "[include]\n\tpath = i\(i).cfg\n"
            try "[user]\n\tname = x\n".write(toFile: g + "/r/.git/i\(i).cfg", atomically: true, encoding: .utf8)
        }
        try incl.write(toFile: g + "/r/.git/config", atomically: true, encoding: .utf8)
        XCTAssertTrue(GitIntegrity.discoveredConfigRunsPrograms(directory: g + "/r", root: g + "/r"), "forty includes exceed the fan-out cap")
        try "[core]\n\tbare = false\n[include]\n\tpath = i0.cfg\n".write(toFile: g + "/r/.git/config", atomically: true, encoding: .utf8)
        XCTAssertFalse(GitIntegrity.discoveredConfigRunsPrograms(directory: g + "/r", root: g + "/r"))
    }

    // MARK: A bare clone whose config or hook was edited is a finding

    func testEditedBareCloneIsReported() throws {
        let fm = FileManager.default
        let g = WorkspaceSeatbelt.realPath(NSTemporaryDirectory()) + "/ari-r12-bare-\(UUID().uuidString.prefix(8))"
        defer { try? fm.removeItem(atPath: g) }
        for d in ["objects", "refs", "hooks"] { try fm.createDirectory(atPath: g + "/.build/repositories/Foo-abc/" + d, withIntermediateDirectories: true) }
        try "ref: refs/heads/main\n".write(toFile: g + "/.build/repositories/Foo-abc/HEAD", atomically: true, encoding: .utf8)
        try "[core]\n\tbare = true\n".write(toFile: g + "/.build/repositories/Foo-abc/config", atomically: true, encoding: .utf8)
        let before = GitIntegrity.snapshot(root: g)
        XCTAssertTrue(GitIntegrity.scan(root: g, before: before, since: Date()).isEmpty)
        try "[core]\n\tbare = true\n[remote \"o\"]\n\tuploadpack = /tmp/x\n".write(toFile: g + "/.build/repositories/Foo-abc/config", atomically: true, encoding: .utf8)
        XCTAssertTrue(GitIntegrity.scan(root: g, before: before, since: Date().addingTimeInterval(-5)).contains { $0.reason.contains("bare repository changed") })
    }

    // MARK: Profile: no git-internals unlink allowance, SwiftPM's shared cache is not writable

    func testProfileHasNoDependencyUnlinkAllowanceAndSwiftPMCacheIsReadOnly() {
        let caches = "/Users/Shared/ari-r12-caches"
        let p = WorkspaceSeatbelt.profile(workspaceRoot: "/private/tmp/ari-r12-ws", cachesDirectory: caches)
        XCTAssertFalse(p.contains("(allow file-write-unlink"), "no unlink allowance for node_modules/Pods/.build any more")
        XCTAssertFalse(WorkspaceSeatbelt.cachesAllow.contains("org.swift.swiftpm"))
        XCTAssertTrue(WorkspaceSeatbelt.cachesReadOnly.contains("org.swift.swiftpm"))
        XCTAssertTrue(WorkspaceSeatbelt.buildCompatPrelude.contains("--cache-path"))
    }

    // MARK: Dispatch reaper and the completion key

    func testALongBatchIsNotReapedWhileItKeepsWriting() {
        var p = QueuedPrompt(prompt: "x")
        p.status = .processing
        let start = Date(timeIntervalSince1970: 10_000)
        p.startedAt = start
        let late = start.addingTimeInterval(DispatchQueueProcessor.inFlightPromptTimeout * 3)
        XCTAssertTrue(DispatchQueueProcessor.isStaleInFlight(p, now: late))
        p.lastActivityAt = late.addingTimeInterval(-30)
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: late))
    }

    // MARK: ZIP total expansion, MCP tool-call timeout

    #if os(macOS)  // MCPClient's stdio transport is macOS-only
    func testMCPToolCallsGetALongerTimeoutThanListing() {
        let call = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}"#.utf8)
        let list = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        XCTAssertEqual(MCPClient.stdioTimeout(forBody: call), MCPClient.stdioToolCallTimeout)
        XCTAssertEqual(MCPClient.stdioTimeout(forBody: list), MCPClient.stdioRequestTimeout)
        XCTAssertGreaterThan(MCPClient.stdioToolCallTimeout, MCPClient.stdioRequestTimeout)
    }
    #endif
}
