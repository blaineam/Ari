//
//  ConversationPayloadSyncTests.swift
//  AriTests
//
//  The rules that decide what a conversation arriving over the LAN is allowed
//  to do to the copy already on this device.
//
//  This path exists because `conversationSync` was a bare poke — the id of a
//  conversation, meaning "re-read the file" — while the file itself came
//  through iCloud Drive on its own schedule. Carrying the content directly
//  makes it fast, and makes the merge the only thing standing between "fast"
//  and "a stale snapshot quietly undoing work". The bug class is already
//  familiar here: `QueuedPrompt.pauseChangedAt` exists because an older copy
//  kept re-applying a pause the user had already cleared.
//

import XCTest
@testable import Ari

final class ConversationPayloadMergeTests: XCTestCase {

    // MARK: Fixtures

    private func conversation(
        id: UUID = UUID(),
        modified: TimeInterval,
        messages: [Message] = [],
        title: String = "Chat"
    ) -> Conversation {
        var conversation = Conversation()
        conversation.id = id
        conversation.title = title
        conversation.messages = messages
        conversation.lastModified = Date(timeIntervalSince1970: modified)
        return conversation
    }

    private func message(
        id: UUID = UUID(),
        _ content: String,
        fromUser: Bool = false,
        at seconds: TimeInterval = 0
    ) -> Message {
        var message = Message(content: content, isCurrentUser: fromUser)
        message.id = id
        message.timestamp = Date(timeIntervalSince1970: seconds)
        return message
    }

    private func applied(_ outcome: ConversationPayloadMerge.Outcome) throws -> Conversation {
        guard case .apply(let conversation) = outcome else {
            return try XCTUnwrap(nil as Conversation?, "expected .apply, got \(outcome)")
        }
        return conversation
    }

    // MARK: Newer wins

    /// The whole point: a peer snapshot made after this device's copy replaces
    /// the content of the messages it knows about.
    func testNewerSnapshotWins() throws {
        let messageID = UUID()
        let convoID = UUID()
        let local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "Let me ch")])
        var incoming = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "Let me check the logs")])
        incoming.title = "Log hunt"

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.messages.count, 1)
        XCTAssertEqual(merged.messages.first?.content, "Let me check the logs")
        XCTAssertEqual(merged.title, "Log hunt", "A newer snapshot's scalars win too")
    }

    /// The failure this rule exists to prevent. An older snapshot must not put
    /// back the text — or the title — that a newer local edit replaced.
    func testOlderSnapshotCannotOverwriteNewerLocal() {
        let messageID = UUID()
        let convoID = UUID()
        let local = conversation(id: convoID, modified: 300, messages: [message(id: messageID, "final answer")], title: "Current")
        let incoming = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "half an ans")], title: "Stale")

        let outcome = ConversationPayloadMerge.resolve(
            incoming: incoming, isPartial: false, into: local, isDeletedLocally: false
        )

        XCTAssertEqual(outcome, .ignoredStale)
    }

    /// Ties keep the local copy — the same convention `QueuedPrompt.newerPause`
    /// uses, and for the same reason: an equal timestamp is not evidence that
    /// the other side is ahead.
    func testEqualTimestampKeepsLocal() {
        let messageID = UUID()
        let convoID = UUID()
        let local = conversation(id: convoID, modified: 500, messages: [message(id: messageID, "mine")])
        let incoming = conversation(id: convoID, modified: 500, messages: [message(id: messageID, "theirs")])

        XCTAssertEqual(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false),
            .ignoredStale
        )
    }

    /// An OLDER snapshot may still be the only place a message exists — a
    /// device that has been offline holds real messages under an old
    /// `lastModified`. Losing them to a timestamp comparison would be a worse
    /// bug than the one newer-wins prevents.
    func testOlderSnapshotStillContributesUnseenMessages() throws {
        let convoID = UUID()
        let shared = UUID()
        let local = conversation(
            id: convoID, modified: 300,
            messages: [message(id: shared, "shared", at: 10), message("typed here", fromUser: true, at: 30)]
        )
        let incoming = conversation(
            id: convoID, modified: 200,
            messages: [message(id: shared, "shared (stale rewrite)", at: 10), message("from the other device", at: 20)]
        )

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.messages.count, 3, "the unseen message is taken")
        XCTAssertEqual(
            merged.messages.first(where: { $0.id == shared })?.content, "shared",
            "but the stale copy still may not rewrite a message this device already has"
        )
        XCTAssertEqual(
            merged.messages.map(\.content),
            ["shared", "from the other device", "typed here"],
            "merged messages stay in timestamp order"
        )
    }

    // MARK: Concurrent edits

    /// Both devices appended while neither had seen the other. Nothing is lost
    /// in either direction, and no message is duplicated.
    func testConcurrentEditsOnBothSidesKeepEverything() throws {
        let convoID = UUID()
        let shared = UUID()
        let local = conversation(
            id: convoID, modified: 100,
            messages: [message(id: shared, "opening", at: 1), message("asked on the Mac", fromUser: true, at: 5)]
        )
        let incoming = conversation(
            id: convoID, modified: 200,
            messages: [message(id: shared, "opening", at: 1), message("asked on the phone", fromUser: true, at: 6)]
        )

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.messages.count, 3)
        XCTAssertEqual(Set(merged.messages.map(\.id)).count, 3, "no message may be duplicated")
        XCTAssertEqual(
            merged.messages.map(\.content),
            ["opening", "asked on the Mac", "asked on the phone"]
        )
    }

    /// Applying the same payload twice is a no-op, so a snapshot arriving over
    /// LAN and again over the file path costs nothing.
    func testApplyingTheSamePayloadTwiceIsANoOp() throws {
        let convoID = UUID()
        let messageID = UUID()
        let local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "a")])
        let incoming = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "ab")])

        let first = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )
        let second = ConversationPayloadMerge.resolve(
            incoming: incoming, isPartial: false, into: first, isDeletedLocally: false
        )

        XCTAssertEqual(second, .ignoredStale, "the second delivery finds nothing left to do")
    }

    /// Out-of-order delivery converges: applying the older snapshot after the
    /// newer one leaves the newer content in place.
    func testOutOfOrderDeliveryConverges() throws {
        let convoID = UUID()
        let messageID = UUID()
        let local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "a")])
        let newer = conversation(id: convoID, modified: 300, messages: [message(id: messageID, "abc")])
        let older = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "ab")])

        let afterNewer = try applied(
            ConversationPayloadMerge.resolve(incoming: newer, isPartial: false, into: local, isDeletedLocally: false)
        )
        let afterOlder = ConversationPayloadMerge.resolve(
            incoming: older, isPartial: false, into: afterNewer, isDeletedLocally: false
        )

        XCTAssertEqual(afterOlder, .ignoredStale)
        XCTAssertEqual(afterNewer.messages.first?.content, "abc")
    }

    // MARK: Deletion

    /// A conversation deleted here is never put back by a peer that hasn't
    /// heard about the deletion yet.
    func testDeletedConversationIsNotResurrected() {
        let incoming = conversation(modified: 900, messages: [message("still here")])

        XCTAssertEqual(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: nil, isDeletedLocally: true),
            .ignoredDeleted
        )
    }

    /// …including when a copy is somehow still in memory. The tombstone wins
    /// over the merge, not the other way round.
    func testDeletionBeatsAnOtherwiseApplicableSnapshot() {
        let convoID = UUID()
        let local = conversation(id: convoID, modified: 100, messages: [message("old")])
        let incoming = conversation(id: convoID, modified: 900, messages: [message("new")])

        XCTAssertEqual(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: true),
            .ignoredDeleted
        )
    }

    // MARK: New and partial

    /// A conversation this device has never seen arrives whole.
    func testUnknownConversationIsTakenWhole() throws {
        let incoming = conversation(modified: 100, messages: [message("hello")])

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: nil, isDeletedLocally: false)
        )
        XCTAssertEqual(merged.id, incoming.id)
    }

    /// A trailing-window payload cannot CREATE a conversation — the older
    /// messages and the history aren't in it. The poke that ships alongside
    /// tells the receiver to read the file.
    func testPartialPayloadCannotCreateAConversation() {
        let incoming = conversation(modified: 100, messages: [message("tail only")])

        XCTAssertEqual(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: true, into: nil, isDeletedLocally: false),
            .ignoredIncomplete
        )
    }

    /// A trimmed snapshot carries no `history`; taking it as authoritative
    /// would blank what this device already has.
    func testPartialPayloadDoesNotBlankLocalHistory() throws {
        let convoID = UUID()
        let tailID = UUID()
        var local = conversation(id: convoID, modified: 100, messages: [message(id: tailID, "a", at: 5)])
        // `Ari.Chat` qualified: a package in the graph exports its own `Chat`,
        // and the unqualified name resolves to that one under @testable import.
        local.history = [Ari.Chat(role: .user, content: "the whole conversation so far")]

        var incoming = conversation(id: convoID, modified: 200, messages: [message(id: tailID, "ab", at: 5)])
        incoming.history = []

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: true, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.history.count, 1, "a trimmed payload must not erase local history")
        XCTAssertEqual(merged.messages.first?.content, "ab", "…while still applying the tail it did carry")
    }

    /// Messages older than the trailing window live only on this device, and a
    /// partial snapshot must not look like they were deleted.
    func testPartialPayloadKeepsMessagesOutsideTheWindow() throws {
        let convoID = UUID()
        let tailID = UUID()
        let local = conversation(
            id: convoID, modified: 100,
            messages: [
                message("way back", at: 1),
                message("older still", at: 2),
                message(id: tailID, "the tail", at: 3)
            ]
        )
        let incoming = conversation(id: convoID, modified: 200, messages: [message(id: tailID, "the tail, extended", at: 3)])

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: true, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.messages.count, 3)
        XCTAssertEqual(merged.messages.map(\.content), ["way back", "older still", "the tail, extended"])
    }

    // MARK: Device-local state

    /// Unsent typing belongs to the device it was typed on. A peer snapshot,
    /// however new, does not get to throw it away.
    func testLocalDraftSurvivesANewerSnapshot() throws {
        let convoID = UUID()
        let messageID = UUID()
        var local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "a")])
        local.draftPrompt = "half a question I haven't sent"

        var incoming = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "ab")])
        incoming.draftPrompt = nil

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.draftPrompt, "half a question I haven't sent")
    }

    /// Sticky remote-dispatch targeting is device-local too — inherited from
    /// `ConversationMerge`, pinned here so the payload path can't lose it.
    func testStickyDispatchFieldsSurviveANewerSnapshot() throws {
        let convoID = UUID()
        let messageID = UUID()
        var local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "a")])
        local.remoteDispatchIsSticky = true
        local.remoteDispatchTargetDeviceID = "mac-studio"

        var incoming = conversation(id: convoID, modified: 200, messages: [message(id: messageID, "ab")])
        incoming.remoteDispatchIsSticky = false
        incoming.remoteDispatchTargetDeviceID = nil

        let merged = try applied(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        )

        XCTAssertEqual(merged.remoteDispatchIsSticky, true)
        XCTAssertEqual(merged.remoteDispatchTargetDeviceID, "mac-studio")
    }

    /// Nothing changed at all — callers use this to skip a SwiftUI redraw.
    func testIdenticalNewerSnapshotReportsUnchanged() {
        let convoID = UUID()
        let messageID = UUID()
        let local = conversation(id: convoID, modified: 100, messages: [message(id: messageID, "same")])
        var incoming = local
        incoming.lastModified = Date(timeIntervalSince1970: 200)

        XCTAssertEqual(
            ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false),
            .unchanged
        )
    }
}

// MARK: - Wire format

final class ConversationPayloadCodingTests: XCTestCase {

    private func payload(isPartial: Bool = true) -> ConversationPayload {
        ConversationPayload(
            conversationID: UUID(),
            sourceDeviceID: "mac-studio",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            isPrivate: false,
            isEncrypted: false,
            isPartial: isPartial,
            totalMessageCount: 340,
            body: Data("{}".utf8)
        )
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func testRoundTrip() throws {
        let original = payload()
        let decoded = try decoder().decode(ConversationPayload.self, from: encoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    /// A payload written by a build that predates a field must decode with that
    /// field defaulted, never throw. A decode failure here is silent — the
    /// receiver just drops the frame — and would present as "LAN sync stopped
    /// working" with nothing in the log to say why.
    ///
    /// Round-tripped through the real encoder and stripped, rather than
    /// hand-written, so the fixture can't drift away from the actual format.
    func testPayloadFromABuildWithoutTheNewerFieldsDecodes() throws {
        let data = try encoder().encode(payload())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        for key in ["isPartial", "totalMessageCount", "isEncrypted", "isPrivate"] {
            XCTAssertNotNil(object.removeValue(forKey: key), "the fixture must have carried \(key) before stripping it")
        }

        let stripped = try JSONSerialization.data(withJSONObject: object)
        let decoded = try decoder().decode(ConversationPayload.self, from: stripped)

        XCTAssertFalse(decoded.isPartial, "a payload with no isPartial is a full snapshot")
        XCTAssertFalse(decoded.isEncrypted)
        XCTAssertFalse(decoded.isPrivate)
        XCTAssertEqual(decoded.totalMessageCount, 0)
        XCTAssertEqual(decoded.sourceDeviceID, "mac-studio", "the fields that survived still decode")
    }

    /// The embedded conversation is the same `Conversation` the sync file
    /// carries, decoded with the same strategy — a payload body must survive a
    /// round trip through the wire encoder with its messages intact.
    func testEmbeddedConversationRoundTrips() throws {
        var conversation = Conversation()
        conversation.title = "Wire test"
        conversation.messages = [Message(content: "hello", isCurrentUser: true)]
        conversation.lastModified = Date(timeIntervalSince1970: 1_700_000_000)

        let body = try encoder().encode(conversation)
        let wrapped = ConversationPayload(
            conversationID: conversation.id,
            sourceDeviceID: "iphone",
            updatedAt: conversation.lastModified,
            isPrivate: false,
            isEncrypted: false,
            isPartial: false,
            totalMessageCount: conversation.messages.count,
            body: body
        )

        let decodedPayload = try decoder().decode(ConversationPayload.self, from: encoder().encode(wrapped))
        let decodedConversation = try decoder().decode(Conversation.self, from: decodedPayload.body)

        XCTAssertEqual(decodedConversation.id, conversation.id)
        XCTAssertEqual(decodedConversation.title, "Wire test")
        XCTAssertEqual(decodedConversation.messages.map(\.content), ["hello"])
        XCTAssertEqual(decodedConversation.lastModified, conversation.lastModified)
    }

    /// A conversation body written by an older build — one that predates a
    /// `Conversation` field — must not throw either. `Conversation`'s decoder is
    /// lenient by design; this pins that the payload path relies on it.
    func testConversationBodyMissingNewerFieldsDecodes() throws {
        var conversation = Conversation()
        conversation.messages = [Message(content: "hi", isCurrentUser: true)]
        conversation.remoteDispatchIsSticky = true

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder().encode(conversation)) as? [String: Any]
        )
        XCTAssertNotNil(object.removeValue(forKey: "remoteDispatchIsSticky"))
        XCTAssertNotNil(object.removeValue(forKey: "lastModified"))

        let decoded = try decoder().decode(
            Conversation.self, from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertFalse(decoded.remoteDispatchIsSticky)
        XCTAssertEqual(decoded.messages.map(\.content), ["hi"])
    }
}
