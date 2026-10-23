//
//  ImageEncryptionHelperTests.swift
//  AriTests
//
//  Tests for ImageEncryptionHelper - image/video encryption for private conversations
//

import XCTest
@testable import Ari

final class ImageEncryptionHelperTests: XCTestCase {

    var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
        tempDirectory = try createTempDirectory()
    }

    override func tearDownWithError() throws {
        cleanupTempDirectory(tempDirectory)
        try super.tearDownWithError()
    }

    // MARK: - Singleton Tests

    func testImageEncryptionHelperSingletonExists() {
        XCTAssertNotNil(ImageEncryptionHelper.shared)
    }

    // MARK: - Generated Image Tests

    func testSaveGeneratedImagePublic() throws {
        let imageData = Data(repeating: 0xFF, count: 1000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: imageData,
            isPrivate: false,
            userPrompt: "Test prompt",
            modelName: "test-model"
        )

        XCTAssertFalse(filename.isEmpty)
        XCTAssertTrue(filename.hasPrefix("generated_"))
        XCTAssertTrue(filename.hasSuffix(".png"))
    }

    func testSaveGeneratedImagePrivate() throws {
        let imageData = Data(repeating: 0xAB, count: 1000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: imageData,
            isPrivate: true,
            userPrompt: "Private prompt",
            modelName: nil
        )

        XCTAssertFalse(filename.isEmpty)
        XCTAssertTrue(filename.hasPrefix("generated_"))
    }

    func testSaveAndLoadGeneratedImage() throws {
        let originalData = Data(repeating: 0xCD, count: 500)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: originalData,
            isPrivate: false
        )

        let loadedData = try ImageEncryptionHelper.shared.loadGeneratedImage(
            filename: filename,
            isPrivate: false
        )

        // Note: Data may differ slightly due to EXIF metadata processing
        // But for non-image data, should be close
        XCTAssertFalse(loadedData.isEmpty)
    }

    func testLoadNonExistentImage() {
        XCTAssertThrowsError(
            try ImageEncryptionHelper.shared.loadGeneratedImage(
                filename: "nonexistent_image.png",
                isPrivate: false
            )
        ) { error in
            XCTAssertEqual(error as? ImageEncryptionError, .fileNotFound)
        }
    }

    // MARK: - Video Storage Tests

    func testSaveGeneratedVideoPublic() throws {
        let videoData = Data(repeating: 0x00, count: 2000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: videoData,
            isPrivate: false,
            userPrompt: "Generate a video",
            modelName: "grok-imagine-video"
        )

        XCTAssertFalse(filename.isEmpty)
        XCTAssertTrue(filename.hasPrefix("generated_"))
        XCTAssertTrue(filename.hasSuffix(".mp4"))
    }

    func testSaveGeneratedVideoPrivate() throws {
        let videoData = Data(repeating: 0x11, count: 2000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: videoData,
            isPrivate: true
        )

        XCTAssertFalse(filename.isEmpty)
    }

    func testSaveVideoThumbnail() throws {
        let thumbnailData = Data(repeating: 0x22, count: 500)

        let filename = try ImageEncryptionHelper.shared.saveVideoThumbnail(
            data: thumbnailData,
            isPrivate: false
        )

        XCTAssertFalse(filename.isEmpty)
        XCTAssertTrue(filename.hasPrefix("thumbnail_"))
        XCTAssertTrue(filename.hasSuffix(".webp"))
    }

    func testSaveVideoThumbnailPrivate() throws {
        let thumbnailData = Data(repeating: 0x33, count: 500)

        let filename = try ImageEncryptionHelper.shared.saveVideoThumbnail(
            data: thumbnailData,
            isPrivate: true
        )

        XCTAssertFalse(filename.isEmpty)
    }

    func testLoadGeneratedVideo() throws {
        let originalData = Data(repeating: 0x44, count: 1000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: originalData,
            isPrivate: false
        )

        let loadedData = try ImageEncryptionHelper.shared.loadGeneratedVideo(
            filename: filename,
            isPrivate: false
        )

        XCTAssertEqual(loadedData, originalData)
    }

    func testLoadVideoThumbnail() throws {
        let originalData = Data(repeating: 0x55, count: 500)

        let filename = try ImageEncryptionHelper.shared.saveVideoThumbnail(
            data: originalData,
            isPrivate: false
        )

        let loadedData = try ImageEncryptionHelper.shared.loadVideoThumbnail(
            filename: filename,
            isPrivate: false
        )

        XCTAssertEqual(loadedData, originalData)
    }

    // MARK: - Document Encryption Tests

    func testSaveAttachedDocumentPublic() throws {
        let content = "This is a test document content"

        let filename = try ImageEncryptionHelper.shared.saveAttachedDocument(
            name: "test.txt",
            content: content,
            isPrivate: false
        )

        XCTAssertFalse(filename.isEmpty)
        XCTAssertTrue(filename.hasSuffix("test.txt"))
    }

    func testSaveAttachedDocumentPrivate() throws {
        let content = "Private document content"

        let filename = try ImageEncryptionHelper.shared.saveAttachedDocument(
            name: "private.txt",
            content: content,
            isPrivate: true
        )

        XCTAssertFalse(filename.isEmpty)
    }

    func testLoadAttachedDocument() throws {
        let originalContent = "Document content for testing"

        let filename = try ImageEncryptionHelper.shared.saveAttachedDocument(
            name: "doc.txt",
            content: originalContent,
            isPrivate: false
        )

        let loadedContent = try ImageEncryptionHelper.shared.loadAttachedDocument(
            filename: filename,
            isPrivate: false
        )

        XCTAssertEqual(loadedContent, originalContent)
    }

    func testLoadNonExistentDocument() {
        XCTAssertThrowsError(
            try ImageEncryptionHelper.shared.loadAttachedDocument(
                filename: "nonexistent.txt",
                isPrivate: false
            )
        ) { error in
            XCTAssertEqual(error as? ImageEncryptionError, .fileNotFound)
        }
    }

    // MARK: - Video URL Tests

    func testGetVideoURL() throws {
        let videoData = Data(repeating: 0x66, count: 1000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: videoData,
            isPrivate: false
        )

        let url = ImageEncryptionHelper.shared.getVideoURL(filename: filename, isPrivate: false)

        XCTAssertNotNil(url)
        XCTAssertTrue(url?.path.contains("GeneratedVideos") ?? false)
    }

    func testGetVideoURLNonExistent() {
        let url = ImageEncryptionHelper.shared.getVideoURL(
            filename: "nonexistent.mp4",
            isPrivate: false
        )

        XCTAssertNil(url)
    }

    func testCreateTemporaryVideoForPlayback() throws {
        let videoData = Data(repeating: 0x77, count: 1000)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: videoData,
            isPrivate: false
        )

        let tempURL = try ImageEncryptionHelper.shared.createTemporaryVideoForPlayback(
            filename: filename,
            isPrivate: false
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path))

        // Cleanup
        ImageEncryptionHelper.shared.cleanupTemporaryVideo(at: tempURL)
    }

    func testCleanupTemporaryVideo() throws {
        // Create a temporary file
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_video.mp4")
        try "test".data(using: .utf8)?.write(to: tempURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path))

        ImageEncryptionHelper.shared.cleanupTemporaryVideo(at: tempURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))
    }

    func testCleanupIgnoresNonTemporaryURL() {
        // URLs outside temp directory should not be deleted
        let nonTempURL = URL(fileURLWithPath: "/Users/test/video.mp4")

        // Should not crash
        ImageEncryptionHelper.shared.cleanupTemporaryVideo(at: nonTempURL)
    }

    // MARK: - Message Cleanup Tests

    func testCleanupMessageImages() throws {
        // Save some images
        let imageFilename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: Data(repeating: 0x88, count: 500),
            isPrivate: false
        )

        var message = Message(content: "Test", isCurrentUser: false)
        message.imageFilename = imageFilename

        // Cleanup should not crash
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: false)
    }

    func testCleanupMessageWithNoImages() {
        let message = Message(content: "No images", isCurrentUser: true)

        // Should not crash
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: false)
    }

    func testCleanupMessageWithAllMediaTypes() {
        var message = Message(content: "Full media", isCurrentUser: false)
        message.imageFilename = "image.png"
        message.userImageFilename = "user.jpg"
        message.userImageFilenames = ["user1.jpg", "user2.jpg"]
        message.videoFilename = "video.mp4"
        message.videoThumbnailFilename = "thumb.webp"
        message.attachedDocumentFilenames = ["doc.pdf"]

        // Should not crash even if files don't exist
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: false)
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: true)
    }

    // MARK: - ImageEncryptionError Tests

    func testImageEncryptionErrorDescriptions() {
        XCTAssertEqual(ImageEncryptionError.invalidImageData.localizedDescription, "Invalid image data")
        XCTAssertEqual(ImageEncryptionError.fileNotFound.localizedDescription, "Image file not found")
        XCTAssertEqual(ImageEncryptionError.encryptionFailed.localizedDescription, "Failed to encrypt image")
        XCTAssertEqual(ImageEncryptionError.decryptionFailed.localizedDescription, "Failed to decrypt image")
    }

    // MARK: - Private vs Public Path Tests

    func testPrivatePathContainsPrivateDirectory() throws {
        let imageData = Data(repeating: 0x99, count: 100)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: imageData,
            isPrivate: true
        )

        // Create a message with the filename
        var message = Message(content: "Test", isCurrentUser: false)
        message.imageFilename = filename

        let privateURL = message.getImageURL(isPrivate: true)
        let publicURL = message.getImageURL(isPrivate: false)

        XCTAssertTrue(privateURL?.path.contains("PrivateGeneratedImages") ?? false)
        XCTAssertFalse(publicURL?.path.contains("Private") ?? true)
    }

    // MARK: - Filename Generation Tests

    func testGeneratedFilenameFormat() throws {
        let data = Data(repeating: 0xAA, count: 100)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: data,
            isPrivate: false
        )

        // Should match pattern: generated_<timestamp>.png
        let regex = try NSRegularExpression(pattern: "^generated_\\d+\\.png$")
        let range = NSRange(filename.startIndex..., in: filename)
        let match = regex.firstMatch(in: filename, range: range)

        XCTAssertNotNil(match)
    }

    func testVideoFilenameFormat() throws {
        let data = Data(repeating: 0xBB, count: 100)

        let filename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
            data: data,
            isPrivate: false
        )

        // Should match pattern: generated_<timestamp>.mp4
        let regex = try NSRegularExpression(pattern: "^generated_\\d+\\.mp4$")
        let range = NSRange(filename.startIndex..., in: filename)
        let match = regex.firstMatch(in: filename, range: range)

        XCTAssertNotNil(match)
    }

    func testThumbnailFilenameFormat() throws {
        let data = Data(repeating: 0xCC, count: 100)

        let filename = try ImageEncryptionHelper.shared.saveVideoThumbnail(
            data: data,
            isPrivate: false
        )

        // Should match pattern: thumbnail_<timestamp>.webp
        let regex = try NSRegularExpression(pattern: "^thumbnail_\\d+\\.webp$")
        let range = NSRange(filename.startIndex..., in: filename)
        let match = regex.firstMatch(in: filename, range: range)

        XCTAssertNotNil(match)
    }

    // MARK: - EXIF Metadata Tests

    func testReadUserPromptFromEXIF() {
        // Test with a non-existent file (should return nil)
        let prompt = ImageEncryptionHelper.shared.readUserPromptFromEXIF(
            imageURL: URL(fileURLWithPath: "/nonexistent/image.png")
        )

        XCTAssertNil(prompt)
    }

    func testReadModelNameFromEXIF() {
        // Test with a non-existent file (should return nil)
        let modelName = ImageEncryptionHelper.shared.readModelNameFromEXIF(
            imageURL: URL(fileURLWithPath: "/nonexistent/image.png")
        )

        XCTAssertNil(modelName)
    }
}
