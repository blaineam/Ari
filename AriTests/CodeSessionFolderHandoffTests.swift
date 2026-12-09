//
//  CodeSessionFolderHandoffTests.swift
//  AriTests
//
//  A folder handed over by another app (ari://code-session?folder=…, the
//  "Open Folder in Code Session" intent — what Enter Space's file browser
//  sends) becomes the workspace of a NEW Code Session, or is refused with a
//  reason the user can act on. Everything runs on throwaway temp directories
//  and conversations on the shared ChatModel (removed again in tearDown).
//

import XCTest
@testable import Ari

final class FolderHandoffValidationTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderHandoffValidationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // An unreadable directory cannot be removed until it is readable again.
        if let root { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("locked").path) }
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    func testAReadableFolderIsAcceptedAndStandardised() throws {
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let messy = root.appendingPathComponent("project/./sub/..", isDirectory: true)
        XCTAssertEqual(try CodeSessionManager.validateHandoffFolder(messy).get().path, project.standardizedFileURL.path)
    }

    func testAMissingFolderIsReportedAsMissing() {
        let missing = root.appendingPathComponent("nope", isDirectory: true)
        XCTAssertEqual(CodeSessionManager.validateHandoffFolder(missing), .failure(.notFound(missing.standardizedFileURL.path)))
        XCTAssertTrue(CodeSessionManager.FolderHandoffError.notFound("/Volumes/Enter Space/x").errorDescription!.contains("mounted"),
                      "the message points at the volume, which is where a missing path usually comes from")
    }

    func testAFileIsNotAFolder() throws {
        let file = root.appendingPathComponent("notes.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(CodeSessionManager.validateHandoffFolder(file), .failure(.notADirectory(file.standardizedFileURL.path)))
    }

    func testAnUnreadableFolderIsReportedAsUnreadable() throws {
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        // root can read anything; the check is meaningless there.
        try XCTSkipIf(getuid() == 0, "running as root")
        guard case .failure(.notReadable(let path, let reason)) = CodeSessionManager.validateHandoffFolder(locked) else {
            return XCTFail("an unreadable folder must be refused as unreadable")
        }
        XCTAssertEqual(path, locked.standardizedFileURL.path)
        XCTAssertFalse(reason.isEmpty, "the system's reason travels with the refusal")
        XCTAssertTrue(CodeSessionManager.FolderHandoffError.notReadable(path, reason).errorDescription!.contains("Privacy & Security"),
                      "the message says where to allow the volume")
    }

    func testNonFileURLsAreRefused() {
        XCTAssertEqual(CodeSessionManager.validateHandoffFolder(URL(string: "https://example.com/x")!), .failure(.notAFileURL))
    }
}

@MainActor
final class FolderHandoffSessionTests: CodeSessionManagerTestCase {

    private var addedConversations: [UUID] = []
    private var savedCurrent: Conversation?
    private var savedRemoteDevice: String?

    override func setUp() async throws {
        try await super.setUp()
        savedCurrent = ChatModel.shared.current
        savedRemoteDevice = m.remoteDispatchSourceDeviceID
        m.remoteDispatchSourceDeviceID = nil
        // Start from no session at all, as a URL arriving at launch would.
        install([])
    }

    override func tearDown() async throws {
        m.remoteDispatchSourceDeviceID = savedRemoteDevice
        let defaults = UserDefaults.standard
        for id in Set(addedConversations + ChatModel.shared.conversations.filter { $0.codeSessionWorkspacePaths.contains { $0.hasPrefix(root.path) } }.map(\.id)) {
            ChatModel.shared.conversations.removeAll { $0.id == id }
            for key in defaults.dictionaryRepresentation().keys where key.contains(id.uuidString) { defaults.removeObject(forKey: key) }
        }
        ChatModel.shared.current = savedCurrent
        try await super.tearDown()
    }

    /// A conversation with a user turn in it, so `ChatModel.add` cannot reuse it.
    private func newConversation(messages text: String) -> Conversation {
        var conv = Conversation()
        conv.history = [Ari.Chat(role: .user, content: text)]
        ChatModel.shared.conversations.insert(conv, at: 0)
        addedConversations.append(conv.id)
        return conv
    }

    private func makeDir(_ name: String, files: [String] = []) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in files { try "// \(f)\n".write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8) }
        return dir.resolvingSymlinksInPath()
    }

    func testOpenFolderStartsANewSessionRootedAtThatFolder() throws {
        let site = try makeDir("my site", files: ["index.html", "app.js"])
        let busy = newConversation(messages: "earlier work")   // the one that is current, with history
        ChatModel.shared.current = busy

        let result = m.openFolder(site, chatModel: ChatModel.shared)
        let id = try result.get()
        addedConversations.append(id)

        // A fresh conversation, named after the folder, selected — never the
        // one with history. (ChatModel.add reuses an EMPTY current
        // conversation rather than inserting; that is still fresh.)
        XCTAssertNotEqual(id, busy.id, "a conversation with history is not taken over")
        XCTAssertEqual(ChatModel.shared.current?.id, id)
        let stored = try XCTUnwrap(ChatModel.shared.conversations.first { $0.id == id })
        XCTAssertTrue(stored.history.isEmpty, "fresh")
        XCTAssertEqual(stored.title, "my site")
        XCTAssertTrue(stored.codeSessionIsActive)
        XCTAssertEqual(stored.codeSessionWorkspacePaths, [site.path])

        // The manager is live on it, with a bookmark stored like the picker's.
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(m.activeConversationID, id)
        XCTAssertEqual(m.workspaceURLs.map(\.path), [site.path])
        let bookmarkKeys = UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("CodeSession_Bookmark_\(id.uuidString)") }
        XCTAssertEqual(bookmarkKeys.count, 1)

        // And listing the workspace is what the first tool call will do.
        let names = try WorkspaceManager(url: site).listFiles().map(\.name).sorted()
        XCTAssertEqual(names, ["app.js", "index.html"])
        XCTAssertEqual(m.workspaceFeedback?.isError, false)
    }

    func testSwitchingBackToTheConversationRestoresTheWorkspace() throws {
        let project = try makeDir("project", files: ["main.swift"])
        let id = try m.openFolder(project, chatModel: ChatModel.shared).get()
        addedConversations.append(id)
        let stored = try XCTUnwrap(ChatModel.shared.conversations.first { $0.id == id })

        // What ChatView does when `current` changes: tear down and restore
        // from the conversation's paths + the stored bookmark.
        m.switchToConversation(nil)
        XCTAssertFalse(m.isActive)
        m.switchToConversation(stored)
        XCTAssertTrue(m.isActive, "the bookmark written by the handoff restores the session on this device")
        XCTAssertEqual(m.workspaceURLs.map(\.path), [project.path])
    }

    func testAnUnreadableFolderCreatesNoConversationAndSaysWhy() {
        let missing = root.appendingPathComponent("gone", isDirectory: true)
        let before = ChatModel.shared.conversations.map(\.id)

        let result = m.openFolder(missing, chatModel: ChatModel.shared)

        XCTAssertEqual(result, .failure(.notFound(missing.standardizedFileURL.path)))
        XCTAssertEqual(ChatModel.shared.conversations.map(\.id), before, "nothing was created")
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(m.workspaceFeedback?.isError, true)
        XCTAssertTrue(m.workspaceFeedback?.message.contains("gone") == true, "the message names the path")
    }

    func testLinksCannotOpenSystemHomeOrCredentialFolders() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        for url in [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/etc"), home,
                    home.appendingPathComponent(".ssh"), home.appendingPathComponent("Library/Keychains")] {
            guard case .failure(.protectedLocation) = CodeSessionManager.validateHandoffFolder(url) else {
                return XCTFail("\(url.path) should be refused")
            }
        }
    }
}
