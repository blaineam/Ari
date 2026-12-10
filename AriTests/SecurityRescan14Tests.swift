//
//  SecurityRescan14Tests.swift
//  AriTests
//
//  Regression tests for the fourteenth security round: unattended git is PINNED (git-dir, work-tree, submodules off), a folder that merely looks
//  like a git directory or holds a symlinked git file is never trusted, the lfs filter exemption is exact, terminal tabs follow the trust hold, a bulk
//  approval never trusts, and the ninth review's other findings. Each pairs the exploit input (refused) with the legitimate input (still works).
//  The same corpus runs against the real sources and the real /usr/bin/git in scripts/harness (run_trust.sh, run_verifier.sh), where it fails on 4cb7849.
//

import XCTest
@testable import Ari

@MainActor
final class SecurityRescan14Tests: XCTestCase {

    override func setUp() {
        super.setUp()
        WorkspaceTrust.usesMemoryStore = true
    }

    private func tempDir(_ name: String) -> String {
        let p = WorkspaceSeatbelt.realPath(NSTemporaryDirectory()) + "/\(name)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }
    private func write(_ path: String, _ text: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }
    private func trust(_ root: String) { WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root])) }
    private func context(trustUntrusted: String? = nil) -> ToolSafetyContext {
        var c = ToolSafetyContext(isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("..") && !$0.isEmpty },
                                  isSafeReadOnlyCommand: { _ in true }, isWhitelistedBinary: { _ in false }, isDangerousBinary: { _ in false },
                                  envProtection: true, openWebBrowsingEnabled: false)
        c.gitTrustUntrusted = trustUntrusted
        return c
    }
    /// A folder laid out like a git directory (HEAD, objects/, refs/, config) with no `.git`.
    private func makeLookalike(_ dir: String) {
        write(dir + "/HEAD", "ref: refs/heads/main\n")
        write(dir + "/config", "[core]\n\tbare = false\n\tworktree = .\n")
        try? FileManager.default.createDirectory(atPath: dir + "/objects", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: dir + "/refs", withIntermediateDirectories: true)
    }

    // MARK: Pinning

    func testAFolderThatLooksLikeAGitDirectoryIsNotTrustedAndHasNoUnattendedGit() {
        let root = tempDir("ari-r14-lookalike")
        defer { try? FileManager.default.removeItem(atPath: root) }
        makeLookalike(root)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "round 13 called this 'no repository' and trusted it")
        XCTAssertEqual(WorkspaceTrust.pin(root: root), .none)
        trust(root)
        XCTAssertFalse(WorkspaceTrust.mayRunGitUnattended(root: root), "there is no .git to pin, whatever a card said")
        XCTAssertNotNil(WorkspaceTrust.unattendedUnavailableReason(root: root))
    }

    func testALookalikeInAParentFolderMakesTheWorkspaceUntrusted() {
        let parent = tempDir("ari-r14-parent")
        defer { try? FileManager.default.removeItem(atPath: parent) }
        makeLookalike(parent)
        let ws = parent + "/work"
        try? FileManager.default.createDirectory(atPath: ws, withIntermediateDirectories: true)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: ws))
        XCTAssertFalse(WorkspaceTrust.mayRunGitUnattended(root: ws))
    }

    func testControlAFolderWithNoRepositoryStillHasNothingToAsk() {
        let root = tempDir("ari-r14-norepo")
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        XCTAssertEqual(WorkspaceTrust.pin(root: root), .none)
        XCTAssertNotNil(WorkspaceTrust.unattendedUnavailableReason(root: root))
    }

    func testPinResolvesFoldersAndGitfilesAndRefusesSymlinksAndOtherEntries() throws {
        let fm = FileManager.default
        let a = tempDir("ari-r14-pin-a"), b = tempDir("ari-r14-pin-b"), c = tempDir("ari-r14-pin-c"), target = tempDir("ari-r14-pin-t")
        defer { for d in [a, b, c, target] { try? fm.removeItem(atPath: d) } }
        try fm.createDirectory(atPath: a + "/.git", withIntermediateDirectories: true)
        XCTAssertEqual(WorkspaceTrust.pin(root: a), .gitDirectory(a + "/.git"))
        try fm.createDirectory(atPath: target + "/.git", withIntermediateDirectories: true)
        write(b + "/.git", "gitdir: " + target + "/.git" + String(repeating: "\n", count: 6000))
        XCTAssertEqual(WorkspaceTrust.pin(root: b), .gitDirectory(target + "/.git"), "git accepts the padding; so does the pin")
        try fm.createSymbolicLink(atPath: c + "/.git", withDestinationPath: target + "/.git")
        XCTAssertEqual(WorkspaceTrust.pin(root: c), .unvouchable, "a symlinked .git cannot be vouched for")
        try fm.removeItem(atPath: c + "/.git")
        write(c + "/.git", "not a gitfile")
        XCTAssertEqual(WorkspaceTrust.pin(root: c), .unvouchable)
    }

    #if os(macOS)
    func testTheUnattendedInvocationNamesTheGitDirectoryAndSwitchesSubmodulesOff() {
        let args = UnattendedGit.arguments(gitDirectory: "/g/.git", root: "/g", ["diff", "--no-color", "HEAD"])
        XCTAssertEqual(Array(args.prefix(2)), ["--git-dir=/g/.git", "--work-tree=/g"])
        for needle in ["diff.ignoreSubmodules=all", "status.submoduleSummary=false", "submodule.recurse=false", "core.attributesFile=/dev/null", "--ignore-submodules=all"] {
            XCTAssertTrue(args.contains(needle), needle)
        }
        let status = UnattendedGit.arguments(gitDirectory: "/g/.git", root: "/g", ["status", "--porcelain"])
        XCTAssertTrue(status.contains("--ignore-submodules=all"))
        let env = UnattendedGit.environment(from: ["GIT_DIR": "/x", "GIT_WORK_TREE": "/y", "GIT_DISCOVERY_ACROSS_FILESYSTEM": "1", "PATH": "/usr/bin"], root: "/a/b/c")
        XCTAssertEqual(env["GIT_CEILING_DIRECTORIES"], "/a/b")
        XCTAssertNil(env["GIT_DIR"]); XCTAssertNil(env["GIT_WORK_TREE"]); XCTAssertNil(env["GIT_DISCOVERY_ACROSS_FILESYSTEM"])
    }

    func testARepositoryOnlyInAParentIsNotUsedUnattended() throws {
        let outer = tempDir("ari-r14-outer")
        defer { try? FileManager.default.removeItem(atPath: outer) }
        try FileManager.default.createDirectory(atPath: outer + "/.git", withIntermediateDirectories: true)
        let ws = outer + "/pkg"
        try FileManager.default.createDirectory(atPath: ws, withIntermediateDirectories: true)
        trust(ws)
        XCTAssertNil(UnattendedGit.run(["rev-parse", "HEAD"], in: URL(fileURLWithPath: ws)))
    }
    #endif

    // MARK: Symlinks

    func testASymlinkedGitFileCannotBeTrusted() throws {
        let fm = FileManager.default
        let cases: [(String, (String) throws -> Void)] = [
            ("config", { r in self.write(r + "/cfg", "[core]\n"); try fm.createSymbolicLink(atPath: r + "/.git/config", withDestinationPath: "../cfg") }),
            ("info/attributes", { r in self.write(r + "/attrs", "# x\n"); try fm.createDirectory(atPath: r + "/.git/info", withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: r + "/.git/info/attributes", withDestinationPath: "../../attrs") }),
            ("hooks folder", { r in try fm.createDirectory(atPath: r + "/real-hooks", withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: r + "/.git/hooks", withDestinationPath: "../real-hooks") }),
            ("include target", { r in self.write(r + "/real.cfg", "[user]\n\tname = x\n"); try fm.createSymbolicLink(atPath: r + "/inc.cfg", withDestinationPath: "real.cfg")
                self.write(r + "/.git/config", "[include]\n\tpath = ../inc.cfg\n") }),
        ]
        for (name, setup) in cases {
            let root = tempDir("ari-r14-link")
            defer { try? fm.removeItem(atPath: root) }
            write(root + "/.git/config", "[core]\n")
            if name != "config" { try? fm.removeItem(atPath: root + "/.git/config"); write(root + "/.git/config", "[core]\n") }
            if name == "config" { try fm.removeItem(atPath: root + "/.git/config") }
            try setup(root)
            XCTAssertEqual(WorkspaceTrust.fingerprint(root: root), "unvouchable", name)
            trust(root)
            XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "a symlinked \(name) is never trusted")
            XCTAssertFalse(WorkspaceTrust.canBeTrusted(root: root), name)
            XCTAssertFalse(WorkspaceTrust.mayRunGitUnattended(root: root), name)
        }
        // Control: ordinary files.
        let ok = tempDir("ari-r14-nolink")
        defer { try? fm.removeItem(atPath: ok) }
        write(ok + "/.git/config", "[core]\n\tbare = false\n")
        trust(ok)
        XCTAssertTrue(WorkspaceTrust.isTrusted(root: ok))
        XCTAssertTrue(WorkspaceTrust.mayRunGitUnattended(root: ok))
        // The parser's own reader refuses a symlinked config too.
        let linkRoot = tempDir("ari-r14-linkcfg")
        defer { try? fm.removeItem(atPath: linkRoot) }
        write(linkRoot + "/real", "[core]\n")
        try fm.createSymbolicLink(atPath: linkRoot + "/config", withDestinationPath: "real")
        XCTAssertTrue(GitIntegrity.configFileRunsPrograms(linkRoot + "/config"))
    }

    // MARK: Filters

    func testTheLfsFilterExemptionIsExact() {
        let lfs = "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n\tprocess = git-lfs filter-process\n\trequired = true\n"
        XCTAssertFalse(GitIntegrity.configRunsPrograms(lfs))
        for bad in ["git-lfs clean %f; touch /tmp/x", "git-lfs clean %f && evil", "git-lfs clean -- %f | evil", "git-lfs clean $(evil)", "git-lfs clean `evil`",
                    "git-lfsx clean %f", "git-lfs-evil clean %f", "git-lfs smudge -- %f > /tmp/x"] {
            XCTAssertTrue(GitIntegrity.configRunsPrograms("[filter \"lfs\"]\n\tclean = \"\(bad)\"\n"), bad)
        }
        XCTAssertTrue(GitIntegrity.configRunsPrograms("[filter \"x\"]\n\tclean = git-lfs clean -- %f\n"), "only the filter named lfs")
    }

    // MARK: Costs

    func testAnIncludeFanOutIsParsedOnceAndStaysWithinTheBudget() {
        let root = tempDir("ari-r14-fanout")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let pad = String(repeating: "# padding padding padding padding padding\n", count: 5000)
        for (n, next) in [("f1", "f2"), ("f2", "f3")] { write(root + "/\(n).cfg", pad + String(repeating: "[include]\n\tpath = \(next).cfg\n", count: 32)) }
        write(root + "/f3.cfg", "[user]\n\tname = x\n")
        write(root + "/.git/config", String(repeating: "[include]\n\tpath = ../f1.cfg\n", count: 32))
        let t0 = Date()
        _ = WorkspaceTrust.fingerprint(root: root)
        _ = WorkspaceTrust.state(root: root)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 3, "round 13 spent seconds per call here")
    }

    func testTheSnapshotPathDoesNotDependOnTheSubfolderWalk() throws {
        let root = tempDir("ari-r14-big")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[core]\n")
        for i in 0..<(WorkspaceTrust.maxSubfolders + 1) { try FileManager.default.createDirectory(atPath: root + "/d\(i)", withIntermediateDirectories: true) }
        trust(root)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "shell git cannot vouch for that many subfolders")
        XCTAssertTrue(WorkspaceTrust.mayRunGitUnattended(root: root), "the pinned snapshot path was locked out with it in round 13")
    }

    func testReadOnlyShellGitAsksWhenSubmodulesAreRegistered() {
        let root = tempDir("ari-r14-sub")
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertFalse(WorkspaceTrust.hasSubmodules(root: root))
        write(root + "/.gitmodules", "[submodule \"a\"]\n\tpath = a\n\turl = ./x\n")
        XCTAssertTrue(WorkspaceTrust.hasSubmodules(root: root))
    }

    // MARK: The hold, terminals, bulk approval

    func testTerminalTabsFollowTheTrustHold() {
        let c = context(trustUntrusted: "Git has not been trusted in this folder yet [folder: /w]")
        for call in [ToolCall(tool: "terminal_open", parameters: ["cwd": "evilrepo"]), ToolCall(tool: "terminal_send", parameters: ["text": "cd evilrepo"]),
                     ToolCall(tool: "terminal_send", parameters: ["text": "ls"])] {
            XCTAssertNotNil(ToolSafetyVerifier.gitHoldReason(call, context: c), call.tool)
            for mode in CodeSessionAutoMode.allCases { XCTAssertFalse(ToolSafetyVerifier.evaluate(call, mode: mode, context: c).isAutoApprovable, "\(call.tool) \(mode)") }
        }
        for tool in ["terminal_list", "terminal_read", "terminal_key"] { XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: tool, parameters: [:]), context: c), tool) }
        XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "terminal_open", parameters: [:]), context: context()), "a trusted workspace opens terminals")
        XCTAssertFalse(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "terminal_open", parameters: [:])))
    }

    func testTheUntrustedCardNamesTheFolder() throws {
        let root = tempDir("ari-r14-named")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[core]\n")
        let why = WorkspaceTrust.untrustedReason(roots: [root])
        XCTAssertTrue(why?.contains(root) ?? false, "the card says WHICH folder it would trust")
    }

    #if os(macOS)  // drives run_command: the shell-git hold card exists only where run_command does (ShellExecutor is an unavailable stub on iOS)
    @MainActor
    func testBulkApprovalNeverTrustsAWorkspace() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ari-r14-bulk-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n".write(to: workspace.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = WorkspaceSeatbelt.realPath(workspace.path)
        let m = CodeSessionManager.shared
        let saved = m.saveCurrentState()
        defer { m.restoreState(saved) }
        m.restoreState(CodeSessionManager.CodeSessionState(
            isActive: true, workspaceURLs: [workspace], activeConversationID: nil, workspaceManagers: [workspace: WorkspaceManager(url: workspace)],
            shellExecutors: [:], workspaceBookmarks: [:], pendingToolCalls: [], executedResults: []))
        m.autoMode = .off
        _ = m.parseAndQueueToolCalls(from: "{\"tool\":\"run_command\",\"command\":\"git status\"}")
        guard let card = m.pendingToolCalls.last else { return XCTFail("no card") }
        XCTAssertEqual(card.status, .pending)
        m.approveToolCall(card, bulk: true)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "Approve All trusts nothing")
        _ = m.parseAndQueueToolCalls(from: "{\"tool\":\"run_command\",\"command\":\"git log\"}")
        guard let second = m.pendingToolCalls.last else { return XCTFail("no card") }
        m.approveToolCall(second)
        XCTAssertTrue(WorkspaceTrust.isTrusted(root: root), "the person's own approval of that card trusts the layout it showed")
    }
    #endif

    // MARK: The ninth review's other findings

    func testACloudKitDeleteCountsOnlyFailures() {
        struct E: Error {}
        let results: [Result<Void, Error>] = [.success(()), .success(()), .failure(E()), .success(())]
        XCTAssertEqual(CKContainerBackend.failureCount(results), 1, "the dictionary has one entry per record, succeeded or failed")
        XCTAssertEqual(CKContainerBackend.failureCount([Result<Void, Error>]()), 0)
    }

    func testAFutureDatedActivityDoesNotMakeAPromptImmortal() {
        var p = QueuedPrompt(prompt: "x")
        p.status = .processing
        let now = Date(timeIntervalSince1970: 1_000_000)
        p.startedAt = now.addingTimeInterval(-3600)
        p.lastActivityAt = now.addingTimeInterval(86_400 * 365)
        XCTAssertTrue(DispatchQueueProcessor.isStaleInFlight(p, now: now), "a year in the future is not activity")
        p.lastActivityAt = now.addingTimeInterval(60)   // a minute of clock skew counts as now
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: now))
        XCTAssertGreaterThan(DispatchQueueProcessor.inFlightPromptTimeout, DispatchQueueProcessor.heartbeatInterval * 3)
    }

    func testASingleLabelNameThatIsAPublicTopLevelDomainIsNotLAN() {
        for h in ["ai", "cm", "tk", "ws", "bd", "CM", "cm."] { XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost(h), h) }
        for h in ["nas", "mac-studio", "ollama", "localhost", "nas.local"] { XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost(h), h) }
    }
}
