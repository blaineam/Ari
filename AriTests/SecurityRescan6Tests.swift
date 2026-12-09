//
//  SecurityRescan6Tests.swift
//  AriTests
//
//  Regression tests for the sixth security rescan: patch rename/delete gates,
//  sub-agent tool-config writes, unattended formatter/diagnostics, peer-supplied
//  workspace paths, rules-file symlinks, web_fetch / search / diff limits, plan
//  mode, git credential redaction, remote approval binding, media-name
//  sanitisation, endpoint key leaks and redirects, Shortcuts hardening, the
//  seatbelt profile and download-name validation.
//

import XCTest
import Combine
@testable import Ari

// MARK: - Pure logic

final class SecurityRescan6PureTests: XCTestCase {

    private func context() -> ToolSafetyContext {
        ToolSafetyContext(
            isPathConfined: { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("..") && !$0.isEmpty },
            isSafeReadOnlyCommand: { _ in false },
            isWhitelistedBinary: { _ in false },
            isDangerousBinary: { _ in false },
            envProtection: true,
            openWebBrowsingEnabled: false
        )
    }

    private func patch(_ changes: String) -> ToolCall {
        ToolCall(tool: "patch", parameters: ["changes": changes])
    }

    private func verdict(_ call: ToolCall, _ mode: CodeSessionAutoMode) -> ToolSafetyVerdict {
        ToolSafetyVerifier.evaluate(call, mode: mode, context: context())
    }

    private func isSafe(_ v: ToolSafetyVerdict) -> Bool { if case .safe = v { return true }; return false }
    private func isBlocked(_ v: ToolSafetyVerdict) -> Bool { if case .blocked = v { return true }; return false }

    // MARK: patch rename / delete

    func testPatchTargetsListBothPathAndNewPath() throws {
        let t = try XCTUnwrap(ToolSafetyVerifier.patchTargets(patch(#"[{"type":"rename","path":"notes.txt","new_path":"build.rs"}]"#)))
        XCTAssertEqual(t.paths, ["notes.txt", "build.rs"])
        XCTAssertTrue(t.structural)
        let edit = try XCTUnwrap(ToolSafetyVerifier.patchTargets(patch(#"[{"path":"a.swift","search":"x","replace":"y"}]"#)))
        XCTAssertEqual(edit.paths, ["a.swift"])
        XCTAssertFalse(edit.structural)
        XCTAssertTrue(try XCTUnwrap(ToolSafetyVerifier.patchTargets(patch(#"[{"type":"delete","path":"a"}]"#))).structural)
        XCTAssertNil(ToolSafetyVerifier.patchTargets(patch("not json")), "unparseable changes are never judged")
        XCTAssertNil(ToolSafetyVerifier.patchTargets(patch(#"[{"type":"rename","new_path":"x"}]"#)), "a change without a path")
        XCTAssertNil(ToolSafetyVerifier.patchTargets(patch(#"[{"path":"a","new_path":5}]"#)))
    }

    func testRenameOntoBuildConfigOrOutOfTheWorkspaceIsNeverAutoApproved() {
        let renames = [
            #"[{"type":"rename","path":"notes.txt","new_path":"build.rs"}]"#,
            #"[{"type":"move","path":"notes.txt","new_path":"prettier.config.js"}]"#,
            #"[{"type":"rename","path":"notes.txt","new_path":"HEAD"}]"#,
            #"[{"type":"rename","path":"notes.txt","new_path":"../outside.txt"}]"#,
            #"[{"type":"rename","path":"a.txt","new_path":"b.txt"}]"#,   // even a harmless rename asks
            #"[{"type":"delete","path":"a.txt"}]"#,
        ]
        for json in renames {
            for mode in [CodeSessionAutoMode.off, .smart, .full] {
                XCTAssertFalse(isSafe(verdict(patch(json), mode)), "\(mode): \(json)")
            }
        }
        // An ordinary confined edit is unchanged.
        XCTAssertTrue(isSafe(verdict(patch(#"[{"path":"src/a.swift","search":"x","replace":"y"}]"#), .smart)))
    }

    func testRenameDestinationHitsTheCredentialAndPersistenceBlocks() {
        for mode in CodeSessionAutoMode.allCases {
            XCTAssertTrue(isBlocked(verdict(patch(#"[{"type":"rename","path":"a.txt","new_path":"~/.zshrc"}]"#), mode)), "persistence \(mode)")
            XCTAssertTrue(isBlocked(verdict(patch(#"[{"type":"rename","path":"a.txt","new_path":".env"}]"#), mode)), "credential \(mode)")
            XCTAssertFalse(isSafe(verdict(patch(#"[{"path":"a.txt","new_path"#), mode)), "a malformed patch is held, never waved through (\(mode))")
        }
    }

    // MARK: Tracking key

    func testWorktreeTrackingKeyPrefixIsStrippedBeforeTheConfigCheck() {
        XCTAssertEqual(CodeSessionManager.untrackedPath("wt:ab12cd34:build.rs"), "build.rs")
        XCTAssertEqual(CodeSessionManager.untrackedPath("wt:ab12cd34:Sources/x.swift"), "Sources/x.swift")
        XCTAssertEqual(CodeSessionManager.untrackedPath("plain.txt"), "plain.txt")
        for key in ["wt:ab12cd34:build.rs", "wt:x:Package.swift", "wt:x:.prettierrc.js", "wt:x:Plugins/Gen/p.swift"] {
            XCTAssertTrue(CodeSessionManager.isExecutableToolConfig(CodeSessionManager.untrackedPath(key)), key)
        }
    }

    // MARK: Regex guard, git output, answers

    func testCatastrophicRegexIsRefusedAndOrdinaryOnesAreNot() {
        for bad in ["(a+)+$", "(.*)*x", "(a*)*", "(x+x+)+y", #"(a)\1+"#, String(repeating: "a", count: 401),
                    "a*b*c*d*e*f*g*h*"] {
            XCTAssertTrue(CodeSessionManager.isCatastrophicRegex(bad), bad)
        }
        for good in ["func\\s+main", "TODO|FIXME", "^import .*Foundation$", "[a-z]+_test", "(get|set)Value", "\\d{3}-\\d{4}", "(foo)+"] {
            XCTAssertFalse(CodeSessionManager.isCatastrophicRegex(good), good)
        }
    }

    func testGitOutputIsRedactedForCredentialFilesAndCapped() {
        let diff = """
        diff --git a/.env b/.env
        --- a/.env
        +++ b/.env
        +SECRET=hunter2
        diff --git a/src/a.swift b/src/a.swift
        +let ok = 1
        diff --git a/keys/id_rsa.pem b/keys/id_rsa.pem
        +-----BEGIN PRIVATE KEY-----
        """
        let out = CodeSessionManager.filterGitOutput(diff, envProtection: true)
        XCTAssertFalse(out.contains("hunter2"))
        XCTAssertFalse(out.contains("BEGIN PRIVATE KEY"))
        XCTAssertTrue(out.contains("let ok = 1"))
        XCTAssertEqual(out.components(separatedBy: "[redacted: credential file]").count - 1, 2)
        XCTAssertTrue(CodeSessionManager.filterGitOutput(diff, envProtection: false).contains("hunter2"), "the user can turn protection off")
        let big = String(repeating: "+line\n", count: 100_000)
        XCTAssertLessThan(CodeSessionManager.filterGitOutput(big, envProtection: true, maxBytes: 1000).count, 1100)
    }

    func testAnswersAreRealJSONAndCannotForgeKeys() throws {
        let json = CodeSessionManager.answersJSON(questions: ["Plan ready \"x\": \"Yes, implement it!\""],
                                                  answers: ["do not implement this\", \"k\": \"v"])
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
        XCTAssertEqual(obj.count, 1)
        XCTAssertEqual(obj.values.first, "do not implement this\", \"k\": \"v")
        let two = CodeSessionManager.answersJSON(questions: ["a", "b"], answers: ["1"])
        XCTAssertEqual(two, #"{"a": "1", "b": ""}"#)
    }

    func testAlwaysAllowNeverWhitelistsShellsOrInterpreters() {
        for bin in ["bash", "/bin/sh", "zsh", "python3", "python3.12", "node", "env", "sudo", "curl", "osascript", "ruby", "perl", "xargs"] {
            XCTAssertTrue(CodeSessionManager.isArbitraryExecutionBinary(bin), bin)
        }
        for bin in ["ls", "git", "swift", "make", "cargo", "npm"] {
            XCTAssertFalse(CodeSessionManager.isArbitraryExecutionBinary(bin), bin)
        }
    }

    // MARK: Remote approval binding

    @MainActor
    func testRemoteApprovalResponseAppliesOnlyToTheRequestAndCallsItWasPostedFor() {
        let convo = UUID()
        let call = ToolCall(tool: "run_command", parameters: ["command": "make"])
        let request = RemoteApprovalRequest(
            conversationID: convo, sourceDeviceID: "ios", executorDeviceID: "mac", executorDeviceName: "Mac",
            toolCalls: [.init(tool: "run_command", description: "", path: nil, command: "make", content: nil, search: nil, replace: nil)],
            response: .approvedAlways)
        func applies(_ r: RemoteApprovalRequest, posted: UUID? = nil, conv: UUID? = convo, pending: [ToolCall]? = nil, now: Date = Date()) -> Bool {
            // Round 11: bound to the digests the Mac recorded when it posted `call`.
            RemoteApprovalManager.responseApplies(r, postedID: posted ?? r.id, conversationID: conv,
                                                  executorDeviceID: "mac", pending: pending ?? [call],
                                                  postedDigests: [RemoteApprovalManager.digest(of: call)], now: now)
        }
        XCTAssertTrue(applies(request))
        XCTAssertFalse(applies(request, posted: UUID()), "another request's file")
        XCTAssertFalse(applies(request, conv: UUID()), "another conversation")
        XCTAssertFalse(applies(request, pending: [ToolCall(tool: "run_command", parameters: ["command": "bash -c evil"])]),
                       "a different command is now pending")
        XCTAssertFalse(applies(request, now: Date().addingTimeInterval(400)), "stale (older than 300 s)")
        var future = request; future.createdAt = Date().addingTimeInterval(3600)
        XCTAssertFalse(applies(future), "a created-in-the-future file")
        var other = request; other.executorDeviceID = "elsewhere"
        XCTAssertFalse(applies(other))
    }

    // MARK: Workspace paths from a peer

    func testPeerWorkspacePathsAreCanonicalisedAndProtectedLocationsRefused() throws {
        let home = NSHomeDirectory()
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("\(home)/.ssh"))
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("\(home)/Projects/../.ssh"), "`..` is resolved before the check")
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("\(home)/Library/LaunchAgents"))
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("relative/path"))
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("/tmp/a\u{0}b"))
        XCTAssertNil(CodeSessionManager.resolvedPeerWorkspaceURL("/"))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("peer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        XCTAssertEqual(CodeSessionManager.resolvedPeerWorkspaceURL(tmp.path)?.path, tmp.resolvingSymlinksInPath().path)

        // Root containment is by whole path components after canonicalisation.
        XCTAssertTrue(CodeSessionManager.path("/a/b/c", isInside: "/a/b"))
        XCTAssertTrue(CodeSessionManager.path("/a/b", isInside: "/a/b"))
        XCTAssertFalse(CodeSessionManager.path("/a/bc", isInside: "/a/b"), "sibling with a shared prefix")
        XCTAssertFalse(CodeSessionManager.path("/a/b/../x", isInside: "/a/b"), "`..` escapes the root")
        // A symlink inside the root that points out of it is not inside.
        let root = tmp.appendingPathComponent("root"), outside = tmp.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertFalse(CodeSessionManager.path(root.appendingPathComponent("link").path, isInside: root.path))
    }

    func testHandoffProtectedListCoversWholeTreesOfOtherAppsData() {
        let home = NSHomeDirectory()
        for p in ["\(home)/Library/Application Support/Google/Chrome/Default", "\(home)/Library/Application Support/Firefox",
                  "\(home)/.config/nvim", "\(home)/.local/share/x", "\(home)/.npm/_cacache", "\(home)/.password-store"] {
            XCTAssertTrue(CodeSessionManager.isProtectedHandoffLocation(URL(fileURLWithPath: p)), p)
        }
        XCTAssertFalse(CodeSessionManager.isProtectedHandoffLocation(URL(fileURLWithPath: "\(home)/Documents/proj")))
        XCTAssertFalse(CodeSessionManager.isProtectedHandoffLocation(URL(fileURLWithPath: "\(home)/Developer/app")))
    }

    // MARK: Rules file

    func testRulesFileSymlinksDevicesAndOversizeFilesAreNotRead() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
        let other = fm.temporaryDirectory.appendingPathComponent("rules-other-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir); try? fm.removeItem(at: other) }

        try "Be careful.".write(to: dir.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodeSessionManager.readRulesFile(dir.appendingPathComponent("AGENTS.md"), within: dir), "Be careful.")

        try "TOP SECRET".write(to: other.appendingPathComponent("creds.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("CLAUDE.md"), withDestinationURL: other.appendingPathComponent("creds.txt"))
        XCTAssertNil(CodeSessionManager.readRulesFile(dir.appendingPathComponent("CLAUDE.md"), within: dir), "a symlinked rules file is skipped")

        try fm.createSymbolicLink(at: dir.appendingPathComponent(".claude"), withDestinationURL: other)
        try "TOP SECRET".write(to: other.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        XCTAssertNil(CodeSessionManager.readRulesFile(dir.appendingPathComponent(".claude/AGENTS.md"), within: dir), "a symlinked parent folder")

        try String(repeating: "x", count: 70_000).write(to: dir.appendingPathComponent("big.md"), atomically: true, encoding: .utf8)
        XCTAssertNil(CodeSessionManager.readRulesFile(dir.appendingPathComponent("big.md"), within: dir), "over 64 KB")
        XCTAssertNil(CodeSessionManager.readRulesFile(URL(fileURLWithPath: "/dev/zero"), within: dir), "a device file")
        XCTAssertNil(CodeSessionManager.readRulesFile(dir.appendingPathComponent("missing.md"), within: dir))
    }

    // MARK: web_fetch conversion

    func testHTMLBoundingDropsScriptBlocksLinearlyAndCapsLength() {
        let page = "<html><script>alert(1)</script><p>keep</p><SCRIPT type=x>more()</SCRIPT><nav>menu</nav><navigation>kept</navigation></html>"
        let out = CodeSessionManager.boundHTMLForConversion(page)
        XCTAssertFalse(out.contains("alert"))
        XCTAssertFalse(out.contains("more()"))
        XCTAssertFalse(out.contains("menu"))
        XCTAssertTrue(out.contains("keep"))
        XCTAssertTrue(out.contains("<navigation>kept"), "a different tag that starts with the same letters")
        // Unclosed blocks (the quadratic-regex trigger) cost a linear pass and drop the rest.
        let hostile = String(repeating: "<nav>", count: 400_000)
        let start = Date()
        let bounded = CodeSessionManager.boundHTMLForConversion(hostile)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertLessThanOrEqual(bounded.count, CodeSessionManager.webFetchMaxConvertChars)
        XCTAssertLessThanOrEqual(CodeSessionManager.boundHTMLForConversion(String(repeating: "a", count: 3_000_000)).count,
                                 CodeSessionManager.webFetchMaxConvertChars)
    }

    // MARK: Media names and remote image URLs

    func testMessageMediaNamesAreSanitisedOnEveryAssignmentAndLegacyKey() throws {
        var m = Message(content: "x", isCurrentUser: false)
        m.imageFilename = "../../conversations/x.json"
        XCTAssertNil(m.imageFilename)
        m.imageFilename = "ok.png"
        XCTAssertEqual(m.imageFilename, "ok.png")
        m.videoFilename = "../../x"; XCTAssertNil(m.videoFilename)
        m.videoThumbnailFilename = ".hidden"; XCTAssertNil(m.videoThumbnailFilename)
        m.userImageFilename = "a/b.png"; XCTAssertNil(m.userImageFilename)
        m.userImageFilenames = ["a.png", "../b.png", ".c"]; XCTAssertEqual(m.userImageFilenames, ["a.png"])
        m.attachedDocumentFilenames = ["d.pdf", "..", "x/y"]; XCTAssertEqual(m.attachedDocumentFilenames, ["d.pdf"])

        func decode(_ extra: String) throws -> Message {
            let json = #"{"id":"550e8400-e29b-41d4-a716-446655440000","content":"c","isCurrentUser":false,"# + extra + "}"
            return try JSONDecoder().decode(Message.self, from: Data(json.utf8))
        }
        // `file:///x/..` has the last path component `..`.
        XCTAssertNil(try decode(#""imageURL":"file:///x/..""#).imageFilename)
        XCTAssertNil(try decode(#""userImageURL":"file:///x/..""#).userImageFilename)
        XCTAssertNil(try decode(#""imageURL":"file:///a/.hidden""#).imageFilename)
        XCTAssertEqual(try decode(#""attachedDocumentURLs":["file:///x/..","file:///x/ok.pdf"]"#).attachedDocumentFilenames, ["ok.pdf"])
        XCTAssertEqual(try decode(#""imageURL":"file:///x/fine.png""#).imageFilename, "fine.png")
    }

    func testRemoteImageURLMustBePublicHTTP() throws {
        for bad in ["file:///etc/hosts", "http://localhost:11434/x", "http://192.168.1.5/x.png", "https://10.0.0.1/a", "ftp://example.com/a",
                    "https://user:pw@example.com/a", "data:image/png;base64,AAAA", "http://127.0.0.1/a", "https://printer.local/a"] {
            XCTAssertNil(Message.safeRemoteImageURL(URL(string: bad)!), bad)
        }
        XCTAssertNotNil(Message.safeRemoteImageURL(URL(string: "https://example.com/cat.png")!))
        var m = Message(content: "x", isCurrentUser: false)
        m.remoteImageURL = URL(string: "http://192.168.1.5/x.png"); XCTAssertNil(m.remoteImageURL)
        m.remoteImageURL = URL(string: "https://example.com/x.png"); XCTAssertNotNil(m.remoteImageURL)
        let json = #"{"id":"550e8400-e29b-41d4-a716-446655440000","content":"c","isCurrentUser":false,"remoteImageURL":"file:///etc/hosts"}"#
        XCTAssertNil(try JSONDecoder().decode(Message.self, from: Data(json.utf8)).remoteImageURL)
    }

    func testToolResultImageMarkersCannotNameAFileOutsideGeneratedImages() {
        let text = "[image saved: ../../../../Users/victim/Pictures/passport.png (~1 KB)] and [screenshot saved: shot-1.png (~2 KB)] image saved: .hidden.png x"
        XCTAssertEqual(ChatView.extractImageAttachmentFilenames(from: text), ["shot-1.png"])
    }

    // MARK: Endpoint keys, redirects, Shortcuts

    func testCustomEndpointKeyOnlyFollowsItsOwnServer() {
        let a = "https://gateway.example.com/v1"
        XCTAssertEqual(CloudModelClient.credential(explicit: "own", baseURL: "http://192.168.1.50:1234/v1", activeBaseURL: a, activeKey: "A-SECRET"), "own")
        XCTAssertNil(CloudModelClient.credential(explicit: nil, baseURL: "http://192.168.1.50:1234/v1", activeBaseURL: a, activeKey: "A-SECRET"),
                     "a keyless second endpoint must not receive the active endpoint's key")
        XCTAssertNil(CloudModelClient.credential(explicit: nil, baseURL: "https://other.example.org/v1", activeBaseURL: a, activeKey: "A-SECRET"))
        XCTAssertNil(CloudModelClient.credential(explicit: nil, baseURL: "http://gateway.example.com/v1", activeBaseURL: a, activeKey: "A-SECRET"), "same host, different scheme")
        XCTAssertEqual(CloudModelClient.credential(explicit: nil, baseURL: "https://GATEWAY.example.com/v1/models", activeBaseURL: a, activeKey: "A-SECRET"), "A-SECRET")
        XCTAssertNotEqual(CustomEndpointRegistry.serverIdentity("https://a.example.com/v1"), CustomEndpointRegistry.serverIdentity("https://b.example.com/v1"))
        XCTAssertEqual(CustomEndpointRegistry.serverIdentity("https://a.example.com/v1"), CustomEndpointRegistry.serverIdentity("HTTPS://A.example.com:443/other"))
    }

    func testLocalServiceRedirectsStayOnTheSameOrigin() {
        let lan = URL(string: "http://192.168.1.50:11434/api/chat")
        XCTAssertTrue(LocalServiceRedirectGuard.allows(original: lan, redirectTo: URL(string: "http://192.168.1.50:11434/other")))
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: lan, redirectTo: URL(string: "https://attacker.example/collect")))
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: lan, redirectTo: URL(string: "http://192.168.1.51:11434/x")))
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: lan, redirectTo: URL(string: "https://192.168.1.50:11434/x")))
        XCTAssertFalse(LocalServiceRedirectGuard.allows(original: lan, redirectTo: nil))
        // Hosts that are not local keep the default policy (xAI OAuth).
        XCTAssertTrue(LocalServiceRedirectGuard.allows(original: URL(string: "https://auth.x.ai/token"), redirectTo: URL(string: "https://elsewhere.example/")))
    }

    func testShortcutsCannotPointAKeyedEndpointAtATailnetHostnameOrTurnFortressOff() {
        XCTAssertFalse(AriSettingsCatalog.urlChangeAllowedFromShortcut(new: "https://x.attacker-tailnet.ts.net/v1", current: nil))
        XCTAssertFalse(AriSettingsCatalog.urlChangeAllowedFromShortcut(new: "https://x.attacker-tailnet.ts.net./v1", current: nil))
        XCTAssertTrue(AriSettingsCatalog.urlChangeAllowedFromShortcut(new: "http://100.101.102.103:11434", current: nil), "a tailnet address literal is fine")
        XCTAssertTrue(AriSettingsCatalog.urlChangeAllowedFromShortcut(new: "http://mac-studio.local:1234/v1", current: nil))
        XCTAssertTrue(AriSettingsCatalog.urlChangeAllowedFromShortcut(new: "https://box.tail1234.ts.net/v1", current: "https://box.tail1234.ts.net/v1"),
                      "an unchanged server stays allowed")
    }

    func testPhotoStudioReturnURLIsLimitedToThePartnerScheme() {
        XCTAssertEqual(PhotoStudioHandoff.allowedReturnSchemes, ["luma"])
    }

    // MARK: Download names

    func testModelNamesRepoIDsAndRepoFilePathsAreValidated() {
        for bad in ["", "..", "../huggingface", "a/../b", "/abs", "~/x", "a\\b", "a//b", ".", "a/./b", "x\0y"] {
            XCTAssertFalse(MLXModelRegistry.isSafeModelName(bad), bad)
        }
        for good in ["Qwen3-4B-4bit", "mlx-community/Qwen3-4B", "my_model.v2"] { XCTAssertTrue(MLXModelRegistry.isSafeModelName(good), good) }
        for bad in ["", "../..", "a", "a/b/c", "a/..", "../b", "a b/c", "a/b?x=1", "/a/b"] { XCTAssertFalse(MLXModelRegistry.isSafeRepoID(bad), bad) }
        XCTAssertTrue(MLXModelRegistry.isSafeRepoID("mlx-community/Qwen3-4B-4bit"))
        let root = URL(fileURLWithPath: "/tmp/repo-snapshot")
        for bad in ["../../mlx-models/x", "/etc/passwd", "a/../../b", "", "a\\b"] { XCTAssertFalse(MLXModelRegistry.isSafeRepoFilePath(bad, under: root), bad) }
        for good in ["config.json", "sub/model-00001.safetensors"] { XCTAssertTrue(MLXModelRegistry.isSafeRepoFilePath(good, under: root), good) }
    }

    // MARK: Seatbelt

    func testSeatbeltProfileDeniesCredentialReadsLaunchServicesAndAppSupportWrites() {
        let profile = WorkspaceSeatbelt.profile(workspaceRoot: "/tmp/my project")
        XCTAssertTrue(profile.contains("(deny file-read-data file-read-xattr"))
        XCTAssertTrue(profile.contains("/.ssh\")"))
        XCTAssertTrue(profile.contains("/.aws\")"))
        XCTAssertTrue(profile.contains("Library/Keychains"))
        XCTAssertTrue(profile.contains("(deny mach-lookup"))
        XCTAssertTrue(profile.contains("com.apple.coreservices.launchservicesd"))
        XCTAssertFalse(profile.contains("(allow user-preference-write)"))
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ?? "/nonexistent-app-support"
        let writeRule = profile.components(separatedBy: "(allow file-write*").dropFirst().first ?? ""
        XCTAssertFalse(writeRule.prefix(600).contains("(subpath \"\(appSupport)\")"), "Ari's own data folder is not writable from a confined command")
    }

    // MARK: Fortress

    func testFortressTreatsOllamaAsPrivateOnlyWhileItsURLIs() {
        let key = "Ollama_Base_URL"
        let saved = UserDefaults.standard.object(forKey: key)
        let savedFortress = UserDefaults.standard.object(forKey: "FortressMode_Enabled")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            if let savedFortress { UserDefaults.standard.set(savedFortress, forKey: "FortressMode_Enabled") } else { UserDefaults.standard.removeObject(forKey: "FortressMode_Enabled") }
        }
        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        guard FortressMode.shared.isEnabled else { return }   // an MDM-managed host decides for itself
        UserDefaults.standard.set("http://192.168.1.10:11434", forKey: key)
        XCTAssertTrue(FortressMode.shared.isProviderAllowed(.ollama))
        UserDefaults.standard.set("https://ollama.attacker.example", forKey: key)
        XCTAssertFalse(FortressMode.shared.isProviderAllowed(.ollama))
    }
}

// MARK: - Manager-level

@MainActor
final class SecurityRescan6ManagerTests: CodeSessionManagerTestCase {

    private func line(_ tool: String, _ params: [String: String] = [:]) -> String {
        var obj = params; obj["tool"] = tool
        return String(data: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), encoding: .utf8)!
    }

    // MARK: Off-mode auto-approval of patch

    func testOffModeHoldsRenamesAndDeletesEvenInsideTheWorkspace() {
        m.autoMode = .off
        m.autoApproveWorkspaceEdits = true
        _ = m.parseAndQueueToolCalls(from: #"{"tool":"patch","changes":"[{\"type\":\"rename\",\"path\":\"notes.txt\",\"new_path\":\"build.rs\"}]"}"#)
        _ = m.parseAndQueueToolCalls(from: #"{"tool":"patch","changes":"[{\"type\":\"delete\",\"path\":\"a.txt\"}]"}"#)
        _ = m.parseAndQueueToolCalls(from: #"{"tool":"patch","changes":"[{\"path\":\"a.txt\",\"search\":\"x\",\"replace\":\"y\"}]"}"#)
        XCTAssertEqual(m.pendingToolCalls.map(\.status), [.pending, .pending, .approved],
                       "a rename onto build.rs must not be auto-approved; a plain edit still is")
    }

    // MARK: Sub-agent guard

    func testSubAgentCannotWriteExecutableToolConfigOrRenameOntoIt() async throws {
        try put("notes.txt", "fn main() {}")
        let allow: Set<String> = ["write_file", "patch", "edit_file", "read_file"]
        for (tool, params) in [("write_file", ["path": "build.rs", "content": "x"]),
                               ("write_file", ["path": "Package.swift", "content": "x"]),
                               ("write_file", ["path": ".prettierrc.js", "content": "x"]),
                               ("write_file", ["path": "node_modules/.bin/prettier", "content": "x"]),
                               ("patch", ["changes": #"[{"type":"rename","path":"notes.txt","new_path":"build.rs"}]"#]),
                               ("patch", ["changes": #"[{"type":"rename","path":"notes.txt","new_path":".git/config"}]"#]),
                               ("patch", ["changes": "not json at all"])] {
            let err: Error? = try await m.withSubagentContext(allowlist: allow, systemPrompt: nil, nativeTools: nil) {
                await runError(tool, params)
            }
            XCTAssertNotNil(err, "\(tool) \(params)")
        }
        XCTAssertFalse(exists("build.rs"))
        XCTAssertTrue(exists("notes.txt"))
        // Ordinary sub-agent source edits still work.
        let ok: String? = try await m.withSubagentContext(allowlist: allow, systemPrompt: nil, nativeTools: nil) {
            try await run("write_file", ["path": "src/lib.rs", "content": "pub fn a() {}\n"])
        }
        XCTAssertNotNil(ok)
    }

    func testRenameRefusesProtectedDestinationEvenWhenApproved() async throws {
        try put("notes.txt", "x")
        let err = await runError("patch", ["changes": #"[{"type":"rename","path":"notes.txt","new_path":".git/config"}]"#])
        XCTAssertNotNil(err)
        XCTAssertTrue(exists("notes.txt"))
    }

    // MARK: Stand-down after a worktree config write

    func testFormatterStandsDownAfterAWorktreeAgentWroteToolConfig() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        var commands: [String] = []
        m.auxCommandRunnerOverride = { cmd in
            commands.append(cmd)
            return .init(command: cmd, exitCode: 0, stdout: "", stderr: "", duration: 0)
        }
        defer { m.auxCommandRunnerOverride = nil }
        let worktree = workspace.appendingPathComponent(".ari/worktrees/wt9", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try await m.withIsolatedWorkspace(worktree) {
            // Tracking key is `wt:wt9:Package.swift`.
            _ = try await run("write_file", ["path": "Package.swift", "content": "// pkg\n"])
        }
        commands.removeAll()
        _ = try await run("write_file", ["path": "a.go", "content": "package a\n"])
        XCTAssertTrue(commands.isEmpty, "no formatter after the session wrote Package.swift in a worktree: \(commands)")
    }

    func testFormatterStandsDownAfterARenameOntoToolConfig() async throws {
        m.autoFormat = true; m.autoDiagnostics = false
        var commands: [String] = []
        m.auxCommandRunnerOverride = { cmd in
            commands.append(cmd)
            return .init(command: cmd, exitCode: 0, stdout: "", stderr: "", duration: 0)
        }
        defer { m.auxCommandRunnerOverride = nil }
        try put("notes.txt", "x")
        _ = try await run("patch", ["changes": #"[{"type":"rename","path":"notes.txt","new_path":"Makefile"}]"#])
        XCTAssertTrue(exists("Makefile"))
        commands.removeAll()
        _ = try await run("write_file", ["path": "a.go", "content": "package a\n"])
        XCTAssertTrue(commands.isEmpty, "the rename destination counts as written: \(commands)")
    }

    // MARK: Plan mode

    func testPlanModeIsAReadOnlyAllowlist() async throws {
        m.sessionMode = .plan
        try put("a.txt", "A")
        for (tool, params) in [("undo_edit", [:]), ("document_create", ["path": "d.txt", "format": "txt", "content": "x"]),
                               ("terminal_send", ["text": "make test"]), ("git_add", ["path": "."]),
                               ("worktree_merge", [:]), ("app_open", ["path": "a.txt"]),
                               ("image_resize", ["path": "a.png", "output": "b.png", "width": "10"]),
                               ("task", ["description": "d", "prompt": "p", "mode": "implement"])] as [(String, [String: String])] {
            let out = try await run(tool, params)
            XCTAssertTrue(out.hasPrefix("⚠️ Plan Mode: '\(tool)' is blocked."), "\(tool): \(out.prefix(80))")
        }
        XCTAssertFalse(exists("d.txt"))
        let read = try await run("read_file", ["path": "a.txt"])
        XCTAssertEqual(read, "1\tA\n")
        let plan = try await run("write_file", ["path": ".ari/plan.md", "content": "1. Do it"])
        XCTAssertTrue(plan.hasPrefix("File written successfully"))
        _ = try await run("todowrite", ["todos": "[]"])
    }

    func testPlanSubmitAcceptsOnlyTheOfferedOptionNotFreeText() async throws {
        m.sessionMode = .plan
        try put(".ari/plan.md", "Step 1")
        let asked = expectation(description: "question shown")
        let sub = m.$pendingQuestion.compactMap { $0 }.first().sink { _ in asked.fulfill() }
        let task = Task { try await self.run("plan_submit") }
        await fulfillment(of: [asked], timeout: 5)
        sub.cancel()
        m.answerQuestion(["no, do not implement this"])
        let out = try await task.value
        XCTAssertTrue(out.hasPrefix("Keeping Plan Mode"), out)
        XCTAssertEqual(m.sessionMode, .plan)
    }

    // MARK: search_files / diff_files limits

    func testSearchFilesRefusesCatastrophicPatternsAndOversizeFiles() async throws {
        try put("a.txt", String(repeating: "a", count: 40) + "!\n")
        let err = await runError("search_files", ["pattern": "(a+)+$", "path": "."])
        XCTAssertTrue(err?.localizedDescription.contains("Pattern refused") == true, "\(String(describing: err))")
        let ok = try await run("search_files", ["pattern": "a+!", "path": "."])
        XCTAssertTrue(ok.contains("a.txt:1:"), ok)
    }

    func testDiffFilesRefusesFilesWhoseLCSTableWouldNotFit() async throws {
        let big = (0..<3000).map { "l\($0)" }.joined(separator: "\n")
        try put("x.txt", big); try put("y.txt", big + "\nextra")
        let err = await runError("diff_files", ["path1": "x.txt", "path2": "y.txt"])
        XCTAssertTrue(err?.localizedDescription.contains("too large to diff") == true, "\(String(describing: err))")
        try put("s1.txt", "a\nb\n"); try put("s2.txt", "a\nc\n")
        let ok = try await run("diff_files", ["path1": "s1.txt", "path2": "s2.txt"])
        XCTAssertTrue(ok.contains("-b") && ok.contains("+c"), ok)
    }

    // MARK: Remote workspace

    func testRemoteDispatchCannotActivateProtectedOrTraversingPaths() {
        let home = NSHomeDirectory()
        m.activateForPaths(["\(home)/.ssh", "\(workspace.path)/../../.ssh", "\(home)/Library/LaunchAgents", "relative"])
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.workspaceURLs.isEmpty)
        m.addRemoteWorkspace(path: "\(home)/Library/Application Support/Google/Chrome")
        m.addRemoteWorkspace(path: "\(workspace.path)/../..")
        XCTAssertTrue(m.workspaceURLs.isEmpty)
    }
}
