//
//  ConversationLegacyLoadTests.swift
//  AriTests
//
//  The older conversation loaders, run against a temp directory standing in
//  for the iCloud container (`iCloudManager.documentsDirectoryOverride`):
//
//  - `hasMoreContent`, the "append-only safety" rule every merge relies on;
//  - `loadConversationsResilient`: one corrupt conversation in an array must
//    not take the others with it;
//  - `loadConversationsWithMigration`: files from older app versions, the
//    backup, and the "conversations 2.json" copies iCloud leaves behind;
//  - `load()`: the single-file loader that merges those copies and cleans up.
//
//  Results are asserted by CONTENT. `Conversation ==` compares ids only.
//

import XCTest
@testable import Ari

@MainActor
final class ConversationLegacyLoadTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("convo-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        iCloudManager.shared.documentsDirectoryOverride = root
        model.conversations = []
        model.privateConversations = []
    }

    override func tearDown() async throws {
        // A debounced save scheduled by the code under test must not fire
        // into the next test's directory.
        model.saveDebounceTask?.cancel()
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func convo(_ texts: [String], id: UUID = UUID(), title: String = "t",
                       accessed: TimeInterval = 1_700_000_000) -> Conversation {
        let messages = texts.enumerated().map { index, text in
            Message(content: text, isCurrentUser: index % 2 == 0)
        }
        let date = Date(timeIntervalSince1970: accessed)
        return Conversation(id: id, title: title, messages: messages, lastModified: date, lastAccessed: date)
    }

    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    private func write(_ convos: [Conversation], as name: String) throws {
        try JSONEncoder().encode(convos).write(to: url(name))
    }

    private func titles(_ convos: [Conversation]) -> [String] { convos.map(\.title) }

    /// What a V1 build wrote: no privacy flag, no dates, no model settings.
    private func v1JSON(id: UUID, title: String, texts: [String]) throws -> [String: Any] {
        let full = convo(texts, id: id, title: title)
        let modern = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(full)) as? [String: Any])
        let keep: Set<String> = ["id", "title", "messages", "history"]
        return modern.filter { keep.contains($0.key) }
    }

    // MARK: - hasMoreContent

    func testMoreMessagesAlwaysWins() {
        let short = convo(["a", "b"])
        let long = convo(["a", "b", "c"])
        XCTAssertTrue(model.hasMoreContent(long, short))
        XCTAssertFalse(model.hasMoreContent(short, long))
    }

    func testSameCountFallsBackToTotalTextLength() {
        let terse = convo(["hi", "ok"])
        let wordy = convo(["hi", "okay then"])
        XCTAssertTrue(model.hasMoreContent(wordy, terse))
        XCTAssertFalse(model.hasMoreContent(terse, wordy))
    }

    func testSameTextFallsBackToAttachmentCount() {
        let plain = convo(["question", "answer"])
        var withMedia = plain
        withMedia.messages[1].imageFilename = "a.png"
        withMedia.messages[1].videoFilename = "a.mov"
        withMedia.messages[0].userImageFilenames = ["u1.png", "u2.png"]
        XCTAssertTrue(model.hasMoreContent(withMedia, plain))
        XCTAssertFalse(model.hasMoreContent(plain, withMedia))
    }

    func testIdenticalContentNeverReplacesTheExistingVersion() {
        let a = convo(["same", "same"])
        let b = convo(["same", "same"], id: a.id, title: "other title")
        XCTAssertFalse(model.hasMoreContent(a, b))
        XCTAssertFalse(model.hasMoreContent(b, a), "ties keep the version already held, so a stale copy cannot win")
    }

    // MARK: - loadConversationsResilient

    func testAValidFileIsReadWhole() throws {
        let a = convo(["one", "two"], title: "A")
        let b = convo(["three"], title: "B")
        try write([a, b], as: "conversations.json")

        let loaded = try XCTUnwrap(model.loadConversationsResilient(from: url("conversations.json")))
        XCTAssertEqual(titles(loaded), ["A", "B"])
        XCTAssertEqual(loaded[0].messages.map(\.content), ["one", "two"])
    }

    func testOneCorruptConversationIsSkippedAndTheRestRecovered() throws {
        let good = convo(["fine", "file"], title: "good")
        let alsoGood = convo(["also fine"], title: "also good")
        var broken = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(convo(["x"], title: "broken"))) as? [String: Any])
        broken["title"] = 42   // wrong type: this one element cannot decode
        let goodJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(good)) as? [String: Any])
        let alsoJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(alsoGood)) as? [String: Any])
        try JSONSerialization.data(withJSONObject: [goodJSON, broken, alsoJSON]).write(to: url("conversations.json"))

        let loaded = try XCTUnwrap(model.loadConversationsResilient(from: url("conversations.json")))

        XCTAssertEqual(titles(loaded), ["good", "also good"])
        XCTAssertEqual(loaded[1].messages.map(\.content), ["also fine"])
    }

    func testNothingRecoverableYieldsNil() throws {
        XCTAssertNil(model.loadConversationsResilient(from: url("missing.json")), "no file")

        try Data("not json at all".utf8).write(to: url("garbage.json"))
        XCTAssertNil(model.loadConversationsResilient(from: url("garbage.json")), "not JSON")

        try JSONSerialization.data(withJSONObject: ["id": "not an array"]).write(to: url("object.json"))
        XCTAssertNil(model.loadConversationsResilient(from: url("object.json")), "JSON, but not an array")

        try JSONSerialization.data(withJSONObject: [["title": 1], ["title": 2]]).write(to: url("allbad.json"))
        XCTAssertNil(model.loadConversationsResilient(from: url("allbad.json")), "every element corrupt")
    }

    // MARK: - loadConversationsWithMigration

    func testACurrentFileLoadsNewestAccessFirst() throws {
        try write([convo(["a"], title: "old", accessed: 1_000), convo(["b"], title: "new", accessed: 3_000),
                   convo(["c"], title: "mid", accessed: 2_000)], as: "conversations.json")

        XCTAssertEqual(titles(model.loadConversationsWithMigration()), ["new", "mid", "old"])
    }

    func testAnOldFormatFileLoadsWithTheFieldsItNeverHadDefaulted() throws {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: [try v1JSON(id: id, title: "from v1", texts: ["q", "a"])])
        try data.write(to: url("conversations.json"))

        let loaded = model.loadConversationsWithMigration()

        let migrated = try XCTUnwrap(loaded.first)
        XCTAssertEqual(migrated.id, id)
        XCTAssertEqual(migrated.title, "from v1")
        XCTAssertEqual(migrated.messages.map(\.content), ["q", "a"])
        XCTAssertFalse(migrated.isPrivate)
        XCTAssertFalse(migrated.hasUnreadMessages)
        XCTAssertNil(migrated.draftPrompt)
        XCTAssertNil(migrated.lastViewedMediaIndex)
    }

    func testAnEmptyMainFileIsRebuiltFromTheBackup() throws {
        try Data("[]".utf8).write(to: url("conversations.json"))
        try write([convo(["saved", "earlier"], title: "from backup")], as: "conversations.json.backup")

        let loaded = model.loadConversationsWithMigration()

        XCTAssertEqual(titles(loaded), ["from backup"])
        let rewritten = try JSONDecoder().decode([Conversation].self, from: Data(contentsOf: url("conversations.json")))
        XCTAssertEqual(titles(rewritten), ["from backup"], "the recovery is written back so it happens once")
    }

    func testVersionedCopiesAreMergedKeepingTheFullestVersionOfEachConversation() throws {
        let shared = UUID()
        try write([convo(["q", "a"], id: shared, title: "short copy")], as: "conversations 2.json")
        try write([convo(["q", "a", "q2", "a2"], id: shared, title: "full copy"),
                   convo(["only here"], title: "unique")], as: "conversations-3.json")

        let loaded = model.loadConversationsWithMigration()

        XCTAssertEqual(loaded.count, 2)
        let kept = try XCTUnwrap(loaded.first { $0.id == shared })
        XCTAssertEqual(kept.title, "full copy")
        XCTAssertEqual(kept.messages.map(\.content), ["q", "a", "q2", "a2"])
        XCTAssertTrue(loaded.contains { $0.title == "unique" })
        let rewritten = try JSONDecoder().decode([Conversation].self, from: Data(contentsOf: url("conversations.json")))
        XCTAssertEqual(rewritten.count, 2)
    }

    func testAnUnreadableBackupAndVersionedFileAreSkippedNotFatal() throws {
        try Data("junk".utf8).write(to: url("conversations.json.backup"))
        try Data("junk".utf8).write(to: url("conversations 2.json"))
        try write([convo(["fine"], title: "survivor")], as: "conversations 3.json")

        XCTAssertEqual(titles(model.loadConversationsWithMigration()), ["survivor"])
    }

    func testNothingOnDiskMigratesToNothingAndWritesNothing() {
        XCTAssertTrue(model.loadConversationsWithMigration().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url("conversations.json").path))
    }

    // MARK: - load()

    func testLoadMergesVersionedCopiesKeepsDeviceStateAndRemovesThem() throws {
        let id = UUID()
        var main = convo(["q", "a"], id: id, title: "main")
        main.remoteDispatchIsSticky = true
        main.remoteDispatchTargetDeviceID = "mac-studio"
        main.remoteDispatchWorkspacePath = "/work"
        main.lastSelectedDeviceID = "mac-studio"
        try write([main], as: "conversations.json")
        try write([convo(["q", "a", "q2", "a2"], id: id, title: "fuller")], as: "conversations 2.json")

        model.load()

        let merged = try XCTUnwrap(model.conversations.first { $0.id == id })
        XCTAssertEqual(merged.title, "fuller", "the copy with more content wins")
        XCTAssertEqual(merged.messages.count, 4)
        XCTAssertTrue(merged.remoteDispatchIsSticky, "device-local dispatch state survives the replacement")
        XCTAssertEqual(merged.remoteDispatchTargetDeviceID, "mac-studio")
        XCTAssertEqual(merged.remoteDispatchWorkspacePath, "/work")
        XCTAssertEqual(merged.lastSelectedDeviceID, "mac-studio")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url("conversations 2.json").path),
                       "merged copies are cleaned up")
        XCTAssertNotNil(model.current)
    }

    func testLoadKeepsTheLessFullVersionWhenTheMainFileAlreadyHasMore() throws {
        let id = UUID()
        try write([convo(["q", "a", "q2", "a2"], id: id, title: "main")], as: "conversations.json")
        try write([convo(["q", "a"], id: id, title: "stale")], as: "conversations 2.json")

        model.load()

        XCTAssertEqual(model.conversations.first { $0.id == id }?.title, "main")
    }

    func testLoadWithNothingOnDiskStartsOneEmptyConversation() {
        model.load()

        XCTAssertEqual(model.conversations.count, 1)
        XCTAssertEqual(model.current?.id, model.conversations.first?.id)
    }

    func testLoadKeepsWhatIsInMemoryWhenTheMainFileCannotBeRead() throws {
        let inMemory = convo(["still", "here"], title: "in memory")
        model.conversations = [inMemory]
        try Data("unreadable".utf8).write(to: url("conversations.json"))

        model.load()

        XCTAssertEqual(model.conversations.first { $0.id == inMemory.id }?.messages.map(\.content), ["still", "here"],
                       "a failed read must not erase conversations the user can see")
    }
}
