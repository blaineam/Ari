//
//  MessageTests.swift
//  AriTests
//
//  Tests for Message model - serialization, migration, and computed properties
//

import XCTest
@testable import Ari

final class MessageTests: XCTestCase {

    // MARK: - Basic Initialization Tests

    func testMessageBasicInit() {
        let message = Message(content: "Hello", isCurrentUser: true)

        XCTAssertEqual(message.content, "Hello")
        XCTAssertTrue(message.isCurrentUser)
        XCTAssertNotNil(message.id)
        XCTAssertNotNil(message.timestamp)
        XCTAssertNil(message.imageFilename)
        XCTAssertNil(message.remoteImageURL)
        XCTAssertNil(message.userImageFilename)
        XCTAssertNil(message.userImageFilenames)
        XCTAssertNil(message.attachedDocumentFilenames)
    }

    func testMessageWithRemoteImageURL() {
        let imageURL = URL(string: "https://example.com/image.png")
        let message = Message(content: "Image message", isCurrentUser: false, remoteImageUrl: imageURL)

        XCTAssertEqual(message.content, "Image message")
        XCTAssertFalse(message.isCurrentUser)
        XCTAssertEqual(message.remoteImageURL, imageURL)
    }

    func testMessageIdIsUnique() {
        let message1 = Message(content: "Message 1", isCurrentUser: true)
        let message2 = Message(content: "Message 2", isCurrentUser: true)

        XCTAssertNotEqual(message1.id, message2.id)
    }

    // MARK: - Encoding/Decoding Tests

    func testMessageEncodingDecoding() throws {
        var message = Message(content: "Test message", isCurrentUser: true)
        message.imageFilename = "test_image.png"
        message.userImageFilenames = ["user1.jpg", "user2.jpg"]
        message.attachedDocumentFilenames = ["doc.pdf"]

        let encoder = JSONEncoder()
        let data = try encoder.encode(message)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(decoded.id, message.id)
        XCTAssertEqual(decoded.content, message.content)
        XCTAssertEqual(decoded.isCurrentUser, message.isCurrentUser)
        XCTAssertEqual(decoded.imageFilename, message.imageFilename)
        XCTAssertEqual(decoded.userImageFilenames, message.userImageFilenames)
        XCTAssertEqual(decoded.attachedDocumentFilenames, message.attachedDocumentFilenames)
    }

    func testMessageEncodingWithVideoFields() throws {
        var message = Message(content: "Video message", isCurrentUser: false)
        message.videoFilename = "video.mp4"
        message.videoThumbnailFilename = "thumb.webp"
        message.videoGenerationJobId = "job-123"
        message.videoGenerationStatus = .completed
        message.videoGenerationProgress = 100

        let encoder = JSONEncoder()
        let data = try encoder.encode(message)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(decoded.videoFilename, "video.mp4")
        XCTAssertEqual(decoded.videoThumbnailFilename, "thumb.webp")
        XCTAssertEqual(decoded.videoGenerationJobId, "job-123")
        XCTAssertEqual(decoded.videoGenerationStatus, .completed)
        XCTAssertEqual(decoded.videoGenerationProgress, 100)
    }

    func testMessageEncodingWithModelTracking() throws {
        var message = Message(content: "AI response", isCurrentUser: false)
        message.generatedByProvider = .openai
        message.generatedByModel = "gpt-5.5"

        let encoder = JSONEncoder()
        let data = try encoder.encode(message)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(decoded.generatedByProvider, .openai)
        XCTAssertEqual(decoded.generatedByModel, "gpt-5.5")
    }

    // MARK: - Backward Compatibility Tests

    func testDecodingLegacyMessageWithoutTimestamp() throws {
        let legacyJSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "content": "Legacy message",
            "isCurrentUser": true
        }
        """

        let data = legacyJSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(message.content, "Legacy message")
        XCTAssertTrue(message.isCurrentUser)
        XCTAssertNotNil(message.timestamp) // Should default to current date
    }

    func testDecodingLegacyMessageWithImageURL() throws {
        // Legacy format had imageURL as full URL instead of filename
        let legacyJSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "content": "Message with old image URL",
            "isCurrentUser": false,
            "imageURL": "file:///path/to/GeneratedImages/old_image.png"
        }
        """

        let data = legacyJSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: data)

        // Should extract filename from old URL
        XCTAssertEqual(message.imageFilename, "old_image.png")
        XCTAssertNil(message.remoteImageURL) // Local URL should become filename
    }

    func testDecodingLegacyMessageWithRemoteImageURL() throws {
        let legacyJSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "content": "Message with remote image",
            "isCurrentUser": false,
            "imageURL": "https://example.com/remote_image.png"
        }
        """

        let data = legacyJSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: data)

        // Remote URL should be preserved
        XCTAssertNil(message.imageFilename)
        XCTAssertEqual(message.remoteImageURL?.absoluteString, "https://example.com/remote_image.png")
    }

    func testDecodingLegacyMessageWithUserImageURL() throws {
        let legacyJSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "content": "Message with old user image",
            "isCurrentUser": true,
            "userImageURL": "file:///path/to/UserImages/user_photo.jpg"
        }
        """

        let data = legacyJSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(message.userImageFilename, "user_photo.jpg")
    }

    func testDecodingLegacyMessageWithDocumentURLs() throws {
        let legacyJSON = """
        {
            "id": "550e8400-e29b-41d4-a716-446655440000",
            "content": "Message with documents",
            "isCurrentUser": true,
            "attachedDocumentURLs": [
                "file:///path/to/AttachedDocuments/doc1.pdf",
                "file:///path/to/AttachedDocuments/doc2.txt"
            ]
        }
        """

        let data = legacyJSON.data(using: .utf8)!
        let decoder = JSONDecoder()
        let message = try decoder.decode(Message.self, from: data)

        XCTAssertEqual(message.attachedDocumentFilenames, ["doc1.pdf", "doc2.txt"])
    }

    // MARK: - Video Generation Status Tests

    func testVideoGenerationStatusEncodingDecoding() throws {
        let statuses: [VideoGenerationStatus] = [.queued, .inProgress, .completed, .failed]

        for status in statuses {
            let encoder = JSONEncoder()
            let data = try encoder.encode(status)

            let decoder = JSONDecoder()
            let decoded = try decoder.decode(VideoGenerationStatus.self, from: data)

            XCTAssertEqual(decoded, status)
        }
    }

    func testVideoGenerationStatusRawValues() {
        XCTAssertEqual(VideoGenerationStatus.queued.rawValue, "queued")
        XCTAssertEqual(VideoGenerationStatus.inProgress.rawValue, "in_progress")
        XCTAssertEqual(VideoGenerationStatus.completed.rawValue, "completed")
        XCTAssertEqual(VideoGenerationStatus.failed.rawValue, "failed")
    }

    // MARK: - Computed Property Tests

    func testImageURLWithFilename() {
        var message = Message(content: "Test", isCurrentUser: false)
        message.imageFilename = "test_image.png"

        let imageURL = message.imageURL
        XCTAssertNotNil(imageURL)
        XCTAssertTrue(imageURL?.path.contains("GeneratedImages") ?? false)
        XCTAssertTrue(imageURL?.lastPathComponent == "test_image.png")
    }

    func testImageURLWithRemoteURL() {
        let remoteURL = URL(string: "https://example.com/remote.png")!
        let message = Message(content: "Test", isCurrentUser: false, remoteImageUrl: remoteURL)

        XCTAssertEqual(message.imageURL, remoteURL)
    }

    func testUserImageURL() {
        var message = Message(content: "Test", isCurrentUser: true)
        message.userImageFilename = "user_photo.jpg"

        let url = message.userImageURL
        XCTAssertNotNil(url)
        XCTAssertTrue(url?.path.contains("UserImages") ?? false)
    }

    func testUserImageURLsWithMultipleImages() {
        var message = Message(content: "Test", isCurrentUser: true)
        message.userImageFilenames = ["photo1.jpg", "photo2.jpg", "photo3.jpg"]

        let urls = message.userImageURLs
        XCTAssertNotNil(urls)
        XCTAssertEqual(urls?.count, 3)
    }

    func testUserImageURLsFallbackToSingle() {
        var message = Message(content: "Test", isCurrentUser: true)
        message.userImageFilename = "single_photo.jpg"
        message.userImageFilenames = nil

        let urls = message.userImageURLs
        XCTAssertEqual(urls?.count, 1)
    }

    func testGetImageURLForPrivate() {
        var message = Message(content: "Test", isCurrentUser: false)
        message.imageFilename = "private_image.png"

        let privateURL = message.getImageURL(isPrivate: true)
        let publicURL = message.getImageURL(isPrivate: false)

        XCTAssertTrue(privateURL?.path.contains("PrivateGeneratedImages") ?? false)
        XCTAssertTrue(publicURL?.path.contains("GeneratedImages") ?? false)
        XCTAssertFalse(publicURL?.path.contains("Private") ?? true)
    }

    func testGetUserImageURLForPrivate() {
        var message = Message(content: "Test", isCurrentUser: true)
        message.userImageFilename = "private_user_image.jpg"

        let privateURL = message.getUserImageURL(isPrivate: true)
        let publicURL = message.getUserImageURL(isPrivate: false)

        XCTAssertTrue(privateURL?.path.contains("PrivateUserImages") ?? false)
        XCTAssertTrue(publicURL?.path.contains("UserImages") ?? false)
        XCTAssertFalse(publicURL?.path.contains("Private") ?? true)
    }

    func testGetVideoURL() {
        var message = Message(content: "Test", isCurrentUser: false)
        message.videoFilename = "video.mp4"

        let url = message.videoURL
        XCTAssertNotNil(url)
        XCTAssertTrue(url?.path.contains("GeneratedVideos") ?? false)
    }

    func testGetVideoURLForPrivate() {
        var message = Message(content: "Test", isCurrentUser: false)
        message.videoFilename = "private_video.mp4"

        let privateURL = message.getVideoURL(isPrivate: true)
        let publicURL = message.getVideoURL(isPrivate: false)

        XCTAssertTrue(privateURL?.path.contains("PrivateGeneratedVideos") ?? false)
        XCTAssertFalse(publicURL?.path.contains("Private") ?? true)
    }

    func testAttachedDocumentURLs() {
        var message = Message(content: "Test", isCurrentUser: true)
        message.attachedDocumentFilenames = ["doc1.pdf", "doc2.txt"]

        let urls = message.attachedDocumentURLs
        XCTAssertNotNil(urls)
        XCTAssertEqual(urls?.count, 2)
        XCTAssertTrue(urls?.first?.path.contains("AttachedDocuments") ?? false)
    }

    // MARK: - Equatable/Hashable Tests

    func testMessageEquatable() {
        let message1 = Message(id: UUID(), content: "Test", isCurrentUser: true)
        var message2 = Message(id: message1.id, content: "Test", isCurrentUser: true)

        XCTAssertEqual(message1.id, message2.id)
        XCTAssertEqual(message1.content, message2.content)

        // Messages with different content but same ID
        message2 = Message(id: message1.id, content: "Different", isCurrentUser: true)
        // Note: Message uses default Equatable which checks all fields
    }

    func testMessageHashable() {
        var message1 = Message(content: "Test", isCurrentUser: true)
        var message2 = Message(content: "Test", isCurrentUser: true)

        // Different IDs should hash differently
        XCTAssertNotEqual(message1.hashValue, message2.hashValue)

        // Same message should hash the same
        message2 = message1
        XCTAssertEqual(message1.hashValue, message2.hashValue)
    }

    // MARK: - Default Message Tests

    func testDefaultMessage() {
        XCTAssertEqual(defaultMessage.content, "How can I help?")
        XCTAssertFalse(defaultMessage.isCurrentUser)
    }

    // MARK: - Suggested Message Tests

    func testSuggestedMessageInit() {
        let suggested = SuggestedMessage(header: "Test Header", body: "Test body text")

        XCTAssertEqual(suggested.header, "Test Header")
        XCTAssertEqual(suggested.body, "Test body text")
        XCTAssertEqual(suggested.category, .general)
        XCTAssertNotNil(suggested.id)
    }

    func testSuggestedMessageWithCategory() {
        let coding = SuggestedMessage(header: "Debug", body: "code", category: .coding)
        let vision = SuggestedMessage(header: "Analyze", body: "image", category: .vision)

        XCTAssertEqual(coding.category, .coding)
        XCTAssertEqual(vision.category, .vision)
    }

    func testSuggestedMessageHashable() {
        let message1 = SuggestedMessage(header: "Header", body: "Body")
        var message2 = message1

        XCTAssertEqual(message1.hashValue, message2.hashValue)

        message2 = SuggestedMessage(header: "Different", body: "Different")
        XCTAssertNotEqual(message1.hashValue, message2.hashValue)
    }

    // MARK: - Prompt Category Tests

    func testPromptCategoryExistence() {
        // Verify all expected categories exist
        let _: PromptCategory = .general
        let _: PromptCategory = .coding
        let _: PromptCategory = .research
        let _: PromptCategory = .creative
        let _: PromptCategory = .math
        let _: PromptCategory = .vision
        let _: PromptCategory = .data
        let _: PromptCategory = .imageGeneration
    }

    // MARK: - Data Source Tests

    func testDataSourceMessages() {
        let messages = DataSource.messages
        XCTAssertFalse(messages.isEmpty)
        XCTAssertEqual(messages.first?.content, defaultMessage.content)
    }

    func testDataSourceAppStorePreviewMessages() {
        let previewMessages = DataSource.AppStorePreviewMessages
        XCTAssertEqual(previewMessages.count, 3)
        XCTAssertEqual(previewMessages[0], defaultMessage)
        XCTAssertEqual(previewMessages[1].content, "Who are you?")
        XCTAssertTrue(previewMessages[1].isCurrentUser)
    }

    // MARK: - Available Prompts Tests

    func testGetAvailablePromptsForDrawThings() {
        let prompts = getAvailablePrompts(
            useCloudModel: true,
            cloudProvider: .drawThings,
            hasVisionSupport: false,
            isNewConversation: true
        )

        // All prompts should be image generation category
        for prompt in prompts {
            XCTAssertEqual(prompt.category, .imageGeneration)
        }
    }

    func testGetAvailablePromptsForLocalModel() {
        let prompts = getAvailablePrompts(
            useCloudModel: false,
            cloudProvider: .local,
            hasVisionSupport: false
        )

        XCTAssertFalse(prompts.isEmpty)
        // Should return basic prompts
        XCTAssertTrue(prompts.count <= 15)
    }

    func testGetAvailablePromptsWithVisionSupport() {
        // getAvailablePrompts shuffles the pooled prompts and returns
        // prefix(15), so a single draw can legitimately omit all three vision
        // prompts (this made the test flaky). The contract under test is that
        // vision prompts ARE in the pool when hasVisionSupport is true —
        // sample a bounded number of draws; one hit proves pool membership.
        // P(miss across 50 draws) is negligible and each draw is
        // microseconds, so this stays fast and effectively deterministic.
        var hasVisionPrompts = false
        for _ in 0..<50 {
            let prompts = getAvailablePrompts(
                useCloudModel: true,
                cloudProvider: .openai,
                hasVisionSupport: true
            )
            if prompts.contains(where: { $0.category == .vision }) {
                hasVisionPrompts = true
                break
            }
        }
        XCTAssertTrue(hasVisionPrompts,
                      "Vision prompts must be in the suggestion pool when hasVisionSupport is true")

        // The inverse must be strict: never a vision prompt without support.
        for _ in 0..<10 {
            let prompts = getAvailablePrompts(
                useCloudModel: true,
                cloudProvider: .openai,
                hasVisionSupport: false
            )
            XCTAssertFalse(prompts.contains { $0.category == .vision },
                           "Vision prompts must never appear without vision support")
        }
    }
}
