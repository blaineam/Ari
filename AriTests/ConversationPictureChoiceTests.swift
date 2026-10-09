//
//  ConversationPictureChoiceTests.swift
//  AriTests
//
//  7.1.0 build 731: a picture model chosen for a conversation "didn't take".
//  Choosing it wrote the conversation, but every older copy of that
//  conversation still in flight — a generation that captured it when it
//  started, a dispatch sync file merged in wholesale — carried the old choice
//  and put it back the next time it was written. The choice now carries its
//  own time, and every path that writes a whole conversation keeps the newest.
//

import XCTest
@testable import Ari

@MainActor
final class ConversationPictureChoiceTests: XCTestCase {

    private var chatModel: ChatModel { ChatModel.shared }
    private var added: [Conversation] = []

    override func tearDown() async throws {
        for conversation in added { chatModel.remove(conversation) }
        added = []
        try await super.tearDown()
    }

    private func makeConversation() -> Conversation {
        var conversation = Conversation()
        conversation.title = "Picture choice \(UUID().uuidString.prefix(6))"
        conversation.messages.append(Message(content: "Draw a lighthouse", isCurrentUser: true))
        // Straight into the store: `add` hands back an existing empty
        // conversation instead when the current one is empty.
        chatModel.conversations.insert(conversation, at: 0)
        added.append(conversation)
        return conversation
    }

    private func stored(_ id: UUID) -> Conversation? {
        chatModel.conversations.first { $0.id == id } ?? chatModel.privateConversations.first { $0.id == id }
    }

    func testChoosingAPictureModelIsWhatTheConversationUses() throws {
        let conversation = makeConversation()
        chatModel.select(conversation)

        chatModel.setPictureModel("imported-ym", for: conversation.id)

        XCTAssertEqual(stored(conversation.id)?.pictureModelID, "imported-ym")
        XCTAssertEqual(chatModel.current?.pictureModelID, "imported-ym", "the menu's checkmark reads `current`")
        XCTAssertNotNil(stored(conversation.id)?.pictureChoiceModified)

        // Back to the default.
        chatModel.setPictureModel(nil, for: conversation.id)
        XCTAssertNil(chatModel.current?.pictureModelID)
    }

    /// A copy captured before the choice — what a generation in flight writes
    /// back when it finishes — must not undo it, through `update` or `current`.
    func testAnOlderCopyOfTheConversationDoesNotUndoTheChoice() throws {
        let conversation = makeConversation()
        chatModel.select(conversation)
        let capturedBefore = try XCTUnwrap(stored(conversation.id))

        chatModel.setPictureModel("imported-ym", for: conversation.id)
        var overrides = PictureOverrides()
        overrides.steps = 18
        chatModel.setPictureOverrides(overrides, for: conversation.id)

        var finished = capturedBefore
        finished.messages.append(Message(content: "Here it is", isCurrentUser: false))
        chatModel.update(finished)
        XCTAssertEqual(stored(conversation.id)?.pictureModelID, "imported-ym")
        XCTAssertEqual(stored(conversation.id)?.pictureOverrides?.steps, 18)
        XCTAssertEqual(stored(conversation.id)?.messages.count, finished.messages.count, "the rest of the write still lands")

        chatModel.current = capturedBefore
        XCTAssertEqual(chatModel.current?.pictureModelID, "imported-ym")
        XCTAssertEqual(chatModel.current?.pictureOverrides?.steps, 18)
    }

    /// Saved and read back — as the per-file store and every sync path do.
    func testTheChoiceSurvivesSaveAndReload() throws {
        let conversation = makeConversation()
        chatModel.setPictureModel("imported-ym", for: conversation.id)
        let saved = try XCTUnwrap(stored(conversation.id))

        let reloaded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(reloaded.pictureModelID, "imported-ym")
        let savedAt = try XCTUnwrap(saved.pictureChoiceModified)
        let reloadedAt = try XCTUnwrap(reloaded.pictureChoiceModified)
        XCTAssertEqual(reloadedAt.timeIntervalSince1970, savedAt.timeIntervalSince1970, accuracy: 0.001)

        // A file written before the field existed still decodes, choice-less.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json.removeValue(forKey: "pictureChoiceModified")
        let old = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.pictureChoiceModified)
        XCTAssertEqual(old.pictureModelID, "imported-ym")
    }

    /// A sync-file snapshot newer by `lastModified` (it carries a new message)
    /// but older by choice keeps the local choice; a newer choice from another
    /// device wins.
    func testASyncMergeKeepsTheNewestChoice() throws {
        var local = Conversation()
        local.messages = [Message(content: "Draw a lighthouse", isCurrentUser: true)]
        let stale = local

        local.pictureModelID = "imported-ym"
        local.pictureChoiceModified = Date()
        local.lastModified = Date()

        var incoming = stale
        incoming.messages.append(Message(content: "Here it is", isCurrentUser: false))
        incoming.lastModified = Date().addingTimeInterval(5)

        let merged = try XCTUnwrap(ConversationMerge.merged(incoming: incoming, into: local))
        XCTAssertEqual(merged.messages.count, 2)
        XCTAssertEqual(merged.pictureModelID, "imported-ym", "the sync file put the old picture model back")

        var chosenElsewhere = incoming
        chosenElsewhere.pictureModelID = "remote:other-mac\nsdxl"
        chosenElsewhere.pictureChoiceModified = Date().addingTimeInterval(10)
        let fromOtherDevice = try XCTUnwrap(ConversationMerge.merged(incoming: chosenElsewhere, into: local))
        XCTAssertEqual(fromOtherDevice.pictureModelID, "remote:other-mac\nsdxl")

        // And the LAN payload path, which goes through the same merge.
        let outcome = ConversationPayloadMerge.resolve(incoming: incoming, isPartial: false, into: local, isDeletedLocally: false)
        guard case .apply(let resolved) = outcome else { return XCTFail("the new message should apply: \(outcome)") }
        XCTAssertEqual(resolved.pictureModelID, "imported-ym")
    }
}
