//
//  CodeSessionLifecycleTests.swift
//  AriTests
//
//  Workspace lifecycle on CodeSessionManager: adding / removing a workspace for
//  a conversation (security-scoped bookmark persisted per conversation), switching
//  conversations restores or clears the session, remote dispatch activation via
//  stored bookmarks, and the guard that stops UI navigation from tearing down a
//  remote dispatch. Real bookmarks on throwaway temp directories, in-memory
//  conversations on the shared ChatModel (removed again in tearDown).
//

import XCTest
@testable import Ari

@MainActor
final class CodeSessionLifecycleTests: CodeSessionManagerTestCase {

    private var addedConversations: [UUID] = []
    private var addedDefaultsKeys: [String] = []
    private var savedRemoteDevice: String?

    override func setUp() async throws {
        try await super.setUp()
        savedRemoteDevice = m.remoteDispatchSourceDeviceID
        m.remoteDispatchSourceDeviceID = nil
        // Pruning removes `.ari` worktrees on deactivate; keep it off for determinism.
        UserDefaults.standard.set(false, forKey: SubAgentPreferences.pruneOnDeactivateKey)
    }

    override func tearDown() async throws {
        m.remoteDispatchSourceDeviceID = savedRemoteDevice
        let defaults = UserDefaults.standard
        UserDefaults.standard.removeObject(forKey: SubAgentPreferences.pruneOnDeactivateKey)
        for id in addedConversations {
            ChatModel.shared.conversations.removeAll { $0.id == id }
            for key in defaults.dictionaryRepresentation().keys where key.contains(id.uuidString) { defaults.removeObject(forKey: key) }
        }
        for key in addedDefaultsKeys { defaults.removeObject(forKey: key) }
        try await super.tearDown()
    }

    private func newConversation() -> Conversation {
        let conv = Conversation()
        ChatModel.shared.conversations.insert(conv, at: 0)
        addedConversations.append(conv.id)
        return conv
    }

    private func stored(_ id: UUID) -> Conversation? { ChatModel.shared.conversations.first { $0.id == id } }

    private func makeDir(_ name: String) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private func storeBookmark(for dir: URL) throws {
        let key = "CodeSession_Bookmark_TEST-\(UUID().uuidString)"
        addedDefaultsKeys.append(key)
        UserDefaults.standard.set(try dir.bookmarkData(), forKey: key)
    }

    // MARK: addWorkspace / removeWorkspace / deactivate

    func testAddWorkspaceActivatesPersistsAndRejectsDuplicates() throws {
        install([])
        let conv = newConversation()
        let dir = try makeDir("proj-a")

        m.addWorkspace(dir, for: conv.id, chatModel: ChatModel.shared)

        XCTAssertTrue(m.isActive)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [dir.path])
        XCTAssertEqual(m.activeConversationID, conv.id)
        let persisted = try XCTUnwrap(stored(conv.id))
        XCTAssertEqual(persisted.codeSessionWorkspacePaths, [dir.path])
        XCTAssertTrue(persisted.codeSessionIsActive)
        XCTAssertTrue(m.workspaceFeedback?.message.hasPrefix("Added workspace: proj-a") == true, m.workspaceFeedback?.message ?? "nil")
        XCTAssertNotNil(UserDefaults.standard.dictionaryRepresentation().keys.first {
            $0.hasPrefix("CodeSession_Bookmark_\(conv.id.uuidString)")
        }, "a per-conversation bookmark is stored")

        m.addWorkspace(dir, for: conv.id, chatModel: ChatModel.shared)
        XCTAssertEqual(m.workspaceURLs.count, 1, "no duplicates")
        XCTAssertEqual(m.workspaceFeedback?.message, "Workspace already added: proj-a")
        XCTAssertEqual(m.workspaceFeedback?.isError, false)
    }

    func testRemoveWorkspaceClearsBookmarkAndDeactivatesWhenEmpty() throws {
        install([])
        let conv = newConversation()
        let a = try makeDir("a"), b = try makeDir("b")
        m.addWorkspace(a, for: conv.id, chatModel: ChatModel.shared)
        m.addWorkspace(b, for: conv.id, chatModel: ChatModel.shared)
        XCTAssertEqual(stored(conv.id)?.codeSessionWorkspacePaths, [a.path, b.path])

        m.removeWorkspace(a, chatModel: ChatModel.shared)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [b.path])
        XCTAssertTrue(m.isActive, "still one workspace left")
        XCTAssertEqual(stored(conv.id)?.codeSessionWorkspacePaths, [b.path])
        XCTAssertEqual(m.workspaceFeedback?.message, "Removed workspace: a")
        let bookmarkKeys = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("CodeSession_Bookmark_\(conv.id.uuidString)") }
        XCTAssertEqual(bookmarkKeys.count, 1, "only b's bookmark remains")

        m.removeWorkspace(b, chatModel: ChatModel.shared)
        XCTAssertTrue(m.workspaceURLs.isEmpty)
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(stored(conv.id)?.codeSessionIsActive, false)
    }

    func testDeactivateWorkspaceClearsRemoteStateAndPersistsInactive() throws {
        install([])
        let conv = newConversation()
        m.addWorkspace(try makeDir("p"), for: conv.id, chatModel: ChatModel.shared)
        m.remoteDispatchSourceDeviceID = "device-1"
        m.pendingRemoteApprovalID = UUID()

        m.deactivateWorkspace(chatModel: ChatModel.shared)

        XCTAssertFalse(m.isActive)
        XCTAssertNil(m.remoteDispatchSourceDeviceID)
        XCTAssertNil(m.pendingRemoteApprovalID)
        XCTAssertTrue(m.pendingToolCalls.isEmpty)
        XCTAssertEqual(m.workspaceFeedback?.message, "Code session deactivated")
        XCTAssertEqual(stored(conv.id)?.codeSessionIsActive, false)
        XCTAssertEqual(stored(conv.id)?.codeSessionWorkspacePaths.count, 1, "paths are kept so it can be re-activated")
    }

    func testSetupShellHelperReportsFailureOnIOS() async {
        await m.setupShellHelper()
        XCTAssertEqual(m.workspaceFeedback?.isError, true)
        XCTAssertTrue(m.workspaceFeedback?.message.hasPrefix("Shell setup failed:") == true, m.workspaceFeedback?.message ?? "nil")
        m.refreshShellHelperStatus()
        XCTAssertFalse(m.isShellHelperInstalled)
    }

    // MARK: switchToConversation

    func testSwitchToConversationRestoresWorkspaceFromItsBookmark() throws {
        install([])
        let conv = newConversation()
        let dir = try makeDir("restore-me")
        m.addWorkspace(dir, for: conv.id, chatModel: ChatModel.shared)
        let saved = try XCTUnwrap(stored(conv.id))

        m.switchToConversation(nil)
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.workspaceURLs.isEmpty)
        XCTAssertNil(m.activeConversationID)

        m.switchToConversation(saved)
        XCTAssertEqual(m.activeConversationID, conv.id)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [dir.path])
        XCTAssertTrue(m.isActive, "flag set + bookmark present on this device")
    }

    func testSwitchToConversationWithoutBookmarkShowsPathsButStaysInactive() throws {
        install([])
        var conv = Conversation()
        conv.codeSessionWorkspacePaths = ["/nonexistent/remote-only"]
        conv.codeSessionIsActive = true   // set by a different device's dispatch

        m.switchToConversation(conv)

        XCTAssertEqual(m.workspaceURLs.map(\.path), ["/nonexistent/remote-only"])
        XCTAssertFalse(m.isActive, "no local bookmark proves the session was not started on this device")
        XCTAssertEqual(m.activeConversationID, conv.id)
    }

    func testSwitchToConversationClearsTransientState() throws {
        install([try makeDir("old")])
        m.pendingToolCalls = [ToolCall(tool: "read_file", parameters: [:])]
        m.isExecutingTool = true
        m.switchToConversation(Conversation())
        XCTAssertTrue(m.pendingToolCalls.isEmpty)
        XCTAssertFalse(m.isExecutingTool)
        XCTAssertFalse(m.isActive)
    }

    func testSwitchToConversationIsSkippedWhileRemoteDispatchRuns() throws {
        let dir = try makeDir("keep")
        install([dir])
        let before = m.activeConversationID
        m.remoteDispatchSourceDeviceID = "phone"
        m.switchToConversation(nil)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [dir.path], "navigation must not tear down a dispatch's workspace")
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(m.activeConversationID, before)
    }

    func testSwitchRestoresViaLegacySingleBookmarkKey() throws {
        install([])
        let dir = try makeDir("legacy")
        var conv = Conversation()
        conv.codeSessionWorkspacePaths = [dir.path]
        conv.codeSessionIsActive = true
        let key = "CodeSession_Bookmark_\(conv.id.uuidString)"
        addedConversations.append(conv.id)
        UserDefaults.standard.set(try dir.bookmarkData(), forKey: key)

        m.switchToConversation(conv)
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [dir.path])
    }

    func testSwitchWithGarbageBookmarkKeepsPathButIsInactive() throws {
        install([])
        var conv = Conversation()
        conv.codeSessionWorkspacePaths = ["/tmp/garbage-bookmark"]
        conv.codeSessionIsActive = true
        addedConversations.append(conv.id)
        UserDefaults.standard.set(Data("not a bookmark".utf8), forKey: "CodeSession_Bookmark_\(conv.id.uuidString)")
        m.switchToConversation(conv)
        XCTAssertEqual(m.workspaceURLs.map(\.path), ["/tmp/garbage-bookmark"])
        XCTAssertFalse(m.isActive)
    }

    // MARK: Remote dispatch activation

    func testActivateForPathsResolvesStoredBookmarksAndDropsUnknownPaths() throws {
        let known = try makeDir("known")
        try storeBookmark(for: known)
        m.activateForPaths([known.path, "/definitely/not/accessible"])

        XCTAssertEqual(m.workspaceURLs.map(\.path), [known.path])
        XCTAssertTrue(m.isActive)
        XCTAssertFalse(m.isExecutingTool)
        XCTAssertTrue(m.pendingToolCalls.isEmpty)
    }

    func testActivateForPathsWithNoAccessibleWorkspaceIsInactive() {
        m.activateForPaths(["/nowhere/at/all"])
        XCTAssertTrue(m.workspaceURLs.isEmpty)
        XCTAssertFalse(m.isActive)
    }

    func testActivatedRemoteWorkspaceServesFileTools() async throws {
        let known = try makeDir("served")
        try storeBookmark(for: known)
        try "hello remote\n".write(to: known.appendingPathComponent("r.txt"), atomically: true, encoding: .utf8)
        m.activateForPaths([known.path])
        let out = try await run("read_file", ["path": "r.txt"])
        XCTAssertTrue(out.contains("hello remote"), out)
    }

    func testAddRemoteWorkspaceViaBookmarkSkipsDuplicatesAndUnknownPaths() throws {
        install([])
        let dir = try makeDir("added-remote")
        try storeBookmark(for: dir)

        m.addRemoteWorkspace(path: dir.path)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [dir.path])
        XCTAssertTrue(m.isActive)

        m.addRemoteWorkspace(path: dir.path)
        XCTAssertEqual(m.workspaceURLs.count, 1, "already active: no duplicate")

        m.addRemoteWorkspace(path: "/no/access/here")
        XCTAssertEqual(m.workspaceURLs.count, 1, "no bookmark and no browsable root: refused")
    }
}

extension CodeSessionLifecycleTests {
    func testSiblingWorkspacesKeepSeparateBookmarksAndLegacyTruncatedKeysStillRestore() throws {
        install([])
        let conv = newConversation()
        let a = try makeDir("shared-parent-folder-alpha"), b = try makeDir("shared-parent-folder-beta")
        m.addWorkspace(a, for: conv.id, chatModel: ChatModel.shared)
        m.addWorkspace(b, for: conv.id, chatModel: ChatModel.shared)
        let keys = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("CodeSession_Bookmark_\(conv.id.uuidString)") }
        XCTAssertEqual(keys.count, 2, "siblings must not share a bookmark slot")

        // A session saved by an older build used a 20-character path hash for its key.
        let old = try makeDir("old-build-workspace")
        var legacy = Conversation()
        legacy.codeSessionWorkspacePaths = [old.path]
        legacy.codeSessionIsActive = true
        addedConversations.append(legacy.id)
        let prefix = old.path.data(using: .utf8)!.base64EncodedString().prefix(20)
        UserDefaults.standard.set(try old.bookmarkData(), forKey: "CodeSession_Bookmark_\(legacy.id.uuidString)_\(prefix)")
        m.switchToConversation(legacy)
        XCTAssertTrue(m.isActive, "the truncated-key bookmark is still honoured for its own folder")
        XCTAssertEqual(m.workspaceURLs.map(\.path), [old.path])
    }
}
