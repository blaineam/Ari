//
//  ConversationStoreLifecycleTests.swift
//  AriTests
//
//  ChatModel's conversation store end to end, against a temp directory that
//  stands in for the iCloud container (`iCloudManager.documentsDirectoryOverride`):
//
//  - the legacy single-file save path: merge-on-save with whatever another
//    device wrote, "content never shrinks", device-local sticky dispatch state,
//    duplicate placeholders, an unreadable file;
//  - the private single-file store: newer-wins, then more-content-wins on a tie,
//    encrypted at rest;
//  - the live migration from legacy files to the per-file store, including an
//    old-format file with fields that did not exist yet;
//  - loading a per-file store that holds an undecodable file — skipped, never
//    deleted.
//
//  Merge results are asserted by CONTENT. `Conversation ==` compares ids only.
//

import XCTest
@testable import Ari

@MainActor
final class ConversationStoreLifecycleTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("convo-store-\(UUID().uuidString)", isDirectory: true)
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
                       isPrivate: Bool = false, modified: Date = Date(timeIntervalSince1970: 1_700_000_000),
                       accessed: Date? = nil) -> Conversation {
        let messages = texts.enumerated().map { index, text in
            Message(content: text, isCurrentUser: index % 2 == 0)
        }
        return Conversation(id: id, title: title, messages: messages, isPrivate: isPrivate,
                            lastModified: modified, lastAccessed: accessed ?? modified)
    }

    private var placeholder: Conversation { Conversation() }

    private var legacyURL: URL { root.appendingPathComponent("conversations.json") }
    private var legacyPrivateURL: URL { root.appendingPathComponent("private_conversations.encrypted") }
    private var perFileDir: URL { root.appendingPathComponent("conversations", isDirectory: true) }

    private func readLegacy() throws -> [Conversation] {
        try JSONDecoder().decode([Conversation].self, from: Data(contentsOf: legacyURL))
    }

    private func readLegacyPrivate() throws -> [Conversation] {
        let plain = try EncryptionManager.shared.decrypt(Data(contentsOf: legacyPrivateURL))
        return try JSONDecoder().decode([Conversation].self, from: plain)
    }

    private func writeLegacyPrivate(_ convos: [Conversation]) throws {
        try EncryptionManager.shared.encrypt(JSONEncoder().encode(convos)).write(to: legacyPrivateURL)
    }

    private func texts(_ c: Conversation?) -> [String] { c?.messages.map(\.content) ?? [] }

    // MARK: - Legacy save: merge with disk

    func testSaveMergesConversationsAnotherDeviceWroteAndKeepsABackup() throws {
        let theirs = convo(["their question", "their answer"], title: "theirs",
                           accessed: Date(timeIntervalSince1970: 1_700_000_500))
        let mine = convo(["my question", "my answer"], title: "mine")
        Storage.store([theirs], to: .cloud, as: "conversations.json")
        let before = try Data(contentsOf: legacyURL)
        model.conversations = [mine]

        model.performSave()

        let saved = try readLegacy()
        XCTAssertEqual(Set(saved.map(\.title)), ["theirs", "mine"], "nothing another device wrote is lost")
        XCTAssertEqual(model.conversations.map(\.title), ["theirs", "mine"], "memory adopts the merge, newest first")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("conversations.json.backup")), before)
    }

    func testDiskWithMoreContentWinsButDeviceLocalDispatchStateSurvives() throws {
        let id = UUID()
        let onDisk = convo(["q", "a", "follow-up from the Mac"], id: id)
        var inMemory = convo(["q", "a"], id: id)
        inMemory.remoteDispatchIsSticky = true
        inMemory.remoteDispatchTargetDeviceID = "studio-mac"
        inMemory.remoteDispatchWorkspacePath = "/Users/me/project"
        inMemory.lastSelectedDeviceID = "studio-mac"
        Storage.store([onDisk], to: .cloud, as: "conversations.json")
        model.conversations = [inMemory]
        model.current = inMemory

        model.performSave()

        let saved = try XCTUnwrap(readLegacy().first { $0.id == id })
        XCTAssertEqual(texts(saved), ["q", "a", "follow-up from the Mac"], "content never shrinks")
        XCTAssertTrue(saved.remoteDispatchIsSticky)
        XCTAssertEqual(saved.remoteDispatchTargetDeviceID, "studio-mac")
        XCTAssertEqual(saved.remoteDispatchWorkspacePath, "/Users/me/project")
        XCTAssertEqual(saved.lastSelectedDeviceID, "studio-mac")
        XCTAssertEqual(texts(model.current), ["q", "a", "follow-up from the Mac"], "the open conversation is refreshed")
    }

    func testMemoryWinsWhenItHasAsMuchOrMoreContent() throws {
        let longer = UUID(), tie = UUID(), pictures = UUID()
        Storage.store([
            convo(["q", "short"], id: longer),
            convo(["q", "same"], id: tie, title: "disk title"),
            {
                var c = convo(["q", "img"], id: pictures)
                c.messages[1].imageFilename = "generated.png"
                return c
            }(),
        ], to: .cloud, as: "conversations.json")
        model.conversations = [
            convo(["q", "a much longer answer"], id: longer),
            convo(["q", "same"], id: tie, title: "memory title"),
            convo(["q", "img"], id: pictures),
        ]

        model.performSave()

        let saved = try readLegacy()
        XCTAssertEqual(texts(saved.first { $0.id == longer }), ["q", "a much longer answer"])
        XCTAssertEqual(saved.first { $0.id == tie }?.title, "memory title", "on a tie this device's latest state wins")
        XCTAssertEqual(saved.first { $0.id == pictures }?.messages[1].imageFilename, "generated.png",
                       "the copy holding an image beats one that lost it")
    }

    func testDuplicateEmptyPlaceholdersAreCollapsedToOne() throws {
        Storage.store([placeholder], to: .cloud, as: "conversations.json")
        model.conversations = [placeholder, placeholder, convo(["real", "content"])]

        model.performSave()

        let saved = try readLegacy()
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.filter { $0.messages.count == 1 && $0.messages.first?.content == defaultMessage.content }.count, 1)
    }

    func testAnUnreadableFileIsBackedUpAndMemoryIsWrittenAsIs() throws {
        try Data("{ half written".utf8).write(to: legacyURL)
        let mine = convo(["only", "here"])
        model.conversations = [mine]

        model.performSave()

        XCTAssertEqual(try readLegacy().map(\.id), [mine.id])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("conversations.json.backup"), encoding: .utf8),
                       "{ half written", "the unreadable file is preserved, not discarded")
    }

    // MARK: - Private single-file store

    func testPrivateMergeIsNewerWinsThenMoreContentAndStaysEncrypted() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let newerHere = UUID(), newerThere = UUID(), tie = UUID(), onlyThere = UUID()
        try writeLegacyPrivate([
            convo(["old"], id: newerHere, isPrivate: true, modified: t0),
            convo(["their newer edit"], id: newerThere, isPrivate: true, modified: t0.addingTimeInterval(60)),
            convo(["a", "b", "c"], id: tie, isPrivate: true, modified: t0),
            convo(["from the other device", "reply"], id: onlyThere, isPrivate: true, modified: t0),
        ])
        model.privateConversations = [
            convo(["my newer edit", "reply"], id: newerHere, isPrivate: true, modified: t0.addingTimeInterval(60)),
            convo(["stale", "copy", "with", "more"], id: newerThere, isPrivate: true, modified: t0),
            convo(["a", "b"], id: tie, isPrivate: true, modified: t0),
            { var p = placeholder; p.isPrivate = true; return p }(),
        ]

        model.savePrivateConversationsWithMerge()

        let saved = try readLegacyPrivate()
        func on(_ id: UUID) -> [String] { texts(saved.first { $0.id == id }) }
        XCTAssertEqual(on(newerHere), ["my newer edit", "reply"])
        XCTAssertEqual(on(newerThere), ["their newer edit"], "an older in-memory copy never beats a newer one, whatever its size")
        XCTAssertEqual(on(tie), ["a", "b", "c"], "same timestamp: more content wins")
        XCTAssertEqual(on(onlyThere), ["from the other device", "reply"])
        XCTAssertEqual(saved.count, 4, "an empty placeholder is never written")
        XCTAssertEqual(model.privateConversations.count, 5, "but it stays in memory")
        let raw = try Data(contentsOf: legacyPrivateURL)
        XCTAssertNil(raw.range(of: Data("my newer edit".utf8)), "private conversations never sit in plaintext")
    }

    func testOnlyEmptyPrivateConversationsRemoveTheFile() throws {
        try writeLegacyPrivate([])
        var empty = placeholder
        empty.isPrivate = true
        model.privateConversations = [empty]

        model.savePrivateConversationsWithMerge()

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyPrivateURL.path))
    }

    func testAnUndecryptablePrivateFileDoesNotBlockSavingMemory() throws {
        try Data("not ciphertext".utf8).write(to: legacyPrivateURL)
        let mine = convo(["kept", "safe"], isPrivate: true)
        model.privateConversations = [mine]
        model.current = mine

        model.savePrivateConversationsWithMerge()

        XCTAssertEqual(try readLegacyPrivate().map(\.id), [mine.id])
        XCTAssertEqual(model.current?.id, mine.id)
    }

    // MARK: - Migration to the per-file store

    /// A conversations.json from an old build: none of the fields added since
    /// (privacy, unread, timestamps, picture choice, dispatch settings).
    private func writeOldFormatLegacyFile(_ convos: [Conversation]) throws {
        let modern = try JSONSerialization.jsonObject(with: JSONEncoder().encode(convos)) as! [[String: Any]]
        let keep: Set<String> = ["id", "title", "messages", "history", "lastUsedProvider", "lastUsedModel"]
        let old = modern.map { $0.filter { keep.contains($0.key) } }
        try JSONSerialization.data(withJSONObject: old).write(to: legacyURL)
    }

    func testLegacyFilesMigrateIntoThePerFileStore() async throws {
        let regular = convo(["how do magnets work", "domains"], title: "Old regular")
        let secret = convo(["private question", "private answer"], title: "Old private", isPrivate: true)
        try writeOldFormatLegacyFile([regular])
        try writeLegacyPrivate([secret])
        try Data("stale".utf8).write(to: root.appendingPathComponent("conversations.json.backup"))
        model.conversations = [placeholder]

        await model.loadConversationsAsync()

        let loaded = try XCTUnwrap(model.conversations.first { $0.id == regular.id })
        XCTAssertEqual(loaded.title, "Old regular")
        XCTAssertEqual(texts(loaded), ["how do magnets work", "domains"])
        XCTAssertFalse(loaded.isPrivate, "a field the old format never had takes its default")
        XCTAssertEqual(texts(model.privateConversations.first { $0.id == secret.id }), ["private question", "private answer"])

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: perFileDir.appendingPathComponent("\(regular.id.uuidString).json").path))
        let privateFile = perFileDir.appendingPathComponent("\(secret.id.uuidString).encrypted")
        XCTAssertTrue(fm.fileExists(atPath: privateFile.path))
        XCTAssertNil(try Data(contentsOf: privateFile).range(of: Data("private question".utf8)))
        let index = ConversationStoreRepair.readIndex(at: perFileDir.appendingPathComponent("index.json"))
        XCTAssertEqual(Set(index.map(\.id)), [regular.id, secret.id])
        XCTAssertEqual(index.first { $0.id == secret.id }?.isPrivate, true)

        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyPrivateURL.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("conversations.json.migrated").path),
                      "the legacy file is kept under a new name, never deleted")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("private_conversations.encrypted.migrated").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("conversations.json.backup").path))
    }

    func testAFreshInstallStartsAnEmptyPerFileStore() async throws {
        model.conversations = [placeholder]

        await model.loadConversationsAsync()

        let indexURL = perFileDir.appendingPathComponent("index.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertTrue(ConversationStoreRepair.readIndex(at: indexURL).isEmpty)
        XCTAssertEqual(model.conversations.count, 1, "still just the placeholder")
    }

    func testAnUndecodableConversationFileIsSkippedAndNeverDeleted() async throws {
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        let good = convo(["fine", "file"], title: "good")
        let broken = convo(["was", "fine"], title: "broken")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(good).write(to: perFileDir.appendingPathComponent("\(good.id.uuidString).json"))
        let brokenURL = perFileDir.appendingPathComponent("\(broken.id.uuidString).json")
        try Data("{\"id\": truncated".utf8).write(to: brokenURL)
        try encoder.encode([ChatModel.ConversationIndexEntry(from: good), ChatModel.ConversationIndexEntry(from: broken)])
            .write(to: perFileDir.appendingPathComponent("index.json"))
        model.conversations = [placeholder]

        await model.loadConversationsAsync()

        XCTAssertTrue(model.conversations.contains { $0.id == good.id })
        XCTAssertFalse(model.conversations.contains { $0.id == broken.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: brokenURL.path),
                      "a file that will not decode right now may be mid-sync — it must survive the load")
    }

    func testAConversationCreatedDuringTheLoadIsRescued() async throws {
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        try JSONEncoder().encode([ChatModel.ConversationIndexEntry]()).write(to: perFileDir.appendingPathComponent("index.json"))
        let arrivedFromWatch = convo(["asked on the wrist", "answered"], title: "watch")
        model.conversations = [arrivedFromWatch]
        model.current = arrivedFromWatch

        await model.loadConversationsAsync()

        XCTAssertTrue(model.conversations.contains { $0.id == arrivedFromWatch.id },
                      "a conversation written before the load finished must not be dropped")
        XCTAssertEqual(model.current?.id, arrivedFromWatch.id, "and the user stays where they are")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: perFileDir.appendingPathComponent("\(arrivedFromWatch.id.uuidString).json").path))
    }

    // MARK: - Routing by where a conversation really is

    func testAppendFindsAConversationWhoseFlagDisagreesWithItsArray() {
        var misplaced = convo(["q", "a"])
        misplaced.isPrivate = true
        model.conversations = [misplaced]

        XCTAssertTrue(model.appendMessage(Message(content: "template start", isCurrentUser: true),
                                          toConversationID: misplaced.id))
        XCTAssertEqual(model.conversations.first?.messages.last?.content, "template start",
                       "the append lands where the conversation is, not where its flag says")
        XCTAssertFalse(model.appendMessage(Message(content: "x", isCurrentUser: true), toConversationID: UUID()))
    }

    func testReconcileMovesConversationsIntoTheSectionMatchingTheirFlag() {
        var strandedPrivate = convo(["p", "q"])
        strandedPrivate.isPrivate = true
        let strandedRegular = convo(["r", "s"])
        model.conversations = [strandedPrivate, convo(["stays", "put"])]
        model.privateConversations = [strandedRegular]

        XCTAssertEqual(model.reconcilePrivacyPlacement(), 2)
        XCTAssertTrue(model.privateConversations.contains { $0.id == strandedPrivate.id })
        XCTAssertFalse(model.conversations.contains { $0.id == strandedPrivate.id })
        XCTAssertTrue(model.conversations.contains { $0.id == strandedRegular.id })
        XCTAssertEqual(model.reconcilePrivacyPlacement(), 0, "idempotent")
    }

    func testStoppingLocalExecutionStopsTheProducersNotJustOneItem() {
        let id = UUID()
        let template = Task<Void, Never> { }
        model.templateExecutionTasks[id] = template
        model.repeatExecutionTasks[id] = Task<Void, Never> { }
        model.templateExecutionProgress[id] = (current: 2, total: 9)
        model.repeatExecutionProgress[id] = (current: 1, total: 3)
        model.pausedTemplateExecutions.insert(id)

        XCTAssertTrue(model.stopLocalExecution(for: id))
        XCTAssertTrue(template.isCancelled)
        XCTAssertNil(model.templateExecutionTasks[id])
        XCTAssertNil(model.repeatExecutionTasks[id])
        XCTAssertNil(model.templateExecutionProgress[id])
        XCTAssertNil(model.repeatExecutionProgress[id])
        XCTAssertFalse(model.pausedTemplateExecutions.contains(id))
        XCTAssertFalse(model.stopLocalExecution(for: id), "nothing left to stop")
    }

    func testOpeningAConversationByIDSelectsItOrWaitsForTheLoad() async throws {
        let present = convo(["open", "me"], title: "present")
        model.conversations = [present]
        let opened = expectation(forNotification: .conversationOpenedExternally, object: nil)
        model.openConversation(withID: present.id)
        await fulfillment(of: [opened], timeout: 5)
        XCTAssertEqual(model.current?.id, present.id)

        // A deep link that arrives before its conversation has loaded is parked…
        let later = convo(["arrives", "later"], title: "later")
        model.openConversation(withID: later.id)
        XCTAssertEqual(model.current?.id, present.id)

        // …and resolved once loading finishes.
        try FileManager.default.createDirectory(at: perFileDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(later).write(to: perFileDir.appendingPathComponent("\(later.id.uuidString).json"))
        try encoder.encode([ChatModel.ConversationIndexEntry(from: later)])
            .write(to: perFileDir.appendingPathComponent("index.json"))
        await model.loadConversationsAsync()
        XCTAssertEqual(model.current?.id, later.id)
    }
}
