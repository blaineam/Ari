//
//  CodeSessionSandboxAndCredentialTests.swift
//  AriTests
//
//  The Code Session sandbox policy (modes, seatbelt profile and argv wrapping),
//  Git host detection / URL rewriting / credential store (in-memory under XCTest,
//  never the real keychain), the sidebar tab and terminal stores, and the
//  MCPManager server registry against a stubbed transport.
//

import XCTest
@testable import Ari

// MARK: - Sandbox

@MainActor
final class CodeSessionSandboxTests: XCTestCase {

    private var savedMode: String?
    private let modeKey = "CodeSession_SandboxMode"

    override func setUp() async throws {
        try await super.setUp()
        savedMode = UserDefaults.standard.string(forKey: modeKey)
    }

    override func tearDown() async throws {
        if let savedMode { UserDefaults.standard.set(savedMode, forKey: modeKey) }
        else { UserDefaults.standard.removeObject(forKey: modeKey) }
        try await super.tearDown()
    }

    func testModesHaveStableIdentifiersAndCopy() {
        XCTAssertEqual(CodeSessionSandboxMode.allCases.map(\.rawValue), ["localStrict", "extended"])
        XCTAssertEqual(CodeSessionSandboxMode.localStrict.id, "localStrict")
        XCTAssertEqual(CodeSessionSandboxMode.localStrict.title, "Local Sandbox")
        XCTAssertEqual(CodeSessionSandboxMode.extended.title, "Extended (Shell Helper)")
        XCTAssertTrue(CodeSessionSandboxMode.localStrict.subtitle.contains("Shell Helper"))
        XCTAssertTrue(CodeSessionSandboxMode.extended.subtitle.contains("Setup Shell Helper now"))
    }

    func testPolicyDefaultsToLocalStrictAndRoundTrips() {
        UserDefaults.standard.removeObject(forKey: modeKey)
        XCTAssertEqual(CodeSessionSandboxPolicy.mode, .localStrict)
        XCTAssertTrue(CodeSessionSandboxPolicy.prefersSeatbeltShell)
        XCTAssertFalse(CodeSessionSandboxPolicy.allowsShellHelper)

        CodeSessionSandboxPolicy.mode = .extended
        XCTAssertEqual(UserDefaults.standard.string(forKey: modeKey), "extended")
        XCTAssertEqual(CodeSessionSandboxPolicy.mode, .extended)
        XCTAssertTrue(CodeSessionSandboxPolicy.allowsShellHelper)
        XCTAssertFalse(CodeSessionSandboxPolicy.prefersSeatbeltShell)

        UserDefaults.standard.set("somethingElse", forKey: modeKey)
        XCTAssertEqual(CodeSessionSandboxPolicy.mode, .localStrict, "unknown stored values fall back to the strict mode")
    }

    func testSeatbeltProfileConfinesWritesToTheWorkspace() {
        let profile = WorkspaceSeatbelt.profile(workspaceRoot: "/tmp/my project")
        XCTAssertTrue(profile.hasPrefix("(version 1)\n(deny default)"), "default-deny")
        XCTAssertTrue(profile.contains("(allow file-read*)"))
        XCTAssertTrue(profile.contains("(subpath \"/private/tmp/my project\")") || profile.contains("(subpath \"/tmp/my project\")"),
                      "workspace root (symlink-resolved) is writable")
        XCTAssertTrue(profile.contains("(literal \"/dev/null\")"), "2>/dev/null must keep working")
        XCTAssertTrue(profile.contains("(allow network-outbound (remote ip)"), "TCP/UDP out; unix sockets such as ssh-agent are not reachable (round 7)")
        // The only broad write rule is the one carrying the subpath list.
        XCTAssertEqual(profile.components(separatedBy: "(allow file-write*").count - 1, 2)
        XCTAssertFalse(profile.contains("(allow file-write*)\n"), "never an unscoped write allow")
    }

    func testSeatbeltEscapesQuotesAndBackslashesInPaths() {
        let profile = WorkspaceSeatbelt.profile(workspaceRoot: "/tmp/we\"ird\\dir")
        XCTAssertTrue(profile.contains("we\\\"ird\\\\dir"), "the path cannot break out of the Scheme string literal")
        XCTAssertFalse(profile.contains("we\"ird"))
    }

    func testProcessArgumentsWrapTheCommandInTheProfileAndCdIntoTheWorkspace() throws {
        guard let wrapped = WorkspaceSeatbelt.processArguments(workspaceRoot: "/tmp/it's here", command: "echo hi") else {
            XCTAssertFalse(WorkspaceSeatbelt.isAvailable, "nil only when sandbox-exec is missing (iOS simulator)")
            XCTAssertNil(WorkspaceSeatbelt.sandboxExecURL)
            return
        }
        XCTAssertTrue(WorkspaceSeatbelt.isAvailable)
        XCTAssertEqual(wrapped.arguments[0], "-p")
        XCTAssertEqual(wrapped.arguments[1], WorkspaceSeatbelt.profile(workspaceRoot: "/tmp/it's here"))
        XCTAssertEqual(Array(wrapped.arguments[2...3]), ["/bin/zsh", "-c"], "no login shell inside the profile: it would read the user's rc files")
        XCTAssertTrue(wrapped.arguments[4].hasPrefix("cd '/tmp/it'\\''s here' || exit 1; "), "single quotes in the path are escaped")
        XCTAssertTrue(wrapped.arguments[4].hasSuffix("; echo hi"))
    }
}

// MARK: - Git hosts and credentials

@MainActor
final class GitCredentialStoreTests: XCTestCase {

    private let store = GitCredentialStore.shared
    private var hosts: [String] = []
    private var repoPaths: [String] = []

    override func tearDown() async throws {
        for h in hosts { try? store.deleteToken(host: h) }
        for p in repoPaths { store.setSSHKeyId(nil, forRepoPath: p) }
        try await super.tearDown()
    }

    private func host(_ s: String) -> String { hosts.append(s); return s }

    func testHostDetectionAndTokenUsernames() {
        XCTAssertEqual(GitHostKind.detect(host: "github.com"), .github)
        XCTAssertEqual(GitHostKind.detect(host: "GitLab.example.org"), .gitlab)
        XCTAssertEqual(GitHostKind.detect(host: "bitbucket.org"), .bitbucket)
        XCTAssertEqual(GitHostKind.detect(host: "codeberg.org"), .gitea)
        XCTAssertEqual(GitHostKind.detect(host: "my-gitea.lan"), .gitea)
        XCTAssertEqual(GitHostKind.detect(host: "git.corp.example"), .other)
        XCTAssertEqual(GitHostKind.allCases.map(\.displayName), ["GitHub", "GitLab", "Bitbucket", "Gitea", "Other"])
        XCTAssertEqual(GitHostKind.bitbucket.tokenUsername, "x-token-auth")
        for kind in GitHostKind.allCases where kind != .bitbucket { XCTAssertEqual(kind.tokenUsername, "oauth2") }
        XCTAssertEqual(GitHostKind.github.id, "github")
    }

    func testSSHRemoteDetectionAndHostExtraction() {
        XCTAssertTrue(GitCredentialStore.isSSHRemote("git@github.com:me/repo.git"))
        XCTAssertTrue(GitCredentialStore.isSSHRemote("  ssh://git@host/me/repo.git\n"))
        XCTAssertFalse(GitCredentialStore.isSSHRemote("https://github.com/me/repo.git"))

        XCTAssertEqual(GitCredentialStore.host(for: "git@github.com:me/repo.git"), "github.com")
        XCTAssertEqual(GitCredentialStore.host(for: "https://gitlab.com/me/repo.git"), "gitlab.com")
        XCTAssertEqual(GitCredentialStore.host(for: "ssh://git@host.example:2222/me/repo.git"), "host.example")
        XCTAssertNil(GitCredentialStore.host(for: "git@:repo"), "empty host")
        XCTAssertNil(GitCredentialStore.host(for: "git@nocolon"))
        XCTAssertNil(GitCredentialStore.host(for: "not a url"))
    }

    func testTokenRoundTripListAndDelete() throws {
        let h1 = host("zz-test-one.example"), h2 = host("zz-test-two.example")
        let before = store.changeToken
        try store.setToken("tok-1", host: h1)
        try store.setToken("tok-2", host: h2)
        XCTAssertEqual(store.token(host: h1), "tok-1")
        XCTAssertEqual(store.token(host: h2), "tok-2")
        XCTAssertGreaterThan(store.changeToken, before, "observers are told about changes")
        XCTAssertTrue(store.storedHosts().contains(h1) && store.storedHosts().contains(h2))
        XCTAssertEqual(store.storedHosts(), store.storedHosts().sorted())

        try store.setToken("tok-1b", host: h1)
        XCTAssertEqual(store.token(host: h1), "tok-1b", "overwrite")

        try store.deleteToken(host: h1)
        XCTAssertNil(store.token(host: h1))
        XCTAssertFalse(store.storedHosts().contains(h1))
        XCTAssertEqual(store.token(host: h2), "tok-2")
    }

    func testEmptyTokenDeletesTheEntry() throws {
        let h = host("zz-empty.example")
        try store.setToken("abc", host: h)
        try store.setToken("", host: h)
        XCTAssertNil(store.token(host: h))
    }

    func testHTTPSURLsGetTheTokenEmbeddedPercentEncoded() throws {
        let gh = host("github.com"), bb = host("bitbucket.org")
        let saved = (store.token(host: gh), store.token(host: bb))
        defer {
            if let t = saved.0 { try? store.setToken(t, host: gh) }
            if let t = saved.1 { try? store.setToken(t, host: bb) }
        }
        try store.setToken("p@ss/w:rd", host: gh)
        try store.setToken("bbtok", host: bb)

        let rewritten = try XCTUnwrap(store.httpsURLWithToken(for: "https://github.com/me/repo.git"))
        let comps = try XCTUnwrap(URLComponents(string: rewritten))
        XCTAssertEqual(comps.user, "oauth2")
        XCTAssertEqual(comps.password, "p@ss/w:rd", "the token must survive a round trip through the URL exactly once-encoded")
        XCTAssertFalse(comps.percentEncodedPassword?.contains("@") ?? true)
        XCTAssertFalse(comps.percentEncodedPassword?.contains("/") ?? true)
        XCTAssertFalse(comps.percentEncodedPassword?.contains("%25") ?? true, "no double encoding")
        XCTAssertEqual(comps.path, "/me/repo.git")
        XCTAssertEqual(URLComponents(string: try XCTUnwrap(store.httpsURLWithToken(for: "https://bitbucket.org/x/y")))?.user, "x-token-auth")
        // A PAT is never sent over plain http to a public host (an on-path device reads it,
        // and a remote URL is repository configuration an agent or a clone can set).
        XCTAssertNil(store.httpsURLWithToken(for: "http://bitbucket.org/x/y"))
        XCTAssertNil(store.httpsURLWithToken(for: "http://github.com/me/repo.git"))

        XCTAssertNil(store.httpsURLWithToken(for: "https://gitlab.no-token.example/x"), "no stored token: leave the URL alone")
        XCTAssertNil(store.httpsURLWithToken(for: "git@github.com:me/repo.git"), "ssh remotes are never rewritten")
        XCTAssertNil(store.httpsURLWithToken(for: "ftp://github.com/x"))
        XCTAssertNil(store.httpsURLWithToken(for: "::not a url::"))
    }

    func testSSHKeyPinPerRepo() {
        let path = "/tmp/zz-pin-\(UUID().uuidString)"
        repoPaths.append(path)
        XCTAssertNil(store.sshKeyId(forRepoPath: path))
        let id = UUID()
        let before = store.changeToken
        store.setSSHKeyId(id, forRepoPath: path)
        XCTAssertEqual(store.sshKeyId(forRepoPath: path), id)
        XCTAssertGreaterThan(store.changeToken, before)
        store.setSSHKeyId(nil, forRepoPath: path)
        XCTAssertNil(store.sshKeyId(forRepoPath: path))
    }

    func testIdentitySnapshotCompleteness() {
        XCTAssertTrue(GitIdentitySnapshot(name: "A", email: "a@b.c").isComplete)
        XCTAssertFalse(GitIdentitySnapshot(name: "", email: "a@b.c").isComplete)
        XCTAssertFalse(GitIdentitySnapshot(name: "A", email: "").isComplete)
        let identity = GitIdentityStore.shared
        XCTAssertEqual(identity.snapshot.name, identity.trimmedName)
        XCTAssertEqual(identity.isComplete, !identity.trimmedName.isEmpty && !identity.trimmedEmail.isEmpty)
    }
}

// MARK: - Sidebar stores

@MainActor
final class CodeSessionSidebarModelTests: XCTestCase {

    func testSectionMetadata() {
        XCTAssertEqual(CodeSessionSidebarSection.allCases.map(\.title), ["Browser", "Terminal", "Activity"])
        XCTAssertEqual(CodeSessionSidebarSection.allCases.map(\.icon), ["safari", "terminal", "list.bullet.rectangle"])
        XCTAssertEqual(CodeSessionSidebarSection.browser.id, "browser")
        _ = CodeSessionSidebarSection.allCases.map(\.accent)
    }

    func testShowAndSplitRules() {
        let model = CodeSessionSidebarModel.shared
        let (s0, p0) = (model.section, model.splitSection)
        defer { model.section = s0; model.splitSection = p0 }
        model.splitSection = nil

        model.show(.terminal)
        XCTAssertEqual(model.section, .terminal)
        model.toggleSplit(.browser)
        XCTAssertEqual(model.splitSection, .browser)
        model.toggleSplit(.browser)
        XCTAssertNil(model.splitSection, "toggling the same section twice clears the split")
        model.toggleSplit(.terminal)
        XCTAssertNil(model.splitSection, "cannot split a section against itself")
        model.toggleSplit(.activity)
        model.show(.activity)
        XCTAssertNil(model.splitSection, "picking the split section as the main one clears the split")

        model.focusTerminal(); XCTAssertEqual(model.section, .terminal)
        model.focusBrowser(); XCTAssertEqual(model.section, .browser)
        model.focusActivity(); XCTAssertEqual(model.section, .activity)
        XCTAssertTrue(model.isSidebarVisible)
        XCTAssertTrue(model.browsers === BrowserTabStore.shared)
        XCTAssertTrue(model.terminals === TerminalSessionStore.shared)
    }

    func testBrowserTabsAddSelectAndClose() {
        let store = BrowserTabStore.shared
        let baseline = store.tabs.map(\.id)
        let primary = store.tabs[0]
        XCTAssertTrue(primary.manager.isPrimary)
        let selectedBefore = store.selectedID
        defer { for t in store.tabs where !baseline.contains(t.id) { store.closeTab(t.id) }; store.selectedID = selectedBefore }

        let a = store.addTab(), b = store.addTab()
        XCTAssertEqual(store.selectedID, b.id, "a new tab becomes selected")
        XCTAssertEqual(a.title, "New Tab")
        XCTAssertFalse(a.manager.isPrimary)
        XCTAssertEqual(store.selected?.id, b.id)

        store.select(a.id)
        XCTAssertEqual(store.selected?.id, a.id)

        store.closeTab(a.id)
        XCTAssertFalse(store.tabs.contains { $0.id == a.id })
        XCTAssertNotNil(store.selected, "selection moves to a neighbour")
        XCTAssertTrue(store.tabs.contains { $0.id == store.selectedID })

        // The primary agent tab can never be closed, only deselected.
        store.select(primary.id)
        store.closeTab(primary.id)
        XCTAssertTrue(store.tabs.contains { $0.id == primary.id })
        XCTAssertNotEqual(store.selectedID, primary.id, "selection hops off the primary when closing is attempted")

        store.closeTab(UUID())   // unknown id: no crash, no change
        store.closeTab(b.id)
    }

    func testClosingTheOnlyTabIsANoOp() {
        let store = BrowserTabStore.shared
        guard store.tabs.count == 1 else { return }
        store.closeTab(store.tabs[0].id)
        XCTAssertEqual(store.tabs.count, 1)
    }

    func testTerminalSessionsAddSelectAndClose() {
        let store = TerminalSessionStore.shared
        let baseline = store.sessions.map(\.id)
        let primary = store.sessions[0]
        XCTAssertEqual(primary.title, "Agent")   // the log console run_command streams into
        XCTAssertTrue(primary.console === TerminalConsole.shared)
        let selectedBefore = store.selectedID
        defer { for s in store.sessions where !baseline.contains(s.id) { store.closeSession(s.id) }; store.selectedID = selectedBefore }

        let a = store.addSession()
        XCTAssertEqual(store.selectedID, a.id)
        XCTAssertTrue(a.title.hasPrefix("Terminal "), a.title)
        XCTAssertFalse(a.console === TerminalConsole.shared)
        XCTAssertEqual(store.selected?.id, a.id)

        store.select(primary.id)
        store.closeSession(primary.id)
        XCTAssertTrue(store.sessions.contains { $0.id == primary.id }, "the agent's session is kept")
        XCTAssertEqual(store.selectedID, a.id)

        store.closeSession(UUID())
        store.closeSession(a.id)
        XCTAssertFalse(store.sessions.contains { $0.id == a.id })
        XCTAssertNotNil(store.selected)
    }
}

// MARK: - MCPManager

@MainActor
final class MCPManagerTests: XCTestCase {

    private var storageKey: String!
    private var manager: MCPManager!
    private var created: [MCPServerConfig] = []

    override func setUp() async throws {
        try await super.setUp()
        StubURLProtocol.reset()
        storageKey = "MCPManagerTests-\(UUID().uuidString)"
        manager = makeManager()
        StubURLProtocol.handler = { _, body in
            let msg = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let id = msg["id"] ?? NSNull()
            func rpc(_ r: Any) -> Data { try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": r]) }
            switch msg["method"] as? String {
            case "initialize": return (200, [:], rpc(["serverInfo": ["name": "s", "version": "1"], "capabilities": ["tools": [:]]]))
            case "notifications/initialized": return (202, [:], Data())
            case "tools/list":
                return (200, [:], rpc(["tools": [["name": "lookup", "description": "Find a thing",
                                                  "inputSchema": ["type": "object", "required": ["q"],
                                                                  "properties": ["q": ["type": "string", "description": "the query"],
                                                                                 "n": ["type": "integer"]]]]]]))
            case "tools/call": return (200, [:], rpc(["isError": false, "content": [["type": "text", "text": "found"]]]))
            default: return (200, [:], rpc([:]))
            }
        }
    }

    override func tearDown() async throws {
        await manager.disconnectAll()
        for c in created { KeychainManager.shared.delete(forKey: KeychainManager.mcpAuthTokenPrefix + c.id.uuidString) }
        UserDefaults.standard.removeObject(forKey: storageKey)
        StubURLProtocol.reset()
        try await super.tearDown()
    }

    private func makeManager() -> MCPManager {
        let m = MCPManager(storageKey: storageKey)
        m.clientFactory = { MCPClient(config: $0, urlSessionConfiguration: StubURLProtocol.configuration()) }
        return m
    }

    private func config(_ name: String, token: String? = nil, enabled: Bool = true) -> MCPServerConfig {
        var c = MCPServerConfig(name: name, endpoint: URL(string: "https://\(name.lowercased()).mcp.test/mcp")!, authToken: token)
        c.isEnabled = enabled
        created.append(c)
        return c
    }

    func testAddUpdateAndRemoveServersPersistWithoutTheToken() throws {
        let a = config("Alpha", token: "secret-a"), b = config("Beta")
        manager.addServer(a)
        manager.addServer(b)
        XCTAssertEqual(manager.servers.map(\.name), ["Alpha", "Beta"])

        let raw = try XCTUnwrap(UserDefaults.standard.data(forKey: storageKey))
        let onDisk = try JSONDecoder().decode([MCPServerConfig].self, from: raw)
        XCTAssertEqual(onDisk.map(\.name), ["Alpha", "Beta"])
        XCTAssertTrue(onDisk.allSatisfy { $0.authToken == nil }, "tokens never reach UserDefaults")
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("secret-a"))
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.mcpAuthTokenPrefix + a.id.uuidString), "secret-a")

        var renamed = a; renamed.name = "Alpha 2"; renamed.authToken = nil
        manager.updateServer(renamed)
        XCTAssertEqual(manager.servers[0].name, "Alpha 2")
        XCTAssertNil(KeychainManager.shared.getString(forKey: KeychainManager.mcpAuthTokenPrefix + a.id.uuidString),
                     "clearing the token removes it from the keychain")
        manager.updateServer(config("Unknown"))   // not in list: ignored
        XCTAssertEqual(manager.servers.count, 2)

        manager.removeServer(b)
        XCTAssertEqual(manager.servers.map(\.name), ["Alpha 2"])
        manager.removeServer(at: IndexSet(integer: 0))
        XCTAssertTrue(manager.servers.isEmpty)
    }

    func testServersAndTokensReloadOnNextLaunch() {
        let a = config("Persisted", token: "tok-p")
        manager.addServer(a)
        let relaunched = makeManager()
        XCTAssertEqual(relaunched.servers.map(\.id), [a.id])
        XCTAssertEqual(relaunched.servers.first?.authToken, "tok-p", "the token is restored from the keychain")
    }

    func testConnectDiscoversToolsAndBuildsThePromptAddition() async throws {
        let a = config("Alpha")
        manager.addServer(a)
        XCTAssertEqual(manager.connectionState(for: a.id), .disconnected)
        XCTAssertNil(manager.toolSystemPromptAddition(), "no tools yet")

        await manager.connect(to: a.id)
        XCTAssertEqual(manager.connectionState(for: a.id), .connected)
        XCTAssertNotNil(manager.servers[0].lastConnected)
        XCTAssertEqual(manager.allTools.map(\.tool.name), ["lookup"])
        XCTAssertEqual(manager.allTools.first?.serverName, "Alpha")
        XCTAssertEqual(manager.allTools.first?.id, "\(a.id):lookup")

        let prompt = try XCTUnwrap(manager.toolSystemPromptAddition())
        XCTAssertTrue(prompt.contains("**lookup** (Alpha): Find a thing"), prompt)
        XCTAssertTrue(prompt.contains("`q`: string (required) — the query"), prompt)
        XCTAssertTrue(prompt.contains("`n`: integer"), prompt)
        XCTAssertFalse(prompt.contains("`n`: integer (required)"))
        XCTAssertTrue(prompt.contains("mcp:<tool_name>"))

        let result = try await manager.callTool(serverID: a.id, toolName: "lookup", arguments: ["q": "x"])
        XCTAssertEqual(result.content.first?.textValue, "found")

        await manager.disconnect(from: a.id)
        XCTAssertEqual(manager.connectionState(for: a.id), .disconnected)
        XCTAssertTrue(manager.allTools.isEmpty)
        do { _ = try await manager.callTool(serverID: a.id, toolName: "lookup", arguments: [:]); XCTFail("must refuse when not connected") }
        catch {
            guard case .invalidResponse? = error as? MCPError else { return XCTFail("unexpected \(error)") }
        }
    }

    func testConnectAllSkipsDisabledServersAndRemovalDisconnects() async {
        let on = config("On"), off = config("Off", enabled: false)
        manager.addServer(on); manager.addServer(off)
        await manager.connectAll()
        XCTAssertEqual(manager.connectionState(for: on.id), .connected)
        XCTAssertEqual(manager.connectionState(for: off.id), .disconnected)
        XCTAssertEqual(manager.allTools.count, 1)

        manager.removeServer(on)
        XCTAssertNil(manager.clients[on.id])
        XCTAssertTrue(manager.allTools.isEmpty)

        await manager.connect(to: UUID())   // unknown id: no-op
        XCTAssertTrue(manager.clients.isEmpty)
    }

    func testFailedConnectionLeavesTheServerDisconnected() async {
        StubURLProtocol.handler = { _, _ in throw URLError(.cannotConnectToHost) }
        let a = config("Down")
        manager.addServer(a)
        await manager.connect(to: a.id)
        XCTAssertNotEqual(manager.connectionState(for: a.id), .connected)
        XCTAssertNil(manager.servers[0].lastConnected)
        XCTAssertTrue(manager.allTools.isEmpty)
    }

    func testDisconnectAllClearsEveryClient() async {
        let a = config("A1"), b = config("B1")
        manager.addServer(a); manager.addServer(b)
        await manager.connectAll()
        XCTAssertEqual(manager.clients.count, 2)
        XCTAssertEqual(manager.allTools.count, 1, "both stubs offer `lookup`: the server configured first keeps the name")
        await manager.disconnectAll()
        XCTAssertTrue(manager.clients.isEmpty)
        XCTAssertTrue(manager.allTools.isEmpty)
    }
}
