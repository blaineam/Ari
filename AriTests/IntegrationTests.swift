//
//  IntegrationTests.swift
//  AriTests
//
//  Integration tests for cross-component functionality
//

import XCTest
@testable import Ari

// MARK: - Conversation Persistence Integration Tests

final class ConversationPersistenceIntegrationTests: XCTestCase {

    func testConversationRoundTrip() throws {
        // Create a conversation with messages
        var conversation = Conversation()
        conversation.title = "Integration Test Conversation"
        conversation.selectedProvider = .openai
        conversation.selectedModel = "gpt-5.5"

        let userMessage = Message(content: "Hello", isCurrentUser: true)
        let aiMessage = Message(content: "Hi there!", isCurrentUser: false)
        conversation.messages = [userMessage, aiMessage]

        // Encode
        let encoder = JSONEncoder()
        let data = try encoder.encode(conversation)

        // Decode
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Conversation.self, from: data)

        // Verify
        XCTAssertEqual(decoded.id, conversation.id)
        XCTAssertEqual(decoded.title, conversation.title)
        XCTAssertEqual(decoded.selectedProvider, conversation.selectedProvider)
        XCTAssertEqual(decoded.selectedModel, conversation.selectedModel)
        XCTAssertEqual(decoded.messages.count, conversation.messages.count)
    }

    func testMultipleConversationsPersistence() throws {
        var conversations: [Conversation] = []

        for i in 0..<5 {
            var conv = Conversation()
            conv.title = "Conversation \(i)"
            conv.messages = [
                Message(content: "Message for conv \(i)", isCurrentUser: true)
            ]
            conversations.append(conv)
        }

        // Encode all
        let encoder = JSONEncoder()
        let data = try encoder.encode(conversations)

        // Decode all
        let decoder = JSONDecoder()
        let decoded = try decoder.decode([Conversation].self, from: data)

        XCTAssertEqual(decoded.count, conversations.count)

        for (index, conv) in decoded.enumerated() {
            XCTAssertEqual(conv.id, conversations[index].id)
            XCTAssertEqual(conv.title, conversations[index].title)
        }
    }

    func testPrivateConversationFlags() throws {
        var privateConv = Conversation()
        privateConv.isPrivate = true
        privateConv.title = "Private Chat"

        var publicConv = Conversation()
        publicConv.isPrivate = false
        publicConv.title = "Public Chat"

        // Encode and decode
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let privateData = try encoder.encode(privateConv)
        let publicData = try encoder.encode(publicConv)

        let decodedPrivate = try decoder.decode(Conversation.self, from: privateData)
        let decodedPublic = try decoder.decode(Conversation.self, from: publicData)

        XCTAssertTrue(decodedPrivate.isPrivate)
        XCTAssertFalse(decodedPublic.isPrivate)
    }
}

// MARK: - Message with Media Integration Tests

final class MessageMediaIntegrationTests: XCTestCase {

    func testMessageWithAllMediaTypes() throws {
        var message = Message(content: "Full media message", isCurrentUser: false)
        message.imageFilename = "generated_123.png"
        message.userImageFilenames = ["user_1.jpg", "user_2.jpg"]
        message.attachedDocumentFilenames = ["doc.pdf", "notes.txt"]
        message.videoFilename = "video_456.mp4"
        message.videoThumbnailFilename = "thumb_456.webp"
        message.generatedByProvider = .openai
        message.generatedByModel = "gpt-5.5"

        // Encode and decode
        let encoder = JSONEncoder()
        let data = try encoder.encode(message)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(decoded.imageFilename, message.imageFilename)
        XCTAssertEqual(decoded.userImageFilenames, message.userImageFilenames)
        XCTAssertEqual(decoded.attachedDocumentFilenames, message.attachedDocumentFilenames)
        XCTAssertEqual(decoded.videoFilename, message.videoFilename)
        XCTAssertEqual(decoded.videoThumbnailFilename, message.videoThumbnailFilename)
        XCTAssertEqual(decoded.generatedByProvider, message.generatedByProvider)
        XCTAssertEqual(decoded.generatedByModel, message.generatedByModel)
    }

    func testMessageURLGeneration() {
        var message = Message(content: "Test", isCurrentUser: false)
        message.imageFilename = "test_image.png"

        // Public URLs
        let publicImageURL = message.getImageURL(isPrivate: false)
        XCTAssertNotNil(publicImageURL)
        XCTAssertTrue(publicImageURL?.path.contains("GeneratedImages") ?? false)
        XCTAssertFalse(publicImageURL?.path.contains("Private") ?? true)

        // Private URLs
        let privateImageURL = message.getImageURL(isPrivate: true)
        XCTAssertNotNil(privateImageURL)
        XCTAssertTrue(privateImageURL?.path.contains("PrivateGeneratedImages") ?? false)
    }
}

// MARK: - Encryption Integration Tests

final class EncryptionIntegrationTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
    }

    func testEncryptDecryptConversation() throws {
        // Create a conversation
        var conversation = Conversation()
        conversation.title = "Encrypted Test"
        conversation.messages = [
            Message(content: "Secret message", isCurrentUser: true)
        ]

        // Encode to JSON
        let encoder = JSONEncoder()
        let jsonData = try encoder.encode(conversation)

        // Encrypt
        let encrypted = try EncryptionManager.shared.encrypt(jsonData)

        // Verify encrypted data is different
        XCTAssertNotEqual(encrypted, jsonData)

        // Decrypt
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        // Decode
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Conversation.self, from: decrypted)

        XCTAssertEqual(decoded.id, conversation.id)
        XCTAssertEqual(decoded.title, conversation.title)
        XCTAssertEqual(decoded.messages.first?.content, "Secret message")
    }

    func testEncryptDecryptMultipleConversations() throws {
        var conversations: [Conversation] = []
        for i in 0..<3 {
            var conv = Conversation()
            conv.title = "Private Conv \(i)"
            conv.isPrivate = true
            conversations.append(conv)
        }

        // Encode
        let encoder = JSONEncoder()
        let jsonData = try encoder.encode(conversations)

        // Encrypt
        let encrypted = try EncryptionManager.shared.encrypt(jsonData)

        // Decrypt
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        // Decode
        let decoder = JSONDecoder()
        let decoded = try decoder.decode([Conversation].self, from: decrypted)

        XCTAssertEqual(decoded.count, conversations.count)
    }
}

// MARK: - Storage Directory Integration Tests

final class StorageDirectoryIntegrationTests: XCTestCase {

    func testDocumentsDirectoryWritable() throws {
        let docsURL = Storage.getURL(for: .documents)
        let testFile = docsURL.appendingPathComponent("test_integration_\(UUID().uuidString).txt")

        // Write
        try "test content".write(to: testFile, atomically: true, encoding: .utf8)

        XCTAssertTrue(FileManager.default.fileExists(atPath: testFile.path))

        // Read
        let content = try String(contentsOf: testFile, encoding: .utf8)
        XCTAssertEqual(content, "test content")

        // Cleanup
        try FileManager.default.removeItem(at: testFile)
    }

    func testCloudDirectoryAccessible() {
        let cloudURL = Storage.getCloudURL()

        XCTAssertNotNil(cloudURL)
        XCTAssertFalse(cloudURL.path.isEmpty)
    }

    func testLocalDirectoryAccessible() {
        let localURL = Storage.getLocalURL()

        XCTAssertTrue(FileManager.default.fileExists(atPath: localURL.path))
    }
}

// MARK: - Model Provider Integration Tests

final class ModelProviderIntegrationTests: XCTestCase {

    func testAllProvidersInConversation() throws {
        let providers = ModelProvider.allCases

        for provider in providers {
            var conversation = Conversation()
            conversation.selectedProvider = provider
            conversation.selectedModel = "test-model"

            // Encode and decode
            let encoder = JSONEncoder()
            let data = try encoder.encode(conversation)

            let decoder = JSONDecoder()
            let decoded = try decoder.decode(Conversation.self, from: data)

            XCTAssertEqual(decoded.selectedProvider, provider)
        }
    }

    func testProviderInMessage() throws {
        for provider in ModelProvider.allCases {
            var message = Message(content: "Test", isCurrentUser: false)
            message.generatedByProvider = provider
            message.generatedByModel = "test-model"

            let encoder = JSONEncoder()
            let data = try encoder.encode(message)

            let decoder = JSONDecoder()
            let decoded = try decoder.decode(Message.self, from: data)

            XCTAssertEqual(decoded.generatedByProvider, provider)
        }
    }
}

// MARK: - Conversation Migration Integration Tests

final class ConversationMigrationIntegrationTests: XCTestCase {

    func testV1ToCurrentMigration() throws {
        // Create V1 format JSON
        let v1JSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "title": "V1 Conversation",
            "messages": [
                {
                    "id": "550e8400-e29b-41d4-a716-446655440001",
                    "content": "Hello",
                    "isCurrentUser": true
                }
            ],
            "history": [],
            "lastUsedProvider": "OpenAI",
            "lastUsedModel": "gpt-4"
        }
        """

        let data = v1JSON.data(using: .utf8)!

        // Should be able to decode as V1
        let decoder = JSONDecoder()
        let v1 = try decoder.decode(ConversationV1.self, from: data)

        XCTAssertEqual(v1.title, "V1 Conversation")
        XCTAssertEqual(v1.lastUsedProvider, .openai)
    }

    func testV3ToCurrentMigration() throws {
        // Create V3 format JSON (before hasUnreadMessages)
        let v3JSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "title": "V3 Conversation",
            "messages": [],
            "history": [],
            "lastUsedProvider": "Anthropic",
            "lastUsedModel": "claude-3",
            "isPrivate": true,
            "lastModified": 1704067200,
            "lastAccessed": 1704067200
        }
        """

        let data = v3JSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let v3 = try decoder.decode(ConversationV3.self, from: data)

        XCTAssertEqual(v3.title, "V3 Conversation")
        XCTAssertTrue(v3.isPrivate)
        XCTAssertEqual(v3.lastUsedProvider, .anthropic)
    }
}

// MARK: - Full Workflow Integration Tests

final class FullWorkflowIntegrationTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
    }

    func testCreateEditSaveConversation() throws {
        // Create
        var conversation = Conversation()
        conversation.title = "Workflow Test"

        // Add messages
        conversation.messages.append(Message(content: "User says hi", isCurrentUser: true))
        conversation.messages.append(Message(content: "AI responds", isCurrentUser: false))

        // Update metadata
        conversation.selectedProvider = .grok
        conversation.selectedModel = "grok-2"
        conversation.lastModified = Date()
        conversation.lastAccessed = Date()

        // Serialize
        let encoder = JSONEncoder()
        let data = try encoder.encode(conversation)

        // Deserialize
        let decoder = JSONDecoder()
        let restored = try decoder.decode(Conversation.self, from: data)

        // Verify full state
        XCTAssertEqual(restored.id, conversation.id)
        XCTAssertEqual(restored.title, "Workflow Test")
        XCTAssertEqual(restored.messages.count, 3) // default + 2 added
        XCTAssertEqual(restored.selectedProvider, .grok)
        XCTAssertEqual(restored.selectedModel, "grok-2")
    }

    func testPrivateConversationWorkflow() throws {
        // Create private conversation
        var conversation = Conversation()
        conversation.isPrivate = true
        conversation.title = "Private Workflow"
        conversation.messages = [
            Message(content: "Secret", isCurrentUser: true)
        ]

        // Encode to JSON
        let jsonData = try JSONEncoder().encode(conversation)

        // Encrypt
        let encrypted = try EncryptionManager.shared.encrypt(jsonData)

        // Decrypt
        let decrypted = try EncryptionManager.shared.decrypt(encrypted)

        // Decode
        let restored = try JSONDecoder().decode(Conversation.self, from: decrypted)

        XCTAssertTrue(restored.isPrivate)
        XCTAssertEqual(restored.messages.first?.content, "Secret")
    }
}
