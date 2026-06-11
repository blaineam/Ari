//
//  ConversationSpotlightTests.swift
//  AriTests
//
//  Tests for the Core Spotlight conversation indexing privacy policy:
//  - shouldIndex gate (regular / private / Fortress Mode)
//  - purge on mark-private and on delete (immediate)
//  - debounced, coalesced index updates
//  - one-shot launch rebuild + Fortress Mode launch purge
//
//  The searchable index is mocked behind ConversationSearchableIndex — these
//  tests NEVER touch the real on-device Spotlight index. All async work is
//  awaited through deterministic task handles (no sleeps, no polling).
//

import XCTest
import CoreSpotlight
@testable import Ari

// MARK: - Mock searchable index

/// Records every call. State is copied out of CSSearchableItem immediately so
/// nothing non-Sendable is retained; a lock keeps it safe across tasks.
final class MockSearchableIndex: ConversationSearchableIndex, @unchecked Sendable {
    struct IndexedItem {
        let uniqueIdentifier: String
        let title: String?
        let textContent: String?
    }

    private let lock = NSLock()
    private var _indexedBatches: [[IndexedItem]] = []
    private var _deletedIdentifiers: [String] = []
    private var _deleteAllCount = 0

    var indexedBatches: [[IndexedItem]] {
        lock.lock(); defer { lock.unlock() }
        return _indexedBatches
    }

    var deletedIdentifiers: [String] {
        lock.lock(); defer { lock.unlock() }
        return _deletedIdentifiers
    }

    var deleteAllCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _deleteAllCount
    }

    var allIndexedIdentifiers: [String] {
        indexedBatches.flatMap { $0 }.map(\.uniqueIdentifier)
    }

    func indexItems(_ items: [CSSearchableItem]) async throws {
        let batch = items.map {
            IndexedItem(uniqueIdentifier: $0.uniqueIdentifier,
                        title: $0.attributeSet.title,
                        textContent: $0.attributeSet.textContent)
        }
        lock.withLock { _indexedBatches.append(batch) }
    }

    func deleteItems(withIdentifiers identifiers: [String]) async throws {
        lock.withLock { _deletedIdentifiers.append(contentsOf: identifiers) }
    }

    func deleteAllConversationItems() async throws {
        lock.withLock { _deleteAllCount += 1 }
    }
}

// MARK: - Tests

@MainActor
final class ConversationSpotlightTests: XCTestCase {

    private var mock: MockSearchableIndex!
    private var fortressEnabled = false
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var indexer: ConversationSpotlightIndexer!

    override func setUp() async throws {
        try await super.setUp()
        mock = MockSearchableIndex()
        fortressEnabled = false
        defaultsSuiteName = "ConversationSpotlightTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        indexer = ConversationSpotlightIndexer(
            index: mock,
            isFortressModeEnabled: { [weak self] in self?.fortressEnabled ?? false },
            debounceNanoseconds: 1,
            defaults: defaults
        )
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        indexer = nil
        try await super.tearDown()
    }

    private func makeConversation(title: String = "Test Conversation",
                                  isPrivate: Bool = false,
                                  messageText: String = "Hello Spotlight") -> Conversation {
        var convo = Conversation()
        convo.title = title
        convo.isPrivate = isPrivate
        convo.messages.append(Message(content: messageText, isCurrentUser: true))
        return convo
    }

    // MARK: shouldIndex gate

    func testGateAllowsRegularConversation() {
        XCTAssertTrue(indexer.shouldIndex(makeConversation()))
    }

    func testGateBlocksPrivateConversation() {
        XCTAssertFalse(indexer.shouldIndex(makeConversation(isPrivate: true)))
    }

    func testGateBlocksAllConversationsWhileFortressModeActive() {
        fortressEnabled = true
        XCTAssertFalse(indexer.shouldIndex(makeConversation()))
        XCTAssertFalse(indexer.shouldIndex(makeConversation(isPrivate: true)))
    }

    // MARK: Debounced indexing

    func testDebouncedUpdatesAreCoalescedIntoOneBatch() async {
        var convo = makeConversation(title: "Version 1")
        let other = makeConversation(title: "Other Conversation")

        indexer.scheduleIndex(convo)
        convo.title = "Version 2"
        indexer.scheduleIndex(convo)   // same conversation again — must coalesce
        indexer.scheduleIndex(other)

        await indexer.awaitDebouncedFlush()

        XCTAssertEqual(mock.indexedBatches.count, 1, "Rapid updates must flush as a single batch")
        let batch = mock.indexedBatches[0]
        XCTAssertEqual(batch.count, 2)

        let convoItem = batch.first {
            $0.uniqueIdentifier == ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id)
        }
        XCTAssertEqual(convoItem?.title, "Version 2", "Coalescing must keep the latest snapshot")
        XCTAssertEqual(convoItem?.textContent?.contains("Hello Spotlight"), true)
    }

    func testFlushRechecksGateAfterStateChange() async {
        indexer.scheduleIndex(makeConversation())
        fortressEnabled = true   // state changed during the debounce window

        await indexer.flushPendingIndexUpdates()

        XCTAssertTrue(mock.indexedBatches.isEmpty, "Flush must re-apply the gate")
    }

    func testScheduleIndexOfPrivateConversationPurgesInstead() async {
        let convo = makeConversation(isPrivate: true)

        indexer.scheduleIndex(convo)
        await indexer.inFlightPurgeTask?.value
        await indexer.awaitDebouncedFlush()

        XCTAssertTrue(mock.indexedBatches.isEmpty, "Private conversations must never be indexed")
        XCTAssertTrue(mock.deletedIdentifiers.contains(
            ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id)))
    }

    // MARK: Purging

    func testPurgeRemovesItemAndCancelsPendingIndex() async {
        let convo = makeConversation()
        indexer.scheduleIndex(convo)

        await indexer.purgeNow(conversationID: convo.id)
        await indexer.awaitDebouncedFlush()

        XCTAssertEqual(mock.deletedIdentifiers,
                       [ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id)])
        XCTAssertTrue(mock.indexedBatches.isEmpty,
                      "A purged conversation must not be re-indexed by a pending flush")
    }

    func testChatModelDeletePurgesSpotlightItems() async {
        let saved = ConversationSpotlightIndexer.shared
        ConversationSpotlightIndexer.shared = indexer
        defer { ConversationSpotlightIndexer.shared = saved }

        // Insert directly: ChatModel.add() reuses an existing empty
        // conversation when the current one is empty, which would discard
        // this test conversation and its ID.
        let convo = makeConversation(title: "Spotlight Delete Test \(UUID().uuidString)")
        ChatModel.shared.conversations.insert(convo, at: 0)

        ChatModel.shared.remove(convo)
        await indexer.inFlightPurgeTask?.value

        XCTAssertTrue(mock.deletedIdentifiers.contains(
            ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id)),
            "USER POLICY: deleting a conversation must purge its Spotlight items")
    }

    func testChatModelMarkPrivatePurgesImmediately() async {
        let saved = ConversationSpotlightIndexer.shared
        ConversationSpotlightIndexer.shared = indexer
        defer { ConversationSpotlightIndexer.shared = saved }

        // Insert directly (see testChatModelDeletePurgesSpotlightItems).
        let convo = makeConversation(title: "Spotlight Privacy Test \(UUID().uuidString)")
        ChatModel.shared.conversations.insert(convo, at: 0)

        ChatModel.shared.setPrivacy(convo, isPrivate: true)
        await indexer.inFlightPurgeTask?.value

        XCTAssertTrue(mock.deletedIdentifiers.contains(
            ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id)),
            "USER POLICY: marking private must purge Spotlight items immediately")
        XCTAssertTrue(ChatModel.shared.privateConversations.contains(where: { $0.id == convo.id }))
        XCTAssertFalse(ChatModel.shared.conversations.contains(where: { $0.id == convo.id }))

        // Cleanup: remove the test conversation from the private store.
        if let privateStored = ChatModel.shared.privateConversations.first(where: { $0.id == convo.id }) {
            ChatModel.shared.removePrivateConversation(privateStored)
            await indexer.inFlightPurgeTask?.value
        }
    }

    // MARK: Fortress Mode

    func testFortressModeEnabledPurgesEntireConversationDomain() async {
        indexer.fortressModeDidChange(enabled: true)
        await indexer.inFlightPurgeTask?.value

        XCTAssertEqual(mock.deleteAllCount, 1)
        XCTAssertTrue(mock.indexedBatches.isEmpty)
    }

    func testFortressModeDisabledRebuildsIndex() async {
        indexer.fortressModeDidChange(enabled: false)
        await indexer.inFlightRebuildTask?.value

        XCTAssertEqual(mock.deleteAllCount, 1, "Rebuild must clear the domain before re-indexing")
        // Whatever got indexed must be regular conversations only.
        let privateIDs = Set(ChatModel.shared.privateConversations.map {
            ConversationSpotlightIndexer.uniqueIdentifier(for: $0.id)
        })
        XCTAssertTrue(privateIDs.isDisjoint(with: mock.allIndexedIdentifiers),
                      "Rebuild must never index private conversations")
    }

    // MARK: Launch maintenance / one-shot migration

    func testLaunchMaintenanceRebuildsFromNonPrivateConversationsOnceOnly() async {
        let regular = makeConversation(title: "Regular")
        let priv = makeConversation(title: "Private", isPrivate: true)

        indexer.performLaunchMaintenance(conversations: [regular, priv])
        await indexer.inFlightRebuildTask?.value

        XCTAssertEqual(mock.deleteAllCount, 1)
        XCTAssertEqual(mock.allIndexedIdentifiers,
                       [ConversationSpotlightIndexer.uniqueIdentifier(for: regular.id)],
                       "One-shot migration must index regular conversations only")

        // Second launch: flag is set, no further rebuild.
        indexer.performLaunchMaintenance(conversations: [regular, priv])
        await indexer.inFlightRebuildTask?.value
        XCTAssertEqual(mock.deleteAllCount, 1, "Migration pass must be one-shot")
        XCTAssertEqual(mock.indexedBatches.count, 1)
    }

    func testLaunchMaintenancePurgesWhenFortressModeActive() async {
        fortressEnabled = true

        indexer.performLaunchMaintenance(conversations: [makeConversation()])
        await indexer.inFlightPurgeTask?.value

        XCTAssertEqual(mock.deleteAllCount, 1)
        XCTAssertTrue(mock.indexedBatches.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: ConversationSpotlightIndexer.launchRebuildDefaultsKey),
                       "Fortress launch must not consume the one-shot migration flag")
    }

    // MARK: Item construction

    func testSearchableItemCarriesTitleAndTranscript() {
        let convo = makeConversation(title: "Trip Planning", messageText: "Pack the telescope")
        let item = ConversationSpotlightIndexer.searchableItem(for: convo)

        XCTAssertEqual(item.uniqueIdentifier,
                       ConversationSpotlightIndexer.uniqueIdentifier(for: convo.id))
        XCTAssertEqual(item.domainIdentifier, ConversationSpotlightIndexer.domainIdentifier)
        XCTAssertEqual(item.attributeSet.title, "Trip Planning")
        XCTAssertEqual(item.attributeSet.textContent?.contains("Pack the telescope"), true)
    }

    func testTranscriptIsCappedKeepingMostRecentText() {
        let filler = String(repeating: "a", count: ConversationSpotlightIndexer.maxTextContentLength)
        var convo = makeConversation(messageText: filler)
        convo.messages.append(Message(content: "RECENT-MARKER", isCurrentUser: false))

        let transcript = ConversationSpotlightIndexer.transcript(for: convo)

        XCTAssertEqual(transcript.count, ConversationSpotlightIndexer.maxTextContentLength)
        XCTAssertTrue(transcript.hasSuffix("RECENT-MARKER"),
                      "Cap must keep the newest text, not the oldest")
    }

    func testUniqueIdentifierRoundTrip() {
        let id = UUID()
        let unique = ConversationSpotlightIndexer.uniqueIdentifier(for: id)
        XCTAssertEqual(ConversationSpotlightIndexer.conversationID(fromUniqueIdentifier: unique), id)
        XCTAssertNil(ConversationSpotlightIndexer.conversationID(fromUniqueIdentifier: "unrelated-identifier"))
    }
}
