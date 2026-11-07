//
//  ConversationOrganizationTests.swift
//  AriTests
//
//  Pinning and archiving conversations: the drawer lists the OPEN conversation
//  first, then pinned, then the rest, then a collapsed Archived section. These
//  pin the layout rules, that pin and archive undo each other, that old
//  conversation files still load, and that a stale snapshot can't undo a pin.
//

import XCTest
@testable import Ari

final class ConversationOrganizationTests: XCTestCase {

    private func convo(_ title: String, pinned: Bool = false, archived: Bool = false,
                       organized: TimeInterval? = nil, isPrivate: Bool = false) -> Conversation {
        var c = Conversation(title: title, isPrivate: isPrivate)
        c.isPinned = pinned
        c.isArchived = archived
        c.organizationModified = organized.map { Date(timeIntervalSince1970: $0) }
        return c
    }

    private func titles(_ list: [Conversation]) -> [String] { list.map(\.title) }

    // MARK: - Layout

    func testTheOpenConversationComesFirstThenPinnedThenTheRestThenArchived() {
        let open = convo("open")
        let list = [
            convo("a"), open, convo("archived 1", archived: true),
            convo("pinned 1", pinned: true, organized: 100), convo("b"),
        ]
        let layout = ConversationListLayout(list, currentID: open.id)
        XCTAssertEqual(layout.current?.title, "open")
        XCTAssertEqual(titles(layout.pinned), ["pinned 1"])
        XCTAssertEqual(titles(layout.others), ["a", "b"], "the rest keep the order they came in")
        XCTAssertEqual(titles(layout.archived), ["archived 1"])
    }

    func testTheOpenConversationIsNeverRepeatedBelow() {
        let open = convo("open", pinned: true, organized: 5)
        let layout = ConversationListLayout([open, convo("x")], currentID: open.id)
        XCTAssertEqual(layout.current?.title, "open")
        XCTAssertTrue(layout.pinned.isEmpty, "it is already on top; it must not appear in Pinned too")
        XCTAssertEqual(titles(layout.others), ["x"])
    }

    func testAnArchivedConversationYouAreLookingAtIsNotHiddenAway() {
        let open = convo("open", archived: true, organized: 5)
        let layout = ConversationListLayout([convo("x"), open], currentID: open.id)
        XCTAssertEqual(layout.current?.title, "open")
        XCTAssertTrue(layout.archived.isEmpty, "the collapsed section must not swallow the open conversation")
    }

    func testPinnedConversationsKeepTheirPinOrderSoOpeningOneDoesNotMakeItJump() {
        let list = [
            convo("pinned first", pinned: true, organized: 100),
            convo("pinned last", pinned: true, organized: 300),
            convo("pinned middle", pinned: true, organized: 200),
        ]
        let layout = ConversationListLayout(list, currentID: nil)
        XCTAssertEqual(titles(layout.pinned), ["pinned last", "pinned middle", "pinned first"],
                       "most recently pinned first")
    }

    func testPinsWithNoTimestampKeepTheirListOrder() {
        let list = [convo("p1", pinned: true), convo("p2", pinned: true), convo("p3", pinned: true)]
        XCTAssertEqual(titles(ConversationListLayout(list, currentID: nil).pinned), ["p1", "p2", "p3"])
    }

    func testAnEmptyListAndNoOpenConversationAreFine() {
        let layout = ConversationListLayout([], currentID: UUID())
        XCTAssertNil(layout.current)
        XCTAssertTrue(layout.pinned.isEmpty && layout.others.isEmpty && layout.archived.isEmpty)
    }

    func testNormalAndPrivateListsAreLaidOutIndependently() {
        // Each drawer list is given only its own conversations, so pinning a
        // private one can never surface it in the normal list or vice versa.
        let normal = [convo("n1", pinned: true, organized: 1), convo("n2")]
        let priv = [convo("p1", archived: true, organized: 1, isPrivate: true), convo("p2", isPrivate: true)]
        let n = ConversationListLayout(normal, currentID: nil)
        let p = ConversationListLayout(priv, currentID: nil)
        XCTAssertEqual(titles(n.pinned), ["n1"]); XCTAssertTrue(n.archived.isEmpty)
        XCTAssertEqual(titles(p.archived), ["p1"]); XCTAssertTrue(p.pinned.isEmpty)
    }

    func testAConversationBothPinnedAndArchivedCountsAsArchived() {
        // Shouldn't happen (they exclude each other) but a merge of two
        // devices' copies must still land somewhere sensible, once.
        let both = convo("both", pinned: true, archived: true)
        let layout = ConversationListLayout([both], currentID: nil)
        XCTAssertEqual(titles(layout.archived), ["both"])
        XCTAssertTrue(layout.pinned.isEmpty)
    }

    // MARK: - Pin and archive undo each other

    func testPinningAnArchivedConversationBringsItBack() {
        var c = convo("c", archived: true)
        c.setPinned(true)
        XCTAssertTrue(c.isPinned)
        XCTAssertFalse(c.isArchived)
    }

    func testArchivingAPinnedConversationUnpinsIt() {
        var c = convo("c", pinned: true)
        c.setArchived(true)
        XCTAssertTrue(c.isArchived)
        XCTAssertFalse(c.isPinned)
    }

    func testUnpinningAndUnarchivingTouchOnlyTheirOwnFlag() {
        var c = convo("c", pinned: true)
        c.setPinned(false)
        XCTAssertFalse(c.isPinned); XCTAssertFalse(c.isArchived)
        var d = convo("d", archived: true)
        d.setArchived(false)
        XCTAssertFalse(d.isArchived); XCTAssertFalse(d.isPinned)
    }

    func testEveryChangeIsTimestamped() {
        var c = Conversation(title: "c")
        XCTAssertNil(c.organizationModified)
        let when = Date(timeIntervalSince1970: 1234)
        c.setPinned(true, at: when)
        XCTAssertEqual(c.organizationModified, when)
    }

    // MARK: - Reconciling with older snapshots

    func testANewerChoiceWinsAndAnOlderOneDoesNot() {
        var c = convo("c", pinned: true, organized: 200)
        c.adoptOrganization(from: .init(isPinned: false, isArchived: true, modified: Date(timeIntervalSince1970: 100)))
        XCTAssertTrue(c.isPinned, "an older record must not undo a newer pin")
        c.adoptOrganization(from: .init(isPinned: false, isArchived: true, modified: Date(timeIntervalSince1970: 300)))
        XCTAssertTrue(c.isArchived)
        XCTAssertFalse(c.isPinned)
        XCTAssertEqual(c.organizationModified, Date(timeIntervalSince1970: 300))
    }

    func testACopyThatWasNeverOrganizedTakesAnyChoice() {
        var c = convo("c")
        c.adoptOrganization(from: .init(isPinned: true, isArchived: false, modified: Date(timeIntervalSince1970: 1)))
        XCTAssertTrue(c.isPinned)
    }

    func testNoRecordChangesNothing() {
        var c = convo("c", pinned: true, organized: 5)
        c.adoptOrganization(from: nil)
        XCTAssertTrue(c.isPinned)
    }

    // MARK: - Saving and loading

    func testPinAndArchiveSurviveASaveAndLoad() throws {
        var c = Conversation(title: "kept")
        c.setPinned(true, at: Date(timeIntervalSince1970: 42))
        let restored = try JSONDecoder().decode(Conversation.self, from: try JSONEncoder().encode(c))
        XCTAssertTrue(restored.isPinned)
        XCTAssertFalse(restored.isArchived)
        XCTAssertEqual(restored.organizationModified, Date(timeIntervalSince1970: 42))
    }

    func testConversationsSavedBeforePinningExistedStillLoadAsUnpinned() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"old","messages":[],"history":[],"isPrivate":false}
        """.data(using: .utf8)!
        let c = try JSONDecoder().decode(Conversation.self, from: json)
        XCTAssertFalse(c.isPinned)
        XCTAssertFalse(c.isArchived)
        XCTAssertNil(c.organizationModified)
    }

    func testAnIndexWrittenBeforePinningExistedStillDecodes() throws {
        let json = """
        [{"id":"\(UUID().uuidString)","title":"old","lastAccessed":"2026-10-01T00:00:00Z","lastModified":"2026-10-01T00:00:00Z",
          "isPrivate":false,"messageCount":3,"hasUnreadMessages":false,"selectedProvider":"Local",
          "selectedModel":"gemma-4-e2b-it-4bit","codeSessionIsActive":false}]
        """.data(using: .utf8)!
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([ChatModel.ConversationIndexEntry].self, from: json)
        XCTAssertEqual(entries.count, 1)
        XCTAssertNil(entries[0].isPinned)
    }

    func testTheIndexRecordsPinnedAndArchived() {
        var c = Conversation(title: "x")
        c.setArchived(true)
        let entry = ChatModel.ConversationIndexEntry(from: c)
        XCTAssertEqual(entry.isArchived, true)
        XCTAssertEqual(entry.isPinned, false)
    }

    // MARK: - Reaching a running copy on another device

    private func withMessage(_ c: Conversation) -> Conversation {
        var c = c
        c.messages = [Message(content: "hello", isCurrentUser: true)]
        return c
    }

    func testAPinOnAnotherDeviceIsNotThrownAwayAsNothingNew() {
        let local = withMessage(convo("chat"))
        var incoming = local
        incoming.setPinned(true, at: Date(timeIntervalSince1970: 100))

        let merged = ConversationMerge.merged(incoming: incoming, into: local)
        XCTAssertEqual(merged?.isPinned, true, "a pin-only snapshot used to compare as unchanged")
        XCTAssertEqual(ConversationMerge.significance(from: local, to: incoming), .structural)
    }

    func testAnArchiveOnAnotherDeviceArrives() {
        let local = withMessage(convo("chat"))
        var incoming = local
        incoming.setArchived(true, at: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(ConversationMerge.merged(incoming: incoming, into: local)?.isArchived, true)
    }

    func testASnapshotCannotUndoAPinMadeHere() {
        var local = withMessage(convo("chat"))
        local.setPinned(true, at: Date(timeIntervalSince1970: 200))
        // A dispatch snapshot from before the pin, with a new message.
        var incoming = withMessage(convo("chat"))
        incoming.id = local.id
        incoming.messages = local.messages + [Message(content: "answer", isCurrentUser: false)]
        incoming.setPinned(false, at: Date(timeIntervalSince1970: 100))

        let merged = ConversationMerge.merged(incoming: incoming, into: local)
        XCTAssertEqual(merged?.isPinned, true)
        XCTAssertEqual(merged?.messages.count, 2)
    }

    func testAPayloadOlderForMessagesStillCarriesTheNewerPin() {
        var local = withMessage(convo("chat"))
        local.lastModified = Date(timeIntervalSince1970: 500)
        var incoming = local
        incoming.lastModified = Date(timeIntervalSince1970: 400)   // older by lastModified
        incoming.setPinned(true, at: Date(timeIntervalSince1970: 300))

        let outcome = ConversationPayloadMerge.resolve(
            incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        guard case .apply(let applied) = outcome else {
            return XCTFail("a pin newer than the local copy's must be applied, got \(outcome)")
        }
        XCTAssertTrue(applied.isPinned)
        XCTAssertEqual(applied.lastModified, local.lastModified, "local scalars still stand")
    }

    func testAnOlderPayloadWithNothingNewIsStillIgnored() {
        var local = withMessage(convo("chat"))
        local.setPinned(true, at: Date(timeIntervalSince1970: 300))
        local.lastModified = Date(timeIntervalSince1970: 500)
        var incoming = local
        incoming.lastModified = Date(timeIntervalSince1970: 400)
        incoming.setPinned(false, at: Date(timeIntervalSince1970: 200))

        let outcome = ConversationPayloadMerge.resolve(
            incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        guard case .ignoredStale = outcome else { return XCTFail("expected ignoredStale, got \(outcome)") }
    }

    // MARK: - The index

    func testTheIndexRecordsWhenTheChoiceWasMade() {
        var c = convo("chat")
        c.setPinned(true, at: Date(timeIntervalSince1970: 123))
        let entry = ChatModel.ConversationIndexEntry(from: c)
        XCTAssertEqual(entry.organizationModified, Date(timeIntervalSince1970: 123))
        XCTAssertEqual(entry.organization?.isPinned, true)
    }

    func testAnIndexEntryFromBuilds747To753StandsInLastModifiedForTheTime() {
        var c = convo("chat", pinned: true)
        c.lastModified = Date(timeIntervalSince1970: 77)
        var entry = ChatModel.ConversationIndexEntry(from: c)
        entry.organizationModified = nil   // written before the time was recorded
        XCTAssertEqual(entry.organization?.modified, Date(timeIntervalSince1970: 77))

        entry.isPinned = false
        XCTAssertNil(entry.organization, "an entry that was never organized has no choice to adopt")
    }

    func testWritingTheIndexDoesNotLetAnOlderAnswerBeatANewerOne() throws {
        var theirs = convo("chat")
        theirs.setPinned(true, at: Date(timeIntervalSince1970: 900))
        var mine = theirs                     // this device's stale copy of the same conversation
        mine.isPinned = false
        mine.organizationModified = Date(timeIntervalSince1970: 100)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let written = ConversationStoreRepair.preservingIndex(
            [ChatModel.ConversationIndexEntry(from: mine)],
            existing: [ChatModel.ConversationIndexEntry(from: theirs)],
            directory: dir, held: [mine.id], deleted: [])
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first?.isPinned, true)
        XCTAssertEqual(written.first?.organizationModified, Date(timeIntervalSince1970: 900))
    }

    func testWritingTheIndexKeepsThisDevicesNewerChoice() throws {
        var theirs = convo("chat")
        theirs.setPinned(true, at: Date(timeIntervalSince1970: 100))
        var mine = theirs
        mine.setArchived(true, at: Date(timeIntervalSince1970: 900))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let written = ConversationStoreRepair.preservingIndex(
            [ChatModel.ConversationIndexEntry(from: mine)],
            existing: [ChatModel.ConversationIndexEntry(from: theirs)],
            directory: dir, held: [mine.id], deleted: [])
        XCTAssertEqual(written.first?.isArchived, true)
        XCTAssertEqual(written.first?.isPinned, false)
    }
}

@MainActor
final class ConversationOrganizationStoreTests: XCTestCase {

    func testAStaleSnapshotCannotUndoAPin() {
        let model = ChatModel.shared
        var c = Conversation(title: "pin me \(UUID().uuidString.prefix(6))")
        c.messages = [Message(content: "hello", isCurrentUser: true)]
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == c.id }) { model.remove(stored) } }

        // A generation captured the conversation when it started…
        let snapshot = c
        // …the user pins it while that runs…
        model.setPinned(true, for: c.id)
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isPinned, true)

        // …and the generation finishes, writing the whole old copy back.
        var stale = snapshot
        stale.messages.append(Message(content: "answer", isCurrentUser: false))
        model.update(stale)

        let stored = model.conversations.first { $0.id == c.id }
        XCTAssertEqual(stored?.isPinned, true, "the pin must survive a write of an older snapshot")
        XCTAssertEqual(stored?.messages.count, 2, "…while the new message still lands")
    }

    func testArchivingThenPinningLeavesItPinnedAndNotArchived() {
        let model = ChatModel.shared
        let c = Conversation(title: "toggle \(UUID().uuidString.prefix(6))")
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == c.id }) { model.remove(stored) } }

        model.setArchived(true, for: c.id)
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isArchived, true)
        model.setPinned(true, for: c.id)
        let stored = model.conversations.first { $0.id == c.id }
        XCTAssertEqual(stored?.isPinned, true)
        XCTAssertEqual(stored?.isArchived, false)
    }

    func testAChoiceFromAnotherDeviceReachesTheRunningApp() {
        let model = ChatModel.shared
        let c = Conversation(title: "remote pin \(UUID().uuidString.prefix(6))")
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == c.id }) { model.remove(stored) } }

        let changed = model.applyRemoteOrganization([
            c.id: Conversation.Organization(isPinned: true, isArchived: false,
                                            modified: Date().addingTimeInterval(60))
        ])
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isPinned, true)

        // A snapshot taken before it arrived must not put the old state back.
        var stale = c
        stale.messages.append(Message(content: "later", isCurrentUser: true))
        model.update(stale)
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isPinned, true)
    }

    func testAnOlderChoiceFromTheIndexDoesNotOverrideALocalOne() {
        let model = ChatModel.shared
        let c = Conversation(title: "local wins \(UUID().uuidString.prefix(6))")
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == c.id }) { model.remove(stored) } }

        model.setArchived(true, for: c.id)
        let changed = model.applyRemoteOrganization([
            c.id: Conversation.Organization(isPinned: true, isArchived: false,
                                            modified: Date().addingTimeInterval(-3600))
        ])
        XCTAssertEqual(changed, 0)
        let stored = model.conversations.first { $0.id == c.id }
        XCTAssertEqual(stored?.isArchived, true)
        XCTAssertEqual(stored?.isPinned, false)
    }
}
