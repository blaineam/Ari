//
//  StorageTests.swift
//  AriTests
//
//  Tests for Storage class - file I/O and JSON encoding/decoding
//

import XCTest
@testable import Ari

final class StorageTests: XCTestCase {

    var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = try createTempDirectory()
    }

    override func tearDownWithError() throws {
        cleanupTempDirectory(tempDirectory)
        try super.tearDownWithError()
    }

    // MARK: - Directory Tests

    func testGetURLForDocuments() {
        let url = Storage.getURL(for: .documents)
        XCTAssertTrue(url.path.contains("Documents") || url.path.contains("Documents"))
    }

    func testGetURLForCaches() {
        let url = Storage.getURL(for: .caches)
        XCTAssertTrue(url.path.contains("Caches") || url.path.contains("Cache"))
    }

    func testGetCloudURL() {
        let url = Storage.getCloudURL()
        XCTAssertNotNil(url)
    }

    func testGetLocalURL() {
        let url = Storage.getLocalURL()
        XCTAssertTrue(url.path.contains("Documents"))
    }

    // MARK: - Store and Retrieve Tests

    func testStoreAndRetrieveSimpleString() {
        let testString = "Hello, World!"
        let filename = "test_string.json"

        Storage.store(testString, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: String.self)

        XCTAssertEqual(retrieved, testString)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreAndRetrieveInteger() {
        let testInt = 42
        let filename = "test_int.json"

        Storage.store(testInt, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: Int.self)

        XCTAssertEqual(retrieved, testInt)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreAndRetrieveArray() {
        let testArray = [1, 2, 3, 4, 5]
        let filename = "test_array.json"

        Storage.store(testArray, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: [Int].self)

        XCTAssertEqual(retrieved, testArray)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreAndRetrieveCustomStruct() {
        struct TestStruct: Codable, Equatable {
            let name: String
            let value: Int
            let nested: NestedStruct

            struct NestedStruct: Codable, Equatable {
                let items: [String]
            }
        }

        let testStruct = TestStruct(
            name: "Test",
            value: 100,
            nested: TestStruct.NestedStruct(items: ["a", "b", "c"])
        )
        let filename = "test_struct.json"

        Storage.store(testStruct, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: TestStruct.self)

        XCTAssertEqual(retrieved, testStruct)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    // MARK: - Message Storage Tests

    func testStoreAndRetrieveMessage() {
        let message = Message(content: "Test message content", isCurrentUser: true)
        let filename = "test_message.json"

        Storage.store(message, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: Message.self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.content, message.content)
        XCTAssertEqual(retrieved?.isCurrentUser, message.isCurrentUser)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreAndRetrieveMessageArray() {
        let messages = [
            Message(content: "Message 1", isCurrentUser: true),
            Message(content: "Message 2", isCurrentUser: false),
            Message(content: "Message 3", isCurrentUser: true)
        ]
        let filename = "test_messages.json"

        Storage.store(messages, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: [Message].self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.count, messages.count)
        for (index, message) in (retrieved ?? []).enumerated() {
            XCTAssertEqual(message.content, messages[index].content)
            XCTAssertEqual(message.isCurrentUser, messages[index].isCurrentUser)
        }

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    // MARK: - Conversation Storage Tests

    func testStoreAndRetrieveConversation() {
        var conversation = Conversation()
        conversation.title = "Test Conversation"
        conversation.isPrivate = false
        conversation.selectedProvider = .openai
        conversation.selectedModel = "gpt-5.5"
        conversation.messages = [
            Message(content: "Hello", isCurrentUser: true),
            Message(content: "Hi there!", isCurrentUser: false)
        ]
        let filename = "test_conversation.json"

        Storage.store(conversation, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: Conversation.self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.title, conversation.title)
        XCTAssertEqual(retrieved?.isPrivate, conversation.isPrivate)
        XCTAssertEqual(retrieved?.selectedProvider, conversation.selectedProvider)
        XCTAssertEqual(retrieved?.selectedModel, conversation.selectedModel)
        XCTAssertEqual(retrieved?.messages.count, conversation.messages.count)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreAndRetrieveConversationArray() {
        var conversations: [Conversation] = []
        for i in 0..<5 {
            var conv = Conversation()
            conv.title = "Conversation \(i)"
            conv.isPrivate = i % 2 == 0
            conversations.append(conv)
        }
        let filename = "test_conversations.json"

        Storage.store(conversations, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: [Conversation].self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.count, conversations.count)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    // MARK: - File Existence Tests

    func testFileExistsForExistingFile() {
        let testString = "Test content"
        let filename = "existing_file.json"

        Storage.store(testString, to: .documents, as: filename)

        XCTAssertTrue(Storage.fileExists(filename, in: .documents))

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testFileExistsForNonExistentFile() {
        XCTAssertFalse(Storage.fileExists("non_existent_file.json", in: .documents))
    }

    // MARK: - Remove Tests

    func testRemoveExistingFile() {
        let testString = "To be deleted"
        let filename = "to_delete.json"

        Storage.store(testString, to: .documents, as: filename)
        XCTAssertTrue(Storage.fileExists(filename, in: .documents))

        Storage.remove(filename, from: .documents)
        XCTAssertFalse(Storage.fileExists(filename, in: .documents))
    }

    func testRemoveNonExistentFile() {
        // Should not throw/crash
        Storage.remove("non_existent.json", from: .documents)
    }

    // MARK: - Retrieve Non-Existent File Tests

    func testRetrieveNonExistentFile() {
        let retrieved = Storage.retrieve("non_existent.json", from: .documents, as: String.self)
        XCTAssertNil(retrieved)
    }

    func testRetrieveCorruptedFile() {
        // Create a file with invalid JSON
        let url = Storage.getURL(for: .documents).appendingPathComponent("corrupted.json")
        let invalidJSON = "This is not valid JSON { ]"
        try? invalidJSON.data(using: .utf8)?.write(to: url)

        let retrieved = Storage.retrieve("corrupted.json", from: .documents, as: [String].self)
        XCTAssertNil(retrieved)

        // Cleanup
        Storage.remove("corrupted.json", from: .documents)
    }

    // MARK: - Overwrite Tests

    func testOverwriteExistingFile() {
        let filename = "overwrite_test.json"

        Storage.store("Original content", to: .documents, as: filename)
        let original = Storage.retrieve(filename, from: .documents, as: String.self)
        XCTAssertEqual(original, "Original content")

        Storage.store("New content", to: .documents, as: filename)
        let updated = Storage.retrieve(filename, from: .documents, as: String.self)
        XCTAssertEqual(updated, "New content")

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    // MARK: - Clear Directory Tests

    func testClearDocumentsDirectory() {
        // Store some files
        Storage.store("File 1", to: .documents, as: "clear_test_1.json")
        Storage.store("File 2", to: .documents, as: "clear_test_2.json")

        XCTAssertTrue(Storage.fileExists("clear_test_1.json", in: .documents))
        XCTAssertTrue(Storage.fileExists("clear_test_2.json", in: .documents))

        Storage.clear(.documents)

        XCTAssertFalse(Storage.fileExists("clear_test_1.json", in: .documents))
        XCTAssertFalse(Storage.fileExists("clear_test_2.json", in: .documents))
    }

    // MARK: - Edge Cases

    func testStoreEmptyArray() {
        let emptyArray: [String] = []
        let filename = "empty_array.json"

        Storage.store(emptyArray, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: [String].self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.count, 0)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreEmptyString() {
        let emptyString = ""
        let filename = "empty_string.json"

        Storage.store(emptyString, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: String.self)

        XCTAssertEqual(retrieved, emptyString)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreStringWithSpecialCharacters() {
        let specialString = "Hello! @#$%^&*() 你好 🎉 \n\t New line and tab"
        let filename = "special_chars.json"

        Storage.store(specialString, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: String.self)

        XCTAssertEqual(retrieved, specialString)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    func testStoreLargeData() {
        // Create a large array
        let largeArray = Array(repeating: "This is a test string that will be repeated many times", count: 10000)
        let filename = "large_data.json"

        Storage.store(largeArray, to: .documents, as: filename)
        let retrieved = Storage.retrieve(filename, from: .documents, as: [String].self)

        XCTAssertNotNil(retrieved)
        XCTAssertEqual(retrieved?.count, largeArray.count)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }

    // MARK: - Concurrent Access Tests

    func testConcurrentStoreAndRetrieve() {
        let expectation = XCTestExpectation(description: "Concurrent storage operations")
        expectation.expectedFulfillmentCount = 10
        let filename = "concurrent_test.json"

        for i in 0..<10 {
            DispatchQueue.global().async {
                Storage.store("Content \(i)", to: .documents, as: filename)
                _ = Storage.retrieve(filename, from: .documents, as: String.self)
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: 10)

        // Cleanup
        Storage.remove(filename, from: .documents)
    }
}
