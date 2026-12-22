//
//  ConversationCloudArrivalsTests.swift
//  AriTests
//
//  An iPhone showed no conversations while the Mac showed them all: the
//  folder was read once per launch, and whatever iCloud delivered after that
//  read stayed out of the list. These run the real load against a temp folder
//  standing in for the iCloud container, with files that are only iCloud
//  placeholders at launch and land afterwards.
//

import XCTest
@testable import Ari

@MainActor
final class ConversationCloudArrivalsTests: XCTestCase {

    private var model: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedListing: Set<String>?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("arrivals-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        savedConversations = model.conversations
        savedPrivate = model.privateConversations
        savedCurrent = model.current
        savedListing = ConversationCloudListing.shared.names
        ConversationCloudListing.shared.record(nil)
        iCloudManager.shared.documentsDirectoryOverride = root
        iCloudManager.shared.overrideStandsInForICloud = true
        model.conversations = [Conversation()]
        model.privateConversations = []
        model.current = model.conversations.first
    }

    override func tearDown() async throws {
        model.saveDebounceTask?.cancel()
        // A load that finds a listing looks again on its own; let that finish
        // here, not in the middle of the next test.
        ConversationCloudListing.shared.record(nil)
        await model.adoptArrivedConversations()
        await Task.yield()
        model.fileIOQueue.sync {}
        iCloudManager.shared.overrideStandsInForICloud = false
        iCloudManager.shared.documentsDirectoryOverride = nil
        ConversationCloudListing.shared.record(savedListing)
        model.conversations = savedConversations
        model.privateConversations = savedPrivate
        model.current = savedCurrent
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private var folder: URL { root.appendingPathComponent("conversations", isDirectory: true) }
    private var indexURL: URL { folder.appendingPathComponent("index.json") }
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()

    private func convo(_ title: String, isPrivate: Bool = false, accessed: TimeInterval = 1_700_000_000) -> Conversation {
        let date = Date(timeIntervalSince1970: accessed)
        return Conversation(title: title,
                            messages: [Message(content: "\(title) q", isCurrentUser: true),
                                       Message(content: "\(title) a", isCurrentUser: false)],
                            isPrivate: isPrivate, lastModified: date, lastAccessed: date)
    }

    private func fileURL(_ c: Conversation) -> URL {
        folder.appendingPathComponent("\(c.id.uuidString).\(c.isPrivate ? "encrypted" : "json")")
    }

    /// iCloud's stand-in for a file that is not on this device yet.
    private func leaveInCloud(_ url: URL) throws {
        try Data().write(to: ConversationStoreRepair.placeholder(for: url))
    }

    private func deliver(_ c: Conversation) throws {
        let json = try encoder.encode(c)
        try (c.isPrivate ? EncryptionManager.shared.encrypt(json) : json).write(to: fileURL(c))
        try? FileManager.default.removeItem(at: ConversationStoreRepair.placeholder(for: fileURL(c)))
    }

    private func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            result[name] = try Data(contentsOf: folder.appendingPathComponent(name))
        }
        return result
    }

    // MARK: - The reported bug

    func testConversationsThatLandAfterTheLaunchReadAppearWithoutARelaunch() async throws {
        let regular = convo("from the mac")
        let secret = convo("private from the mac", isPrivate: true)
        try leaveInCloud(indexURL)
        try leaveInCloud(fileURL(regular))
        try leaveInCloud(fileURL(secret))

        await model.loadConversationsAsync()
        XCTAssertFalse(model.conversations.contains { $0.id == regular.id }, "precondition: nothing had arrived")
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path), "no index over the one in iCloud")

        // The index is still on its way: the files alone must be enough.
        try deliver(regular)
        try deliver(secret)
        let result = await model.adoptArrivedConversations()

        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(result.stillInCloud, 0)
        XCTAssertEqual(model.conversations.first { $0.id == regular.id }?.messages.map(\.content),
                       ["from the mac q", "from the mac a"])
        XCTAssertEqual(model.privateConversations.map(\.id), [secret.id], "and private ones stay in the private list")
        XCTAssertFalse(model.conversations.contains { $0.id == secret.id })
    }

    func testAFolderNotDeliveredYetIsNotAFreshInstall() async throws {
        try FileManager.default.removeItem(at: folder)

        await model.loadConversationsAsync()

        XCTAssertTrue(model.loadAwaitsICloud)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path),
                       "an empty index here would travel to every other device")
    }

    func testAnOldSingleFileIsNotMigratedOverAStoreICloudHasNotDelivered() async throws {
        let old = convo("old copy")
        let legacy = root.appendingPathComponent("conversations.json")
        try JSONEncoder().encode([old]).write(to: legacy)
        ConversationCloudListing.shared.record(["index.json", "\(old.id.uuidString).json"])

        await model.loadConversationsAsync()

        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path), "left alone, not renamed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(old).path),
                       "the newer copy in iCloud must not be written over")
    }

    func testWhenICloudReallyHasNothingTheOldSingleFileMigrates() async throws {
        let old = convo("old copy")
        try JSONEncoder().encode([old]).write(to: root.appendingPathComponent("conversations.json"))
        ConversationCloudListing.shared.record([])

        await model.loadConversationsAsync()

        XCTAssertTrue(model.conversations.contains { $0.id == old.id })
        XCTAssertFalse(model.loadAwaitsICloud)
    }

    // MARK: - An arrival only adds

    func testAnArrivalWritesNothingAndLeavesWhatIsOpenAlone() async throws {
        var open = convo("open here", accessed: 3_000)
        let newer = convo("newer", accessed: 4_000)
        let older = convo("older", accessed: 1_000)
        try deliver(open)
        try deliver(newer)
        try deliver(older)
        // Edited here since that file was written.
        open.messages.append(Message(content: "typed on the phone", isCurrentUser: true))
        model.conversations = [open]
        model.current = open
        let before = try contents()

        let result = await model.adoptArrivedConversations()

        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(model.conversations.map(\.id), [newer.id, open.id, older.id], "placed by last use")
        XCTAssertEqual(model.conversations[1].messages.last?.content, "typed on the phone",
                       "the copy in memory wins over the file")
        XCTAssertEqual(model.current?.id, open.id)
        XCTAssertEqual(try contents(), before, "the shared folder is untouched")

        let again = await model.adoptArrivedConversations()
        XCTAssertEqual(again.added, 0, "nothing is added twice")
    }

    func testAPrivateFileNoKeyOpensIsLeftInPlace() async throws {
        let name = "\(UUID().uuidString).encrypted"
        let foreign = Data(repeating: 7, count: 80)
        try foreign.write(to: folder.appendingPathComponent(name))

        let result = await model.adoptArrivedConversations()

        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(result.stillInCloud, 0, "it is here, just not readable")
        XCTAssertEqual(try contents(), [name: foreign])
    }

    // MARK: - The rules, without the model

    func testDeletedConversationsDoNotComeBack() throws {
        let gone = convo("deleted here")
        try deliver(gone)
        let arrivals = ConversationStoreRepair.arrivedConversations(
            in: folder, held: [], deleted: [gone.id], decrypt: { $0 })
        XCTAssertTrue(arrivals.found.isEmpty)
    }

    func testFilesOnlyICloudKnowsOfAreCountedAsStillThere() throws {
        let here = convo("here")
        let placeholder = convo("placeholder")
        let unseen = convo("unseen")
        try deliver(here)
        try leaveInCloud(fileURL(placeholder))
        let listing: Set<String> = ["index.json", "\(here.id.uuidString).json",
                                    "\(placeholder.id.uuidString).json", "\(unseen.id.uuidString).json"]
        let arrivals = ConversationStoreRepair.arrivedConversations(
            in: folder, held: [], deleted: [], listing: listing, decrypt: { $0 })
        XCTAssertEqual(arrivals.found.map(\.id), [here.id])
        XCTAssertEqual(arrivals.stillInCloud, 2)
    }

    func testAFileIsNotCreatedWhereICloudHasOneOrHasNotSaid() throws {
        let url = folder.appendingPathComponent("index.json")
        XCTAssertFalse(ConversationStoreRepair.mayCreate(url, inICloud: true, listing: nil))
        XCTAssertFalse(ConversationStoreRepair.mayCreate(url, inICloud: true, listing: ["index.json"]))
        XCTAssertTrue(ConversationStoreRepair.mayCreate(url, inICloud: true, listing: []))
        XCTAssertTrue(ConversationStoreRepair.mayCreate(url, inICloud: false, listing: nil), "local storage has no one to ask")

        try Data("[]".utf8).write(to: url)
        XCTAssertTrue(ConversationStoreRepair.mayCreate(url, inICloud: true, listing: nil), "an ordinary save of a file that is here")
    }

    func testOnlyTheConversationsFolderCounts() {
        let documents = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/iCloud~Ari/Documents")
        XCTAssertTrue(ConversationCloudWatcher.isInConversationsFolder(
            documents.appendingPathComponent("conversations/index.json")))
        XCTAssertFalse(ConversationCloudWatcher.isInConversationsFolder(
            documents.appendingPathComponent("ConversationSync/index.json")))
        XCTAssertFalse(ConversationCloudWatcher.isInConversationsFolder(
            documents.appendingPathComponent("conversations/old/index.json")))
        XCTAssertEqual(ConversationStoreRepair.nameBehindPlaceholder(".index.json.icloud"), "index.json")
        XCTAssertNil(ConversationStoreRepair.nameBehindPlaceholder("index.json"))
    }
}
