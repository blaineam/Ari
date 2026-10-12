//
//  ImageEncryptionHelperMediaTests.swift
//  AriTests
//
//  User-attached images through the plaintext/encrypted split, the privacy
//  migration that moves every file a message references when a conversation is
//  made private (or public again), and prompt/model metadata read back out of
//  a generated image's EXIF/TIFF/IPTC.
//
//  Files go in the simulator container's Documents, under names unique to each
//  test, and are removed afterwards.
//

import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

final class ImageEncryptionHelperMediaTests: XCTestCase {

    private let helper = ImageEncryptionHelper.shared
    private var cleanup: [URL] = []
    private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    override func setUpWithError() throws {
        try super.setUpWithError()
        TestEncryptionKey.ensure()
    }

    override func tearDown() {
        for url in cleanup { try? FileManager.default.removeItem(at: url) }
        cleanup = []
        super.tearDown()
    }

    private func image(_ color: UIColor = .systemTeal, side: CGFloat = 16) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            color.setFill(); context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func file(_ subdirectory: String, _ name: String) -> URL {
        let url = documents.appendingPathComponent(subdirectory).appendingPathComponent(name)
        cleanup.append(url)
        return url
    }

    private func place(_ data: Data, _ subdirectory: String, _ name: String) throws -> URL {
        let url = file(subdirectory, name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: - User images

    func testARegularUserImageIsStoredReadableAndLoadsBack() async throws {
        let name = try await helper.saveUserImage(image(), isPrivate: false)
        let url = file("UserImages", name)

        XCTAssertTrue(name.hasPrefix("user_image_") && name.hasSuffix(".jpg"))
        XCTAssertNotNil(UIImage(data: try Data(contentsOf: url)), "regular images are plain JPEGs on disk")
        XCTAssertNotNil(try helper.loadUserImage(filename: name, isPrivate: false))
    }

    func testAPrivateUserImageIsEncryptedOnDiskAndDecryptsOnLoad() async throws {
        let name = try await helper.saveUserImage(image(.systemPink), isPrivate: true)
        let url = file("PrivateUserImages", name)

        XCTAssertNil(UIImage(data: try Data(contentsOf: url)), "the file on disk is ciphertext, not an image")
        XCTAssertNotNil(try helper.loadUserImage(filename: name, isPrivate: true))
    }

    func testLoadingAMissingUserImageGivesNilNotAnError() throws {
        XCTAssertNil(try helper.loadUserImage(filename: "nope-\(UUID().uuidString).jpg", isPrivate: false))
        XCTAssertNil(try helper.loadUserImage(filename: "nope-\(UUID().uuidString).jpg", isPrivate: true))
    }

    func testPlaintextFoundUnderThePrivateDirectoryFailsDecryptionInsteadOfBeingShown() throws {
        let name = unique("jpg")
        _ = try place(Data("not ciphertext".utf8), "PrivateUserImages", name)
        XCTAssertThrowsError(try helper.loadUserImage(filename: name, isPrivate: true))
    }

    func testSavingSeveralImagesReturnsOneUniqueFilenamePerImage() async throws {
        let names = try await helper.saveUserImages([image(.red), image(.green), image(.blue)], isPrivate: false)
        for name in names { _ = file("UserImages", name) }

        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(Set(names).count, 3)
    }

    func testAnImageThatCannotBeEncodedThrows() async {
        do {
            _ = try await helper.saveUserImage(UIImage(), isPrivate: false)
            XCTFail("an empty UIImage has no JPEG representation")
        } catch let error as ImageEncryptionError {
            XCTAssertEqual(error.localizedDescription, "Invalid image data")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testSavingManyImagesSkipsTheOnesThatFailRatherThanDroppingAll() async throws {
        let names = try await helper.saveUserImages([image(.red), UIImage(), image(.blue)], isPrivate: false)
        for name in names { _ = file("UserImages", name) }
        XCTAssertEqual(names.count, 2)
    }

    // MARK: - Privacy migration

    private func unique(_ ext: String) -> String { "mig-\(UUID().uuidString).\(ext)" }

    func testMakingAConversationPrivateEncryptsAndMovesEveryReferencedFile() throws {
        let userImage = unique("jpg"), generated = unique("png"), video = unique("mp4"),
            thumb = unique("webp"), doc = unique("txt")
        let plain = Data("plain bytes".utf8)
        let sources = [
            try place(plain, "UserImages", userImage),
            try place(plain, "GeneratedImages", generated),
            try place(plain, "GeneratedVideos", video),
            try place(plain, "GeneratedVideos", thumb),
            try place(plain, "AttachedDocuments", doc),
        ]
        var message = Message(content: "m", isCurrentUser: true)
        message.userImageFilenames = [userImage]
        message.imageFilename = generated
        message.videoFilename = video
        message.videoThumbnailFilename = thumb
        message.attachedDocumentFilenames = [doc]
        let targets = [
            file("PrivateUserImages", userImage), file("PrivateGeneratedImages", generated),
            file("PrivateGeneratedVideos", video), file("PrivateGeneratedVideos", thumb),
            file("PrivateAttachedDocuments", doc),
        ]

        helper.migrateMessageMedia(message: message, toPrivate: true)

        for source in sources { XCTAssertFalse(exists(source), "\(source.lastPathComponent) must not stay behind in plaintext") }
        for target in targets {
            XCTAssertTrue(exists(target))
            let stored = try Data(contentsOf: target)
            XCTAssertNotEqual(stored, plain)
            XCTAssertEqual(try EncryptionManager.shared.decrypt(stored), plain, "round-trips under the passphrase")
        }
    }

    func testMakingAConversationPublicAgainDecryptsTheFilesBack() throws {
        let name = unique("jpg")
        let plain = Data("secret image".utf8)
        let sealed = try EncryptionManager.shared.encrypt(plain)
        let source = try place(sealed, "PrivateUserImages", name)
        let target = file("UserImages", name)
        var message = Message(content: "m", isCurrentUser: true)
        message.userImageFilename = name

        helper.migrateMessageMedia(message: message, toPrivate: false)

        XCTAssertFalse(exists(source))
        XCTAssertEqual(try Data(contentsOf: target), plain)
    }

    func testMigrationLeavesTheSourceInPlaceWhenItCannotBeTransformed() throws {
        let name = unique("jpg")
        let corrupt = Data("this was never ciphertext".utf8)
        let source = try place(corrupt, "PrivateUserImages", name)
        var message = Message(content: "m", isCurrentUser: true)
        message.userImageFilename = name

        helper.migrateMessageMedia(message: message, toPrivate: false)

        XCTAssertTrue(exists(source), "a failed decrypt must never delete the only copy")
        XCTAssertFalse(exists(file("UserImages", name)))
    }

    func testMigrationSkipsMissingFilesAndScreenshotAssetReferences() {
        var message = Message(content: "m", isCurrentUser: true)
        message.imageFilename = "\(ariScreenshotAssetScheme)://demo-asset"
        message.userImageFilename = unique("jpg")
        helper.migrateMessageMedia(message: message, toPrivate: true)   // must simply return
    }

    // MARK: - Temporary playback copies

    func testAPlainVideoPlaysFromItsOwnURLAndAMissingOneThrows() throws {
        let name = unique("mp4")
        let url = try place(Data("v".utf8), "GeneratedVideos", name)

        XCTAssertEqual(try helper.createTemporaryVideoForPlayback(filename: name, isPrivate: false), url)
        XCTAssertThrowsError(try helper.createTemporaryVideoForPlayback(filename: unique("mp4"), isPrivate: false)) { error in
            guard case ImageEncryptionError.fileNotFound = error else { return XCTFail("expected fileNotFound, got \(error)") }
        }
    }

    func testAPrivateVideoIsDecryptedToATemporaryFileThatCleanupRemoves() throws {
        let name = unique("mp4")
        let bytes = Data("video bytes".utf8)
        _ = try place(try EncryptionManager.shared.encrypt(bytes), "PrivateGeneratedVideos", name)

        let temp = try helper.createTemporaryVideoForPlayback(filename: name, isPrivate: true)
        cleanup.append(temp)

        XCTAssertEqual(try Data(contentsOf: temp), bytes)
        XCTAssertTrue(temp.lastPathComponent.hasPrefix("temp_video_"))
        helper.cleanupTemporaryVideo(at: temp)
        XCTAssertFalse(exists(temp))
    }

    // MARK: - Metadata

    private func writeImage(properties: [CFString: Any]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("exif-\(UUID().uuidString).jpg")
        cleanup.append(url)
        let cg = try XCTUnwrap(image().cgImage)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cg, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testThePromptIsReadFromTheExifUserCommentFirst() throws {
        let url = try writeImage(properties: [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "a fox in snow"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: "ignored"],
        ])
        XCTAssertEqual(helper.readUserPromptFromEXIF(imageURL: url), "a fox in snow")
    }

    func testThePromptFallsBackToTheTIFFImageDescription() throws {
        let url = try writeImage(properties: [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: "from tiff"]])
        XCTAssertEqual(helper.readUserPromptFromEXIF(imageURL: url), "from tiff")
    }

    func testThePromptFallsBackToTheIPTCCaption() throws {
        let url = try writeImage(properties: [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "from iptc"]])
        XCTAssertEqual(helper.readUserPromptFromEXIF(imageURL: url), "from iptc")
    }

    func testAnImageWithNoPromptMetadataYieldsNil() throws {
        let url = try writeImage(properties: [:])
        XCTAssertNil(helper.readUserPromptFromEXIF(imageURL: url))
    }

    func testAnImageSoftwareTagThatIsNotAriYieldsNoModelName() throws {
        let foreign = try writeImage(properties: [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFSoftware: "Photoshop"]])
        XCTAssertNil(helper.readModelNameFromEXIF(imageURL: foreign))
        XCTAssertNil(helper.readModelNameFromEXIF(imageURL: try writeImage(properties: [:])))
    }
}
