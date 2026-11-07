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

    // MARK: - Snapshots between devices

    /// Stands in for the AES-GCM the app uses: reversible, and visibly not the
    /// plaintext, so a test can tell encrypted from clear.
    private let seal: (Data) throws -> Data = { Data("sealed:".utf8) + $0 }
    private let unseal: (Data) throws -> Data = { Data($0.dropFirst("sealed:".utf8.count)) }

    private func organized(_ title: String, pinned: Bool? = nil, archived: Bool? = nil,
                           at seconds: TimeInterval = 100, isPrivate: Bool = false) -> Conversation {
        var c = Conversation(title: title, isPrivate: isPrivate)
        if let pinned { c.setPinned(pinned, at: Date(timeIntervalSince1970: seconds)) }
        if let archived { c.setArchived(archived, at: Date(timeIntervalSince1970: seconds)) }
        return c
    }

    func testASnapshotCarriesEveryChoiceAndNothingElse() throws {
        let pinned = organized("pinned", pinned: true)
        let archived = organized("archived", archived: true)
        let unpinned = organized("unpinned", pinned: false)        // a choice, and one that must travel
        let untouched = convo("untouched")                          // never organized

        let messages = OrganizationSnapshot.messages(
            regular: [pinned, archived, unpinned, untouched], privates: [],
            sourceDeviceID: "mac", encrypt: seal)
        XCTAssertEqual(messages.count, 1)
        let found = messages[0].organizations(decrypt: unseal)
        XCTAssertEqual(found[pinned.id]?.isPinned, true)
        XCTAssertEqual(found[archived.id]?.isArchived, true)
        XCTAssertEqual(found[unpinned.id]?.isPinned, false)
        XCTAssertNotNil(found[unpinned.id], "an un-pin has to reach the other device too")
        XCTAssertNil(found[untouched.id])
    }

    func testTheTimeOfAChoiceSurvivesTheTripExactly() throws {
        var c = convo("precise")
        let when = Date(timeIntervalSince1970: 1_793_912_242.123456)
        c.setPinned(true, at: when)
        let message = OrganizationSnapshot.messages(
            regular: [c], privates: [], sourceDeviceID: "mac", encrypt: seal)[0]
        let data = try JSONEncoder().encode(message)
        let back = try JSONDecoder().decode(OrganizationSnapshot.self, from: data)
        XCTAssertEqual(back.organizations(decrypt: unseal)[c.id]?.modified, when,
                       "a truncated time would read as older than the choice it came from")
    }

    func testPrivateChoicesTravelOnlyEncrypted() throws {
        let secret = organized("secret", pinned: true, isPrivate: true)
        let messages = OrganizationSnapshot.messages(
            regular: [], privates: [secret], sourceDeviceID: "mac", encrypt: seal)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].entries.isEmpty, "no private entry may sit in the clear")
        let wire = try JSONEncoder().encode(messages[0])
        XCTAssertNil(String(data: wire, encoding: .utf8)?.range(of: secret.id.uuidString),
                     "a private conversation's id must not appear in the message")
        XCTAssertEqual(messages[0].organizations(decrypt: unseal)[secret.id]?.isPinned, true)
    }

    func testPrivateChoicesAreLeftOutWhenThereIsNoKey() {
        struct NoKey: Error {}
        let secret = organized("secret", pinned: true, isPrivate: true)
        let plain = organized("plain", pinned: true)
        let messages = OrganizationSnapshot.messages(
            regular: [plain], privates: [secret], sourceDeviceID: "mac",
            encrypt: { _ in throw NoKey() })
        XCTAssertEqual(messages.count, 1, "only the regular entries go out")
        XCTAssertNil(messages[0].privateBlob)
    }

    func testAMessageThatCannotBeDecryptedStillGivesTheRegularChoices() {
        struct WrongKey: Error {}
        let plain = organized("plain", pinned: true)
        let secret = organized("secret", pinned: true, isPrivate: true)
        let all = OrganizationSnapshot.messages(
            regular: [plain], privates: [secret], sourceDeviceID: "mac", encrypt: seal)
        var found: [UUID: Conversation.Organization] = [:]
        for m in all { found.merge(m.organizations(decrypt: { _ in throw WrongKey() })) { $1 } }
        XCTAssertEqual(found[plain.id]?.isPinned, true)
        XCTAssertNil(found[secret.id], "a device without the key just doesn't learn private choices")
    }

    func testALargeLibraryIsSplitAndEveryMessageFitsTheCloudKitBudget() throws {
        let regular = (0..<650).map { organized("r\($0)", archived: true) }
        let privates = (0..<650).map { organized("p\($0)", pinned: true, isPrivate: true) }
        let messages = OrganizationSnapshot.messages(
            regular: regular, privates: privates, sourceDeviceID: "mac", encrypt: seal)

        XCTAssertEqual(messages.count, 6, "three of regular, three of private")
        var all: [UUID: Conversation.Organization] = [:]
        for message in messages {
            let size = try JSONEncoder().encode(message).count
            XCTAssertLessThan(size, CloudKitSignalService.maxPayloadSize,
                              "one message must fit a CloudKit record, got \(size) bytes")
            all.merge(message.organizations(decrypt: unseal)) { $1 }
        }
        XCTAssertEqual(all.count, 1300, "nothing is lost to the split")
    }

    func testAnEmptyLibraryPublishesNothing() {
        XCTAssertTrue(OrganizationSnapshot.messages(
            regular: [convo("a")], privates: [], sourceDeviceID: "mac", encrypt: seal).isEmpty)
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

    func testAChoiceForAConversationNotLoadedYetIsAppliedWhenItLoads() {
        let model = ChatModel.shared
        let id = UUID()
        // A snapshot arrives during launch, before the conversation is in memory.
        let changed = model.applyRemoteOrganization([
            id: Conversation.Organization(isPinned: true, isArchived: false,
                                          modified: Date().addingTimeInterval(60))
        ])
        XCTAssertEqual(changed, 0, "nothing to change yet")

        // The load then brings the conversation in, as the file had it.
        var c = Conversation(id: id, title: "late \(UUID().uuidString.prefix(6))")
        c.messages = [Message(content: "hello", isCurrentUser: true)]
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == id }) { model.remove(stored) } }

        model.reapplyLatestOrganization()
        XCTAssertEqual(model.conversations.first { $0.id == id }?.isPinned, true)
    }

    func testASnapshotFromAnotherDeviceIsAppliedAndYourOwnIsIgnored() throws {
        let model = ChatModel.shared
        let c = Conversation(title: "snapshot \(UUID().uuidString.prefix(6))")
        model.conversations.append(c)
        defer { if let stored = model.conversations.first(where: { $0.id == c.id }) { model.remove(stored) } }

        var choice = c
        choice.setPinned(true, at: Date().addingTimeInterval(60))
        let encode: (String) throws -> Data = { source in
            var message = OrganizationSnapshot.messages(
                regular: [choice], privates: [], sourceDeviceID: source,
                encrypt: { $0 })[0]
            message.sourceDeviceID = source
            return try JSONEncoder().encode(message)
        }

        XCTAssertEqual(ConversationOrganizationSync.shared.applyRemote(try encode(DeviceIdentification.deviceID)), 0,
                       "this device's own snapshot coming back changes nothing")
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isPinned, false)

        XCTAssertEqual(ConversationOrganizationSync.shared.applyRemote(try encode("some-other-device")), 1)
        XCTAssertEqual(model.conversations.first { $0.id == c.id }?.isPinned, true)
        XCTAssertEqual(ConversationOrganizationSync.shared.applyRemote(Data("not json".utf8)), 0)
        XCTAssertEqual(ConversationOrganizationSync.shared.applyRemote(nil), 0)
    }
}
