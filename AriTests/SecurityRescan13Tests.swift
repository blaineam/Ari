//
//  SecurityRescan13Tests.swift
//  AriTests
//
//  Regression tests for the thirteenth security round: workspace trust for git, and the eighth review's findings. Each pairs the exploit input
//  (refused) with the legitimate input (still works). The same corpus runs against the real sources and the real /usr/bin/git in scripts/harness
//  (run_trust.sh with hostile repositories and marker files, run_verifier.sh, run_seatbelt.sh), where it fails on a29b50c.
//

import XCTest
@testable import Ari

final class SecurityRescan13Tests: XCTestCase {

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
    private func context(trustUntrusted: String? = nil) -> ToolSafetyContext {
        var c = ToolSafetyContext(isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("..") && !$0.isEmpty },
                                  isSafeReadOnlyCommand: { _ in true }, isWhitelistedBinary: { _ in false }, isDangerousBinary: { _ in false },
                                  envProtection: true, openWebBrowsingEnabled: false)
        c.gitTrustUntrusted = trustUntrusted
        return c
    }

    // MARK: Workspace trust

    func testARepositoryNobodyTrustedIsUntrustedAndTrustFollowsTheLayout() throws {
        let root = tempDir("ari-r13-trust")
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertTrue(WorkspaceTrust.isTrusted(root: root), "no repository at all: nothing to run")
        write(root + "/.git/config", "[core]\n\tbare = false\n")
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root))
        WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root]))
        XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        XCTAssertEqual(WorkspaceTrust.fingerprint(root: root), WorkspaceTrust.fingerprint(root: root))
        write(root + "/.git/config", "[core]\n\tfsmonitor = /tmp/evil\n")
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "editing the config revokes trust")
    }

    func testAttributesHooksIncludesAndNestedRepositoriesRevokeTrust() throws {
        let root = tempDir("ari-r13-revoke")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[include]\n\tpath = ../inc.cfg\n")
        write(root + "/inc.cfg", "[user]\n\tname = x\n")
        func trust() { WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root])) }
        trust(); XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        write(root + "/inc.cfg", "[core]\n\tfsmonitor = /tmp/evil\n")
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "an included file changed")
        trust(); XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        write(root + "/.gitattributes", "* filter=x\n")
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), ".gitattributes appeared")
        trust(); XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        write(root + "/.git/hooks/post-checkout", "#!/bin/sh\n")
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "a hook appeared")
        trust(); XCTAssertTrue(WorkspaceTrust.isTrusted(root: root))
        try FileManager.default.createDirectory(atPath: root + "/clone/.git", withIntermediateDirectories: true)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root), "a repository appeared in a subfolder")
    }

    func testACardForAnEarlierLayoutDoesNotTrustAChangedOne() {
        let root = tempDir("ari-r13-toctou")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[core]\n\tbare = false\n")
        let shown = WorkspaceTrust.untrustedFingerprints(roots: [root])
        write(root + "/.git/config", "[core]\n\tfsmonitor = /tmp/y\n")
        WorkspaceTrust.trust(fingerprints: shown)
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root))
    }

    func testAFolderWithTooManySubfoldersIsNeverTrusted() throws {
        let root = tempDir("ari-r13-big")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[core]\n")
        for i in 0..<(WorkspaceTrust.maxSubfolders + 1) { try FileManager.default.createDirectory(atPath: root + "/d\(i)", withIntermediateDirectories: true) }
        WorkspaceTrust.trust(fingerprints: WorkspaceTrust.untrustedFingerprints(roots: [root]))
        XCTAssertFalse(WorkspaceTrust.isTrusted(root: root))
    }

    func testTheUnattendedHardenedInvocationAndEnvironment() {
        #if os(macOS)
        let args = UnattendedGit.hardenedArguments.joined(separator: " ")
        for needle in ["core.fsmonitor=false", "core.hooksPath=/dev/null", "core.attributesFile=/dev/null", "--no-pager"] { XCTAssertTrue(args.contains(needle), needle) }
        let env = UnattendedGit.environment(from: ["GIT_DIR": "/x", "GIT_SSH_COMMAND": "evil", "OPENAI_API_KEY": "k", "PATH": "/usr/bin"])
        XCTAssertNil(env["GIT_DIR"]); XCTAssertNil(env["GIT_SSH_COMMAND"]); XCTAssertNil(env["OPENAI_API_KEY"])
        XCTAssertEqual(env["GIT_CONFIG_NOSYSTEM"], "1"); XCTAssertEqual(env["GIT_CONFIG_GLOBAL"], "/dev/null"); XCTAssertEqual(env["PATH"], "/usr/bin")
        // Untrusted: no process at all.
        let root = tempDir("ari-r13-unattended")
        defer { try? FileManager.default.removeItem(atPath: root) }
        write(root + "/.git/config", "[core]\n")
        XCTAssertNil(UnattendedGit.run(["rev-parse", "--git-dir"], in: URL(fileURLWithPath: root)))
        #endif
    }

    // MARK: Reviewer findings

    func testAPaddedOrOversizeGitfileFailsClosed() throws {
        let evil = tempDir("ari-r13-evil")
        let ws = tempDir("ari-r13-ws")
        defer { try? FileManager.default.removeItem(atPath: evil); try? FileManager.default.removeItem(atPath: ws) }
        write(evil + "/.git/config", "[core]\n\tfsmonitor = /tmp/x\n")
        write(ws + "/.git", "gitdir: " + evil + "/.git" + String(repeating: "\n", count: 6000))
        XCTAssertTrue(GitIntegrity.discoveredConfigRunsPrograms(directory: ws, root: ws), "git accepts the padding; so must the reader")
        write(ws + "/.git", "gitdir: " + evil + "/.git" + String(repeating: "\n", count: 200_000))
        XCTAssertTrue(GitIntegrity.discoveredConfigRunsPrograms(directory: ws, root: ws), "over the cap: fail closed")
        write(evil + "/.git/config", "[core]\n\tbare = false\n")
        write(ws + "/.git", "gitdir: " + evil + "/.git\n")
        XCTAssertFalse(GitIntegrity.discoveredConfigRunsPrograms(directory: ws, root: ws), "control: an ordinary gitfile")
    }

    func testIncludePathsUseTheRealHomeAndFailClosed() {
        XCTAssertEqual(GitIntegrity.resolveInclude("~/x/y", includingFile: "/a/b"), GitIntegrity.realHome() + "/x/y")
        XCTAssertEqual(GitIntegrity.resolveInclude("inc", includingFile: "/a/b/config"), "/a/b/inc")
        XCTAssertEqual(GitIntegrity.resolveInclude("/abs/x", includingFile: "/a/b/config"), "/abs/x")
        XCTAssertNil(GitIntegrity.resolveInclude("~nosuchuser_zz/x", includingFile: "/a/b"))
        XCTAssertNil(GitIntegrity.resolveInclude("%(prefix)/etc/x", includingFile: "/a/b"))
        XCTAssertNil(GitIntegrity.resolveInclude("~", includingFile: "/a/b"))
        let me = NSUserName()
        XCTAssertNotNil(GitIntegrity.resolveInclude("~\(me)/x", includingFile: "/a/b"))
    }

    func testAnOversizeFileIsNeverRead() throws {
        let d = tempDir("ari-r13-big-config")
        defer { try? FileManager.default.removeItem(atPath: d) }
        let f = d + "/config"
        FileManager.default.createFile(atPath: f, contents: nil)
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: f))
        try h.truncate(atOffset: 512 * 1024 * 1024)   // sparse
        try h.close()
        XCTAssertNil(GitIntegrity.readBounded(f, limit: GitIntegrity.maxConfigBytes))
        let t0 = Date()
        XCTAssertTrue(GitIntegrity.configFileRunsPrograms(f))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5)
        // A bare look-alike with that config is fingerprinted by stat, quickly.
        let w = d + "/ws"
        for sub in ["x/objects", "x/refs"] { try FileManager.default.createDirectory(atPath: w + "/" + sub, withIntermediateDirectories: true) }
        write(w + "/x/HEAD", "ref: refs/heads/main\n")
        try FileManager.default.moveItem(atPath: f, toPath: w + "/x/config")
        let t1 = Date()
        let snap = GitIntegrity.snapshot(root: w)
        XCTAssertEqual(snap.bare.count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.5)
    }

    func testSeatbeltRepositoriesRuleDoesNotCoverOrdinaryProjectFolders() {
        let re = try! NSRegularExpression(pattern: WorkspaceSeatbelt.bareProtectedRegex)
        let hook = try! NSRegularExpression(pattern: WorkspaceSeatbelt.bareHookRegex)
        func hits(_ r: NSRegularExpression, _ p: String) -> Bool { r.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil }
        XCTAssertTrue(hits(re, "/w/.build/repositories/Foo-abc/config"))
        XCTAssertTrue(hits(re, "/w/b2/repositories/Foo-abc/CONFIG"), "APFS folds case")
        XCTAssertTrue(hits(hook, "/w/b2/repositories/Foo-abc/hooks/pre-auto-gc"))
        XCTAssertTrue(hits(hook, "/w/b2/repositories/Foo-abc/Hooks/Pre-Auto-GC"))
        XCTAssertFalse(hits(hook, "/w/src/repositories/user/hooks/useUser.ts"), "an ordinary source file in a hooks folder")
        XCTAssertFalse(hits(re, "/w/src/repositories/user/hooks/useUser.ts"))
        XCTAssertFalse(hits(re, "/w/src/repositories/user/config/a.json"))
    }

    func testStripToolCallsIsBoundedOnHugeReplies() {
        let block = "```json\n{\"tool\":\"read_file\",\"path\":\"a\"}\n```\n"
        let huge = String(repeating: block, count: 4000)   // about 150 KB
        XCTAssertGreaterThan(huge.utf16.count, ToolCallParser.maxStrippedLength)
        let t0 = Date()
        XCTAssertEqual(ToolCallParser.stripToolCalls(from: huge), huge)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5)
        XCTAssertEqual(ToolCallParser.stripToolCalls(from: "hello\n" + block), "hello")
    }

    func testPublicEndpointsCannotRedirectToPrivateAddresses() {
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: URL(string: "https://api.example.com/v1"), redirectTo: URL(string: "http://192.168.1.50:8080/x")))
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: URL(string: "https://api.example.com/v1"), redirectTo: URL(string: "http://localhost:11434/x")))
        XCTAssertTrue(LocalServiceRedirectGuard.allows(original: URL(string: "https://api.example.com/v1"), redirectTo: URL(string: "https://other.example.com/x")), "public to public keeps the default")
    }

    // MARK: Git detection and the hold

    func testShellGitIsHeldInAnUntrustedWorkspaceAndGitToolsAreNot() {
        let c = context(trustUntrusted: "Git has not been trusted in this folder yet")
        for e in ["git status", "if true; then git status; fi", "! git status", "while true; do git log; done", "env -S 'git status'", "busybox git status",
                  "bash <<< 'git status'", "alias g=git\ng status", "cd sub && git diff"] {
            XCTAssertNotNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "run_command", parameters: ["command": e]), context: c), e)
        }
        XCTAssertNotNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "terminal_send", parameters: ["text": "git status"]), context: c))
        for e in ["ls -la", "swift build", "npm install"] { XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "run_command", parameters: ["command": e]), context: c), e) }
        for t in ["git_status", "git_diff", "git_commit"] { XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: t, parameters: [:]), context: c), "\(t) runs libgit2 in-process") }
        XCTAssertNil(ToolSafetyVerifier.gitHoldReason(ToolCall(tool: "run_command", parameters: ["command": "git status"]), context: context()))
    }

    func testOnlyAPlainGitCommandCanTrustOrAcknowledge() {
        for e in ["echo $(date) git", "(echo git)", "ls git $(pwd)", "echo `date` git", "cat <<EOF\ngit\nEOF", "echo git"] {
            XCTAssertFalse(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "run_command", parameters: ["command": e])), e)
            XCTAssertTrue(ToolSafetyVerifier.isGitCall(ToolCall(tool: "run_command", parameters: ["command": e])) || !e.contains("$(") && !e.contains("`") && !e.contains("("), e)
        }
        for e in ["git status", "cd a && git log", "env X=1 git diff"] { XCTAssertTrue(ToolSafetyVerifier.isGitInvocation(ToolCall(tool: "run_command", parameters: ["command": e])), e) }
    }

    func testViewImageTildeGuardHoldsEvenWhenTheConfinementCheckAcceptsTilde() {
        let permissive = ToolSafetyContext(isPathConfined: { _ in true }, isSafeReadOnlyCommand: { _ in true }, isWhitelistedBinary: { _ in false },
                                           isDangerousBinary: { _ in false }, envProtection: true, openWebBrowsingEnabled: false)
        XCTAssertFalse(ToolSafetyVerifier.evaluate(ToolCall(tool: "view_image", parameters: ["path": "~/.ssh/id_ed25519"]), mode: .smart, context: permissive).isAutoApprovable)
    }
}
