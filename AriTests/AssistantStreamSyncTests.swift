//
//  AssistantStreamSyncTests.swift
//  AriTests
//
//  Regression tests for the remote-dispatch streaming path.
//
//  The bug these exist to pin down: every read path used to accept an incoming
//  conversation only when `incoming.messages.count > local.messages.count`. A
//  streaming assistant reply is ONE message being rewritten in place, so the
//  count never moved and every partial update was dropped — remote dispatch
//  showed live token counts beside a message that stayed frozen until the run
//  finished. `ConversationMerge` merges by message id instead.
//

import XCTest
@testable import Ari

final class ConversationMergeTests: XCTestCase {

    private func conversation(
        id: UUID = UUID(),
        messages: [Message]
    ) -> Conversation {
        var conversation = Conversation()
        conversation.id = id
        conversation.messages = messages
        return conversation
    }

    private func aiMessage(id: UUID = UUID(), _ content: String) -> Message {
        var message = Message(content: content, isCurrentUser: false)
        message.id = id
        return message
    }

    private func userMessage(id: UUID = UUID(), _ content: String, at date: Date = Date()) -> Message {
        var message = Message(content: content, isCurrentUser: true)
        message.id = id
        message.timestamp = date
        return message
    }

    // MARK: - The regression

    /// THE bug. Same message count, new content in the trailing assistant
    /// message. The old `count >` gate returned "nothing changed" here, which is
    /// exactly the streaming case.
    func testInPlaceContentGrowthIsDetected() {
        let messageID = UUID()
        let local = conversation(messages: [aiMessage(id: messageID, "Let me ch")])
        var incoming = local
        incoming.messages = [aiMessage(id: messageID, "Let me check the logs")]

        let merged = ConversationMerge.merged(incoming: incoming, into: local)

        XCTAssertNotNil(merged, "An in-place content change must count as an update")
        XCTAssertEqual(merged?.messages.count, 1)
        XCTAssertEqual(merged?.messages.first?.content, "Let me check the logs")
    }

    /// Identical content must NOT report a change — callers use nil to skip a
    /// SwiftUI redraw, and a stream republishing the same snapshot is normal.
    func testIdenticalConversationReportsNoChange() {
        let messageID = UUID()
        let local = conversation(messages: [aiMessage(id: messageID, "done")])
        var incoming = local
        incoming.messages = [aiMessage(id: messageID, "done")]

        XCTAssertNil(ConversationMerge.merged(incoming: incoming, into: local))
    }

    /// `Conversation`'s own `==` is id-only, so it would call two conversations
    /// with completely different message content equal. The merge must not rely
    /// on it.
    func testChangedIgnoresIdentityOnlyEquality() {
        let id = UUID()
        let a = conversation(id: id, messages: [aiMessage("first")])
        let b = conversation(id: id, messages: [aiMessage("second")])

        XCTAssertEqual(a, b, "Precondition: Conversation equality is id-only")
        XCTAssertTrue(ConversationMerge.changed(from: a, to: b),
                      "Content comparison must not defer to id-only ==")
    }

    // MARK: - Not losing local work

    /// A message added on this device while a dispatch was in flight must
    /// survive a snapshot from an executor that never saw it.
    func testLocalOnlyMessagesArePreserved() {
        let shared = UUID()
        let base = Date()
        let local = conversation(messages: [
            aiMessage(id: shared, "remote reply"),
            userMessage("typed locally while dispatch ran", at: base.addingTimeInterval(10))
        ])
        var incoming = local
        incoming.messages = [aiMessage(id: shared, "remote reply extended")]

        let merged = ConversationMerge.merged(incoming: incoming, into: local)

        XCTAssertEqual(merged?.messages.count, 2, "Local-only message must not be dropped")
        XCTAssertTrue(
            merged?.messages.contains(where: { $0.content == "typed locally while dispatch ran" }) ?? false
        )
        XCTAssertTrue(
            merged?.messages.contains(where: { $0.content == "remote reply extended" }) ?? false,
            "The executor's update must still be applied"
        )
    }

    /// New messages from the executor are taken.
    func testNewRemoteMessagesAreAdded() {
        let first = UUID()
        let local = conversation(messages: [aiMessage(id: first, "one")])
        var incoming = local
        incoming.messages = [aiMessage(id: first, "one"), aiMessage("two")]

        let merged = ConversationMerge.merged(incoming: incoming, into: local)
        XCTAssertEqual(merged?.messages.count, 2)
    }

    /// No local copy at all — take the incoming one wholesale.
    func testNilLocalTakesIncoming() {
        let incoming = conversation(messages: [aiMessage("hello")])
        XCTAssertEqual(ConversationMerge.merged(incoming: incoming, into: nil)?.id, incoming.id)
    }

    // MARK: - Device-local state

    /// Sticky remote-dispatch targeting is per-device UI state. An executor that
    /// doesn't track it must not blank it out on the dispatching device.
    func testStickyDispatchFieldsSurviveRemoteSnapshot() {
        let messageID = UUID()
        var local = conversation(messages: [aiMessage(id: messageID, "a")])
        local.remoteDispatchIsSticky = true
        local.remoteDispatchTargetDeviceID = "mac-studio"
        local.remoteDispatchWorkspacePath = "/Users/me/Projects/Ari"

        var incoming = local
        incoming.messages = [aiMessage(id: messageID, "ab")]
        incoming.remoteDispatchIsSticky = false
        incoming.remoteDispatchTargetDeviceID = nil
        incoming.remoteDispatchWorkspacePath = nil

        let merged = ConversationMerge.merged(incoming: incoming, into: local)

        XCTAssertEqual(merged?.remoteDispatchIsSticky, true)
        XCTAssertEqual(merged?.remoteDispatchTargetDeviceID, "mac-studio")
        XCTAssertEqual(merged?.remoteDispatchWorkspacePath, "/Users/me/Projects/Ari")
    }
}

// MARK: - Delta payload

final class AssistantDeltaPayloadTests: XCTestCase {

    private func payload(seq: Int, text: String, baseOffset: Int = 0) -> AssistantDeltaPayload {
        AssistantDeltaPayload(
            conversationID: UUID(),
            messageID: UUID(),
            seq: seq,
            text: text,
            baseOffset: baseOffset,
            isFinal: false,
            isEncrypted: false,
            isPrivate: false,
            generatedByProvider: nil,
            generatedByModel: nil,
            executorDeviceID: "peer-device",
            updatedAt: Date()
        )
    }

    /// The payload has to survive the same ISO-8601 encoder/decoder pair the
    /// signal layer uses, or every delta silently fails to decode and the whole
    /// stream degrades to the file path without saying so.
    func testRoundTripsThroughISO8601Coding() throws {
        let original = payload(seq: 7, text: "partial answer", baseOffset: 120)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AssistantDeltaPayload.self, from: data)

        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(decoded.text, "partial answer")
        XCTAssertEqual(decoded.baseOffset, 120)
        XCTAssertEqual(decoded.executorDeviceID, "peer-device")
    }

    /// A typical streaming snapshot must fit inside a CloudKit record with room
    /// for the envelope — that's the whole reason the publisher trims from the
    /// front rather than sending the message whole.
    func testTypicalSnapshotFitsInSignalBudget() throws {
        let body = String(repeating: "token ", count: 2_000) // ~12KB
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload(seq: 1, text: body))

        XCTAssertLessThan(data.count, CloudKitSignalService.maxPayloadSize,
                          "A 12KB reply must ride the push path, not fall back to iCloud Drive")
    }
}
