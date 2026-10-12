//
//  PerFileStoreOperationsTests.swift
//  AriTests
//
//  The per-file conversation store as the UI drives it: add, remove, change
//  privacy, then the save cycle that puts the result on disk. Runs against a
//  temp directory standing in for the iCloud container
//  (`iCloudManager.documentsDirectoryOverride`) with a test encryption key, so
//  nothing touches real conversations or the real keychain.
//
//  `performPerFileSave` hands its I/O to `fileIOQueue`; draining that queue is
//  how a test waits for the write, so nothing here sleeps.
//

import XCTest
@testable import Ari

@MainActor
final class PerFileStoreOperationsTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("perfile-ops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        // An index marks the directory as a per-file store.
        try JSONEncoder().encode([ChatModel.ConversationIndexEntry]()).write(to: perFileDir.appendingPathComponent("index.json"))
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
        model.current = nil
    }

    override func tearDown() async throws {
        model.saveDebounceTask?.cancel()
        model.fileIOQueue.sync {}
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private var perFileDir: URL { root.appendingPathComponent("conversations", isDirectory: true) }
    private func regularFile(_ c: Conversation) -> URL { perFileDir.appendingPathComponent("\(c.id.uuidString).json") }
    private func privateFile(_ c: Conversation) -> URL { perFileDir.appendingPathComponent("\(c.id.uuidString).encrypted") }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func convo(_ texts: [String], title: String = "t", isPrivate: Bool = false) -> Conversation {
        let messages = texts.enumerated().map { Message(content: $1, isCurrentUser: $0 % 2 == 0) }
        return Conversation(title: title, messages: messages, isPrivate: isPrivate)
    }

    /// Run the save cycle and wait for the background write to land.
    private func flush() async {
        model.saveDebounceTask?.cancel()
        model.performPerFileSave()
        model.fileIOQueue.sync {}
        // The cycle clears its "saving" flag with a main-queue block queued
        // after the I/O; this one lands behind it.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func index() -> [ChatModel.ConversationIndexEntry] {
        ConversationStoreRepair.readIndex(at: perFileDir.appendingPathComponent("index.json"))
    }

    // MARK: - Add

    func testAddingAConversationSelectsItAndTheSaveWritesItsFileAndIndexEntry() async throws {
        let first = convo(["how do tides work", "the moon"], title: "tides")

        model.add(first)
        XCTAssertEqual(model.conversations.first?.id, first.id)
        XCTAssertEqual(model.current?.id, first.id)
        await flush()

        let onDisk = try JSONDecoder.iso8601Decoder.decode(Conversation.self, from: Data(contentsOf: regularFile(first)))
        XCTAssertEqual(onDisk.title, "tides")
        XCTAssertEqual(onDisk.messages.map(\.content), ["how do tides work", "the moon"])
        XCTAssertEqual(index().first { $0.id == first.id }?.isPrivate, false)
    }

    func testAPrivateConversationIsEncryptedAtRestAndIndexedAsPrivate() async throws {
        let secret = convo(["my account number is 12345", "noted"], title: "secret", isPrivate: true)

        model.add(secret)
        XCTAssertEqual(model.privateConversations.first?.id, secret.id)
        XCTAssertFalse(model.conversations.contains { $0.id == secret.id })
        await flush()

        XCTAssertFalse(exists(regularFile(secret)), "no plaintext twin")
        let raw = try Data(contentsOf: privateFile(secret))
        XCTAssertNil(raw.range(of: Data("12345".utf8)), "ciphertext only")
        let plain = try EncryptionManager.shared.decrypt(raw)
        XCTAssertNotNil(plain.range(of: Data("12345".utf8)))
        XCTAssertEqual(index().first { $0.id == secret.id }?.isPrivate, true)
    }

    func testAddingWhileTheCurrentOneIsEmptyReusesTheEmptyConversation() {
        let blank = Conversation()
        model.conversations = [blank]
        model.current = blank

        model.add(Conversation())

        XCTAssertEqual(model.conversations.count, 1, "no pile of empty chats")
        XCTAssertEqual(model.current?.id, blank.id)
    }

    func testAddingWhileTheCurrentOneHasContentCreatesANewConversation() {
        let busy = convo(["a", "b"])
        model.conversations = [busy]
        model.current = busy
        let fresh = Conversation()

        model.add(fresh)

        XCTAssertEqual(model.conversations.map(\.id), [fresh.id, busy.id])
        XCTAssertEqual(model.current?.id, fresh.id)
    }

    // MARK: - Save cycle

    func testASecondSaveWithNothingDirtyWritesNothing() async throws {
        let c = convo(["q", "a"])
        model.add(c)
        await flush()
        try FileManager.default.removeItem(at: regularFile(c))

        await flush()

        XCTAssertFalse(exists(regularFile(c)), "a clean model is not rewritten on every tick")
    }

    func testOnlyTheDirtyConversationsAreRewritten() async throws {
        let a = convo(["a1", "a2"], title: "A")
        let b = convo(["b1", "b2"], title: "B")
        model.add(a); model.add(b)
        await flush()
        try FileManager.default.removeItem(at: regularFile(a))
        try FileManager.default.removeItem(at: regularFile(b))

        var edited = try XCTUnwrap(model.conversations.first { $0.id == b.id })
        edited.messages.append(Message(content: "b3", isCurrentUser: true))
        model.update(edited)
        await flush()

        XCTAssertTrue(exists(regularFile(b)))
        XCTAssertFalse(exists(regularFile(a)), "A was not touched, so its file is not rewritten")
    }

    // MARK: - Remove

    func testRemovingAConversationDeletesItsFileAtOnceAndKeepsTheOthers() async throws {
        let keep = convo(["keep", "me"], title: "keep")
        let drop = convo(["drop", "me"], title: "drop")
        model.add(keep); model.add(drop)
        await flush()
        XCTAssertTrue(exists(regularFile(drop)))

        model.remove(drop)
        model.fileIOQueue.sync {}

        XCTAssertFalse(exists(regularFile(drop)), "deleted now, not on the next debounce")
        XCTAssertTrue(exists(regularFile(keep)))
        XCTAssertEqual(model.conversations.map(\.id), [keep.id])
        XCTAssertEqual(model.current?.id, keep.id, "the deleted one was current, so the next takes over")
        await flush()
        XCTAssertFalse(index().contains { $0.id == drop.id })
    }

    func testRemovingTheLastConversationLeavesAFreshEmptyOne() async {
        let only = convo(["only", "one"])
        model.add(only)
        await flush()

        model.remove(only)

        XCTAssertEqual(model.conversations.count, 1)
        XCTAssertNotEqual(model.conversations.first?.id, only.id)
        XCTAssertEqual(model.current?.id, model.conversations.first?.id)
        XCTAssertFalse(exists(regularFile(only)))
    }

    func testRemovingAPrivateConversationDeletesItsEncryptedFile() async {
        let secret = convo(["hush", "hush"], isPrivate: true)
        let other = convo(["other", "chat"])
        model.add(other)
        model.add(secret)
        await flush()
        XCTAssertTrue(exists(privateFile(secret)))

        model.remove(secret)
        model.fileIOQueue.sync {}

        XCTAssertFalse(exists(privateFile(secret)))
        XCTAssertFalse(model.privateConversations.contains { $0.id == secret.id })
        XCTAssertEqual(model.current?.id, other.id, "with no other private chat, selection falls back to the regular list")
    }

    func testAConversationFlaggedPrivateButHeldInTheRegularListIsStillRemovable() {
        var misplaced = convo(["flag", "disagrees"])
        misplaced.isPrivate = true
        model.conversations = [misplaced, convo(["stay", "here"])]
        model.current = misplaced

        model.remove(misplaced)

        // It lives in the regular list, so that is where the removal acts.
        XCTAssertFalse(model.conversations.contains { $0.id == misplaced.id })
    }

    // MARK: - Privacy

    func testMakingAConversationPrivateMovesItsFileFromPlaintextToCiphertext() async throws {
        let c = convo(["was public", "now hidden"], title: "mover")
        model.add(c)
        model.add(convo(["bystander", "chat"]))
        await flush()
        XCTAssertTrue(exists(regularFile(c)))

        model.setPrivacy(c, isPrivate: true)
        await flush()

        XCTAssertFalse(exists(regularFile(c)), "the plaintext copy must not linger")
        let raw = try Data(contentsOf: privateFile(c))
        XCTAssertNil(raw.range(of: Data("now hidden".utf8)))
        XCTAssertTrue(model.privateConversations.contains { $0.id == c.id })
        XCTAssertFalse(model.conversations.contains { $0.id == c.id })
        XCTAssertEqual(index().first { $0.id == c.id }?.isPrivate, true)
    }

    func testMakingAPrivateConversationRegularMovesItBack() async throws {
        let c = convo(["was hidden", "now public"], title: "mover", isPrivate: true)
        model.add(c)
        model.add(convo(["bystander", "chat"]))
        await flush()
        XCTAssertTrue(exists(privateFile(c)))
        let stored = try XCTUnwrap(model.privateConversations.first { $0.id == c.id })

        model.current = stored
        model.setPrivacy(stored, isPrivate: false)
        await flush()

        XCTAssertFalse(exists(privateFile(c)))
        XCTAssertTrue(exists(regularFile(c)))
        XCTAssertEqual(model.conversations.first?.id, c.id)
        XCTAssertEqual(model.current?.id, c.id, "selection follows the conversation across the move")
    }

    func testSettingTheSamePrivacyChangesNothing() async {
        let c = convo(["x", "y"])
        model.add(c)
        await flush()
        let before = model.conversations.map(\.lastModified)

        model.setPrivacy(c, isPrivate: false)

        XCTAssertEqual(model.conversations.map(\.lastModified), before)
        XCTAssertTrue(exists(regularFile(c)))
    }

    // MARK: - Legacy private file

    func testSavingPrivateConversationsWritesOneEncryptedFileThatLoadsBack() throws {
        let older = convo(["older q", "older a"], title: "older", isPrivate: true)
        var newer = convo(["newer q", "newer a"], title: "newer", isPrivate: true)
        newer.lastAccessed = older.lastAccessed.addingTimeInterval(100)
        model.privateConversations = [older, newer, Conversation(isPrivate: true)]

        model.savePrivateConversations()

        let url = root.appendingPathComponent("private_conversations.encrypted")
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("newer q".utf8)))
        let loaded = model.loadPrivateConversations()
        XCTAssertEqual(loaded.map(\.title), ["newer", "older"], "empty placeholder skipped, newest first")
        XCTAssertEqual(loaded.first?.messages.map(\.content), ["newer q", "newer a"])
    }

    func testSavingNoPrivateConversationsRemovesTheFile() throws {
        let url = root.appendingPathComponent("private_conversations.encrypted")
        try Data("old".utf8).write(to: url)
        model.privateConversations = [Conversation(isPrivate: true)]

        model.savePrivateConversations()

        XCTAssertFalse(exists(url))
    }

    func testLoadingPrivateConversationsToleratesAMissingOrUndecryptableFile() throws {
        XCTAssertTrue(model.loadPrivateConversations().isEmpty, "no file")

        let url = root.appendingPathComponent("private_conversations.encrypted")
        try Data("not ciphertext".utf8).write(to: url)
        XCTAssertTrue(model.loadPrivateConversations().isEmpty, "undecryptable")
        XCTAssertTrue(exists(url), "and never deleted for it")
    }
}

private extension JSONDecoder {
    static var iso8601Decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
