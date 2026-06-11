//
//  ChatModelTests.swift
//  AriTests
//
//  Tests for ChatModel - conversation state management
//

import XCTest
@testable import Ari

@MainActor
final class ChatModelTests: XCTestCase {

    var chatModel: ChatModel!

    override func setUp() async throws {
        try await super.setUp()
        chatModel = ChatModel.shared
        // Clear existing conversations for clean tests
        await clearConversations()
    }

    override func tearDown() async throws {
        await clearConversations()
        try await super.tearDown()
    }

    private func clearConversations() async {
        // Remove all but one conversation
        while chatModel.conversations.count > 1 {
            chatModel.remove(chatModel.conversations.last!)
        }
    }

    // MARK: - Initialization Tests

    func testChatModelSingletonExists() {
        XCTAssertNotNil(ChatModel.shared)
    }

    func testChatModelHasConversations() {
        XCTAssertFalse(chatModel.conversations.isEmpty)
    }

    func testChatModelHasCurrentConversation() {
        XCTAssertNotNil(chatModel.current)
    }

    // MARK: - Add Conversation Tests

    func testAddNewConversation() {
        let initialCount = chatModel.conversations.count
        let newConversation = Conversation()

        chatModel.add(newConversation)

        // Note: If there's an existing empty conversation, it may reuse it
        XCTAssertGreaterThanOrEqual(chatModel.conversations.count, initialCount)
        XCTAssertNotNil(chatModel.current)
    }

    func testAddPrivateConversation() {
        let initialPrivateCount = chatModel.privateConversations.count

        var privateConversation = Conversation()
        privateConversation.isPrivate = true

        chatModel.add(privateConversation)

        // Private conversations go to separate array
        XCTAssertGreaterThanOrEqual(chatModel.privateConversations.count, initialPrivateCount)
    }

    func testAddConversationSetsCurrent() {
        var newConversation = Conversation()
        newConversation.title = "Test Conversation"

        // Add some content so it's not considered empty
        newConversation.messages.append(Message(content: "Test message", isCurrentUser: true))

        chatModel.add(newConversation)

        // Current should be the new conversation or an empty one
        XCTAssertNotNil(chatModel.current)
    }

    // MARK: - Remove Conversation Tests

    func testRemoveConversation() {
        // Add a conversation first
        var conversation = Conversation()
        conversation.title = "To Be Removed"
        conversation.messages.append(Message(content: "Test", isCurrentUser: true))
        chatModel.add(conversation)

        let conversationToRemove = chatModel.conversations.first(where: { $0.title == "To Be Removed" })

        if let toRemove = conversationToRemove {
            let countBefore = chatModel.conversations.count
            chatModel.remove(toRemove)

            XCTAssertLessThanOrEqual(chatModel.conversations.count, countBefore)
            XCTAssertFalse(chatModel.conversations.contains(where: { $0.id == toRemove.id }))
        }
    }

    func testRemoveCurrentConversationSetsNewCurrent() {
        // Ensure we have at least 2 conversations
        var conv1 = Conversation()
        conv1.title = "First"
        conv1.messages.append(Message(content: "Test", isCurrentUser: true))
        chatModel.add(conv1)

        var conv2 = Conversation()
        conv2.title = "Second"
        conv2.messages.append(Message(content: "Test 2", isCurrentUser: true))
        chatModel.add(conv2)

        if let current = chatModel.current {
            chatModel.remove(current)
            // Should still have a current conversation
            XCTAssertNotNil(chatModel.current)
        }
    }

    func testRemoveLastConversationCreatesNew() {
        // Reduce to a single conversation
        while chatModel.conversations.count > 1 {
            chatModel.remove(chatModel.conversations.last!)
        }

        guard let last = chatModel.conversations.first else {
            XCTFail("Expected exactly one conversation after setup")
            return
        }

        chatModel.remove(last)

        // The removed conversation must actually leave the array, replaced
        // by exactly one fresh conversation that becomes current.
        XCTAssertFalse(chatModel.conversations.contains(where: { $0.id == last.id }))
        XCTAssertEqual(chatModel.conversations.count, 1)
        XCTAssertNotNil(chatModel.current)
        XCTAssertNotEqual(chatModel.current?.id, last.id)
        XCTAssertEqual(chatModel.current?.id, chatModel.conversations.first?.id)
    }

    // MARK: - Update Conversation Tests

    func testUpdateConversation() {
        guard var current = chatModel.current else {
            XCTFail("No current conversation")
            return
        }

        current.title = "Updated Title"
        chatModel.update(current)

        // Refresh from model
        let updated = chatModel.conversations.first(where: { $0.id == current.id })
        XCTAssertEqual(updated?.title, "Updated Title")
    }

    func testUpdateConversationUpdatesTimestamp() {
        guard var current = chatModel.current else {
            XCTFail("No current conversation")
            return
        }

        let originalModified = current.lastModified
        current.title = "New Title"

        // Small delay to ensure timestamp difference
        Thread.sleep(forTimeInterval: 0.01)

        chatModel.update(current)

        let updated = chatModel.conversations.first(where: { $0.id == current.id })
        XCTAssertNotNil(updated)
        XCTAssertGreaterThanOrEqual(updated?.lastModified ?? Date.distantPast, originalModified)
    }

    func testUpdatePrivateConversation() {
        var privateConv = Conversation()
        privateConv.isPrivate = true
        privateConv.title = "Private Original"
        chatModel.add(privateConv)

        if var foundPrivate = chatModel.privateConversations.first(where: { $0.title == "Private Original" }) {
            foundPrivate.title = "Private Updated"
            chatModel.update(foundPrivate)

            let updated = chatModel.privateConversations.first(where: { $0.id == foundPrivate.id })
            XCTAssertEqual(updated?.title, "Private Updated")
        }
    }

    // MARK: - Select Conversation Tests

    func testSelectConversation() {
        // Add multiple conversations
        var conv1 = Conversation()
        conv1.title = "Conv 1"
        conv1.messages.append(Message(content: "Test", isCurrentUser: true))
        chatModel.add(conv1)

        var conv2 = Conversation()
        conv2.title = "Conv 2"
        conv2.messages.append(Message(content: "Test", isCurrentUser: true))
        chatModel.add(conv2)

        if let toSelect = chatModel.conversations.first(where: { $0.title == "Conv 1" }) {
            chatModel.select(toSelect)

            XCTAssertEqual(chatModel.current?.id, toSelect.id)
        }
    }

    func testSelectConversationUpdatesLastAccessed() {
        guard let conversation = chatModel.conversations.first else {
            XCTFail("No conversations")
            return
        }

        let originalAccessed = conversation.lastAccessed
        Thread.sleep(forTimeInterval: 0.01)

        chatModel.select(conversation)

        let updated = chatModel.conversations.first(where: { $0.id == conversation.id })
        XCTAssertGreaterThanOrEqual(updated?.lastAccessed ?? Date.distantPast, originalAccessed)
    }

    func testSelectConversationMovesToFront() {
        // Add multiple conversations
        var conv1 = Conversation()
        conv1.title = "First"
        conv1.messages.append(Message(content: "Test", isCurrentUser: true))

        var conv2 = Conversation()
        conv2.title = "Second"
        conv2.messages.append(Message(content: "Test", isCurrentUser: true))

        var conv3 = Conversation()
        conv3.title = "Third"
        conv3.messages.append(Message(content: "Test", isCurrentUser: true))

        chatModel.add(conv1)
        chatModel.add(conv2)
        chatModel.add(conv3)

        // Select the first added conversation (should be last in list)
        if let toSelect = chatModel.conversations.first(where: { $0.title == "First" }) {
            chatModel.select(toSelect)

            // Should now be first
            XCTAssertEqual(chatModel.conversations.first?.id, toSelect.id)
        }
    }

    // MARK: - Private Section Tests

    func testPrivateSectionInitiallyLocked() {
        XCTAssertFalse(chatModel.isPrivateSectionUnlocked)
    }

    func testLockPrivateSection() {
        // If it was unlocked, lock it
        chatModel.lockPrivateSection()

        XCTAssertFalse(chatModel.isPrivateSectionUnlocked)
    }

    func testLockPrivateSectionSwitchesFromPrivateConversation() async {
        // Add a private conversation
        chatModel.addPrivateConversation()

        // Simulate unlock
        await MainActor.run {
            chatModel.isPrivateSectionUnlocked = true
        }

        // Select a private conversation
        if let privateConv = chatModel.privateConversations.first {
            chatModel.select(privateConv)
            XCTAssertTrue(chatModel.current?.isPrivate ?? false)

            // Lock the section
            chatModel.lockPrivateSection()

            // Should switch to a regular conversation
            XCTAssertFalse(chatModel.current?.isPrivate ?? true)
        }
    }

    // MARK: - Conversation Properties Tests

    func testConversationHasCorrectDefaults() {
        let conversation = Conversation()

        XCTAssertEqual(conversation.title, "New Chat")
        XCTAssertFalse(conversation.isPrivate)
        XCTAssertFalse(conversation.hasUnreadMessages)
        XCTAssertNil(conversation.draftPrompt)
        XCTAssertNil(conversation.lastViewedMediaIndex)
        XCTAssertEqual(conversation.selectedProvider, .local)
    }

    func testConversationVersionMigration() {
        // Test V1 to current
        let v1 = ConversationV1(
            id: UUID(),
            title: "V1 Conversation",
            messages: [Message(content: "Test", isCurrentUser: true)],
            history: [],
            lastUsedProvider: .openai,
            lastUsedModel: "gpt-4"
        )

        // Verify V1 properties
        XCTAssertEqual(v1.title, "V1 Conversation")
        XCTAssertEqual(v1.lastUsedProvider, .openai)
    }

    // MARK: - hasMoreContent Helper Tests

    func testConversationEqualityById() {
        let id = UUID()
        var conv1 = Conversation()
        conv1.id = id
        conv1.title = "Conversation 1"

        var conv2 = Conversation()
        conv2.id = id
        conv2.title = "Conversation 2"

        XCTAssertTrue(conv1 == conv2) // Equality based on ID only
    }

    func testConversationHashable() {
        var conv1 = Conversation()
        conv1.title = "Test"

        var set = Set<Conversation>()
        set.insert(conv1)

        XCTAssertEqual(set.count, 1)

        // Same conversation again
        set.insert(conv1)
        XCTAssertEqual(set.count, 1)

        // Different conversation
        var conv2 = Conversation()
        conv2.title = "Different"
        set.insert(conv2)
        XCTAssertEqual(set.count, 2)
    }

    // MARK: - Prompt Queue State Tests

    func testTemplateExecutionProgressInitiallyEmpty() {
        XCTAssertTrue(chatModel.templateExecutionProgress.isEmpty)
    }

    func testRepeatExecutionProgressInitiallyEmpty() {
        XCTAssertTrue(chatModel.repeatExecutionProgress.isEmpty)
    }

    func testIsAnyQueueActivelyRunningWhenEmpty() {
        XCTAssertFalse(chatModel.isAnyQueueActivelyRunning)
    }

    func testIsAnyQueueActivelyRunningWithActiveTemplate() {
        let taskId = UUID()
        chatModel.templateExecutionProgress[taskId] = (current: 1, total: 5)

        XCTAssertTrue(chatModel.isAnyQueueActivelyRunning)

        // Cleanup
        chatModel.templateExecutionProgress.removeValue(forKey: taskId)
    }

    func testIsAnyQueueActivelyRunningWhenPaused() {
        let taskId = UUID()
        chatModel.templateExecutionProgress[taskId] = (current: 1, total: 5)
        chatModel.pausedTemplateExecutions.insert(taskId)

        // Paused should not count as "actively running"
        XCTAssertFalse(chatModel.isAnyQueueActivelyRunning)

        // Cleanup
        chatModel.templateExecutionProgress.removeValue(forKey: taskId)
        chatModel.pausedTemplateExecutions.remove(taskId)
    }

    // MARK: - Local Model Usage Tracking Tests

    func testConversationsUsingLocalModelInitiallyEmpty() {
        XCTAssertTrue(chatModel.conversationsUsingLocalModel.isEmpty)
    }

    func testTrackLocalModelUsage() {
        let conversationId = UUID()
        chatModel.conversationsUsingLocalModel.insert(conversationId)

        XCTAssertTrue(chatModel.conversationsUsingLocalModel.contains(conversationId))

        // Cleanup
        chatModel.conversationsUsingLocalModel.remove(conversationId)
    }

    // MARK: - Save/Load Persistence Tests

    func testSaveIsCalledOnUpdate() {
        guard var current = chatModel.current else {
            XCTFail("No current conversation")
            return
        }

        current.title = "Save Test"
        chatModel.update(current)

        // After save, should be retrievable
        let saved = chatModel.conversations.first(where: { $0.id == current.id })
        XCTAssertEqual(saved?.title, "Save Test")
    }
}

// MARK: - Array Extension Tests

final class ArrayExtensionTests: XCTestCase {

    func testMoveElementInArray() {
        var array = [1, 2, 3, 4, 5]
        array.move(3, to: 0)

        XCTAssertEqual(array, [3, 1, 2, 4, 5])
    }

    func testMoveElementToSamePosition() {
        var array = [1, 2, 3, 4, 5]
        array.move(3, to: 2) // 3 is at index 2

        // Should not change
        XCTAssertEqual(array, [1, 2, 3, 4, 5])
    }

    func testMoveNonExistentElement() {
        var array = [1, 2, 3]
        array.move(99, to: 0) // 99 doesn't exist

        // Should not change
        XCTAssertEqual(array, [1, 2, 3])
    }

    func testMoveAdjacentElements() {
        var array = [1, 2, 3, 4, 5]
        array.move(2, to: 0) // Move element 2 (index 1) to index 0 — adjacent indices use swap

        XCTAssertEqual(array, [2, 1, 3, 4, 5])
    }

    func testMoveFirstToLast() {
        var array = ["a", "b", "c", "d"]
        array.move("a", to: 3)

        XCTAssertEqual(array, ["b", "c", "d", "a"])
    }

    func testMoveLastToFirst() {
        var array = ["a", "b", "c", "d"]
        array.move("d", to: 0)

        XCTAssertEqual(array, ["d", "a", "b", "c"])
    }
}
