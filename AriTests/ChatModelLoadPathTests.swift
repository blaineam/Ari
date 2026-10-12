//
//  ChatModelLoadPathTests.swift
//  AriTests
//
//  The corners of conversation loading the lifecycle tests don't reach: the
//  legacy monolithic private store, a private file written under an older
//  passphrase being upgraded on read, and stranded private files the index
//  forgot. Runs against a temp directory standing in for the iCloud container.
//
//  The passphrase tests rotate the in-memory test keychain's passphrase and
//  put it back; nothing here touches a real keychain.
//

import XCTest
import CryptoKit
@testable import Ari

@MainActor
final class ChatModelLoadPathTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var originalPassphrase: SymmetricKey?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        originalPassphrase = PassphraseManager.shared.getCurrentPassphrase()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("load-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
    }

    override func tearDown() async throws {
        model.saveDebounceTask?.cancel()
        model.fileIOQueue.sync {}
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        if let originalPassphrase,
           PassphraseManager.shared.getCurrentPassphrase() != originalPassphrase {
            PassphraseManager.shared.setPassphrase(originalPassphrase)
        }
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private var legacyPrivateURL: URL { root.appendingPathComponent("private_conversations.encrypted") }
    private var perFileDir: URL { root.appendingPathComponent("conversations", isDirectory: true) }
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()

    private func convo(_ texts: [String], title: String = "t", isPrivate: Bool = true,
                       accessed: TimeInterval = 1_700_000_000) -> Conversation {
        let date = Date(timeIntervalSince1970: accessed)
        let messages = texts.enumerated().map { Message(content: $1, isCurrentUser: $0 % 2 == 0) }
        return Conversation(title: title, messages: messages, isPrivate: isPrivate, lastModified: date, lastAccessed: date)
    }

    private func texts(_ c: Conversation?) -> [String] { c?.messages.map(\.content) ?? [] }

    // MARK: - Legacy monolithic private store

    func testNoLegacyPrivateFileMeansNoPrivateConversations() {
        XCTAssertTrue(model.loadPrivateConversations().isEmpty)
    }

    func testTheLegacyPrivateStoreIsDecryptedAndSortedNewestFirst() throws {
        let older = convo(["old q", "old a"], title: "older", accessed: 1_000)
        let newer = convo(["new q", "new a"], title: "newer", accessed: 9_000)
        try EncryptionManager.shared.encrypt(JSONEncoder().encode([older, newer])).write(to: legacyPrivateURL)

        let loaded = model.loadPrivateConversations()

        XCTAssertEqual(loaded.map(\.title), ["newer", "older"])
        XCTAssertEqual(texts(loaded.first), ["new q", "new a"])
    }

    func testALegacyPrivateStoreThatCannotBeDecryptedLoadsNothingAndStaysOnDisk() throws {
        let junk = Data("not encrypted with anything".utf8)
        try junk.write(to: legacyPrivateURL)

        XCTAssertTrue(model.loadPrivateConversations().isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacyPrivateURL), junk, "an unreadable store is left alone, never rewritten")
    }

    func testALegacyPrivateStoreThatDecryptsToNonsenseLoadsNothing() throws {
        try EncryptionManager.shared.encrypt(Data("{\"not\":\"an array\"}".utf8)).write(to: legacyPrivateURL)
        XCTAssertTrue(model.loadPrivateConversations().isEmpty)
    }

    // MARK: - Passphrase rotation: upgrade on read

    func testAPrivateFileWrittenUnderAnOlderPassphraseIsRewrittenUnderTheCurrentOne() async throws {
        let secret = convo(["written long ago", "under the old key"], title: "rotated")
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        let fileURL = perFileDir.appendingPathComponent("\(secret.id.uuidString).encrypted")
        try EncryptionManager.shared.encrypt(encoder.encode(secret)).write(to: fileURL)
        try encoder.encode([ChatModel.ConversationIndexEntry(from: secret)])
            .write(to: perFileDir.appendingPathComponent("index.json"))
        let sealedUnderOldKey = try Data(contentsOf: fileURL)

        PassphraseManager.shared.setPassphrase(SymmetricKey(size: .bits256))   // rotates; old key goes to history
        XCTAssertTrue(try EncryptionManager.shared.decryptReportingLegacy(sealedUnderOldKey).usedLegacyKey,
                      "precondition: the file now needs the history to open")

        model.conversations = [Conversation()]
        await model.loadConversationsAsync()

        XCTAssertEqual(texts(model.privateConversations.first { $0.id == secret.id }),
                       ["written long ago", "under the old key"], "the conversation still opens after the rotation")
        let rewritten = try Data(contentsOf: fileURL)
        XCTAssertNotEqual(rewritten, sealedUnderOldKey)
        XCTAssertFalse(try EncryptionManager.shared.decryptReportingLegacy(rewritten).usedLegacyKey,
                       "after the first load the file opens on the current-key fast path")
    }

    // MARK: - Private files the index lost

    func testAPrivateFileTheIndexForgotIsFoundAndIndexedOnLoad() async throws {
        let listed = convo(["listed q", "listed a"], title: "listed")
        let forgotten = convo(["forgotten q", "forgotten a"], title: "forgotten")
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        for c in [listed, forgotten] {
            try EncryptionManager.shared.encrypt(encoder.encode(c))
                .write(to: perFileDir.appendingPathComponent("\(c.id.uuidString).encrypted"))
        }
        try encoder.encode([ChatModel.ConversationIndexEntry(from: listed)])
            .write(to: perFileDir.appendingPathComponent("index.json"))

        model.conversations = [Conversation()]
        await model.loadConversationsAsync()

        XCTAssertEqual(Set(model.privateConversations.map(\.id)), [listed.id, forgotten.id])
        let index = ConversationStoreRepair.readIndex(at: perFileDir.appendingPathComponent("index.json"))
        XCTAssertTrue(index.contains { $0.id == forgotten.id && $0.isPrivate }, "the index is repaired for the next launch")
    }

    func testAnEncryptedFileNoKeyOpensIsLeftInPlaceNotDropped() async throws {
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        let stranger = perFileDir.appendingPathComponent("\(UUID().uuidString).encrypted")
        let foreign = Data(repeating: 9, count: 80)
        try foreign.write(to: stranger)
        try encoder.encode([ChatModel.ConversationIndexEntry]()).write(to: perFileDir.appendingPathComponent("index.json"))

        model.conversations = [Conversation()]
        await model.loadConversationsAsync()

        XCTAssertTrue(model.privateConversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: stranger), foreign, "maybe another device's key; it may be needed later")
    }

    // MARK: - Poisoned history from older builds

    func testToolPromptsBakedIntoUserHistoryByOlderBuildsAreStrippedOnLoad() throws {
        let poisoned = LLM.codeSessionToolsBeginMarker + "TOOLS: shell, read_file ..." + LLM.codeSessionToolsEndMarker + "what time is it?"
        var original = Conversation(title: "poisoned")
        original.history = [
            Ari.Chat(role: .user, content: poisoned),
            Ari.Chat(role: .bot, content: LLM.codeSessionToolsBeginMarker + "kept: only user turns are cleaned" + LLM.codeSessionToolsEndMarker),
            Ari.Chat(role: .user, content: "an ordinary question"),
        ]

        let loaded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(original))

        XCTAssertEqual(loaded.history[0].content, "what time is it?", "the synthetic tool block would crash the local model's processor")
        XCTAssertTrue(loaded.history[1].content.contains("kept: only user turns are cleaned"))
        XCTAssertEqual(loaded.history[2].content, "an ordinary question")
    }

    // MARK: - iCloud arriving after launch

    func testWhenICloudResolvesLateTheConversationsOnItAreLoaded() throws {
        let late = convo(["found after iCloud came up", "yes"], title: "late", isPrivate: false)
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        try encoder.encode(late).write(to: perFileDir.appendingPathComponent("\(late.id.uuidString).json"))
        try encoder.encode([ChatModel.ConversationIndexEntry(from: late)])
            .write(to: perFileDir.appendingPathComponent("index.json"))
        model.conversations = [Conversation()]

        NotificationCenter.default.post(name: iCloudManager.iCloudURLResolvedNotification, object: nil)

        let deadline = Date().addingTimeInterval(15)
        while !model.conversations.contains(where: { $0.id == late.id }), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(model.conversations.contains { $0.id == late.id },
                      "a store that was not reachable at launch is read once it is")
    }
}
