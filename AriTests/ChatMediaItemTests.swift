//
//  ChatMediaItemTests.swift
//  AriTests
//
//  The gallery's items for a conversation: which messages contribute
//  pictures, in what order, with which caption; that a public picture loads
//  straight from disk while a private one is decrypted in memory and handed
//  out only as a temporary decrypted copy; and that a video item finds its
//  file in the right folder. Files are written under unique names in the
//  simulator container's own folders and removed afterwards.
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
import MediaStream
@testable import Ari

final class ChatMediaItemTests: XCTestCase {

    private var written: [URL] = []

    override func setUp() {
        super.setUp()
        TestEncryptionKey.ensure()
    }

    override func tearDown() {
        for url in written { try? FileManager.default.removeItem(at: url) }
        written = []
        super.tearDown()
    }

    // MARK: Fixtures

    private func pngData(width: Int = 8, height: Int = 6) -> Data {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            rgba[index * 4] = 200; rgba[index * 4 + 1] = 40; rgba[index * 4 + 2] = 90; rgba[index * 4 + 3] = 255
        }
        let image = FrameBytes.image(fromRGBA: rgba, width: width, height: height)!
        return PhotoCompositor.png(image)!
    }

    /// Where an item reads from, taken from the item itself so the test
    /// can't disagree with it about which folder that is.
    private func url(of item: AriMessageMediaItem) -> URL {
        URL(string: item.sensitiveShieldKey)!
    }

    private func write(_ data: Data, for item: AriMessageMediaItem) throws {
        let url = url(of: item)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        written.append(url)
    }

    private func unique(_ ext: String = "png") -> String { "cov-\(UUID().uuidString).\(ext)" }

    // MARK: Gathering

    func testGatheringFindsEveryPictureWithTheUserPromptAndModel() throws {
        var conversation = Conversation()
        conversation.messages = [
            Message(content: "a fox in snow", isCurrentUser: true),
            {
                var reply = Message(content: "", isCurrentUser: false)
                reply.imageFilename = "gen-1.png"
                reply.generatedByProvider = .openai
                reply.generatedByModel = "gpt-image-2"
                return reply
            }(),
            {
                var mine = Message(content: "look", isCurrentUser: true)
                mine.userImageFilename = "mine-1.png"
                mine.userImageFilenames = ["mine-2.png", "mine-3.png"]
                return mine
            }(),
            Message(content: "no pictures here", isCurrentUser: false),
        ]
        let items = conversation.getAllMediaItems()
        XCTAssertEqual(items.count, 4)

        let generated = try XCTUnwrap(items.first as? AriMessageMediaItem)
        XCTAssertEqual(generated.filename, "gen-1.png")
        XCTAssertFalse(generated.isUserImage)
        XCTAssertEqual(generated.userPrompt, "a fox in snow", "the prompt is the user message before the reply")
        XCTAssertEqual(generated.modelName, ModelSelectionHelper.getDisplayName(for: "gpt-image-2", provider: .openai))
        XCTAssertEqual(generated.type, .image, "a missing file is never treated as animated")

        let userItems = items.dropFirst().compactMap { $0 as? AriMessageMediaItem }
        XCTAssertEqual(userItems.map(\.filename), ["mine-1.png", "mine-2.png", "mine-3.png"])
        XCTAssertTrue(userItems.allSatisfy { $0.isUserImage && $0.userPrompt == nil })
    }

    func testAPrivateConversationsItemsArePrivate() {
        var conversation = Conversation()
        conversation.isPrivate = true
        var reply = Message(content: "", isCurrentUser: false)
        reply.imageFilename = "secret.png"
        conversation.messages = [reply]
        let item = conversation.getAllMediaItems().first as? AriMessageMediaItem
        XCTAssertEqual(item?.isPrivate, true)
        XCTAssertNil(item?.userPrompt, "no user message before it")
        XCTAssertTrue(item.map(url(of:))?.path.contains("PrivateGeneratedImages") ?? false)
    }

    // MARK: Public pictures

    func testAPublicPictureLoadsFromDiskAndSharesACopy() async throws {
        let item = AriMessageMediaItem(filename: unique(), isPrivate: false, userPrompt: "p", modelName: "m")
        let data = pngData()
        try write(data, for: item)

        XCTAssertEqual(item.sourceURL?.standardizedFileURL, url(of: item).standardizedFileURL)
        XCTAssertNotNil(item.diskCacheKey)
        let image = await item.loadImage()
        XCTAssertEqual(image?.size.width, 8)
        let imageURL = await item.loadImageURL()
        XCTAssertEqual(imageURL?.standardizedFileURL, url(of: item).standardizedFileURL,
                       "a public picture is handed out where it is")
        let videoURL = await item.loadVideoURL()
        XCTAssertNil(videoURL)
        let videoDuration = await item.getVideoDuration()
        XCTAssertNil(videoDuration)
        let animatedDuration = await item.getAnimatedImageDuration()
        XCTAssertNil(animatedDuration, "not animated")
        let hasAudio = await item.hasAudioTrack()
        XCTAssertFalse(hasAudio)

        let shareable = await item.getShareableItem()
        let shared = try XCTUnwrap(shareable as? URL)
        written.append(shared)
        XCTAssertNotEqual(shared.standardizedFileURL, url(of: item).standardizedFileURL, "shared as a temporary copy")
        XCTAssertEqual(try Data(contentsOf: shared), data)

        let plaintext = await item.sensitivePlaintextData()
        XCTAssertEqual(plaintext, data)

        // No EXIF in the file: the stored prompt and model are the caption.
        let caption = await item.getCaption()
        XCTAssertEqual(caption, "p\n\nModel: m")
    }

    func testCaptionPrefersThePromptWrittenIntoThePicture() async throws {
        let saved = try ImageEncryptionHelper.shared.saveGeneratedImage(
            data: pngData(), isPrivate: false, userPrompt: "from exif", modelName: "Model X")
        let helperURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GeneratedImages").appendingPathComponent(saved)
        let item = AriMessageMediaItem(filename: unique(), isPrivate: false, userPrompt: "stored", modelName: "stored model")
        let exifData = try Data(contentsOf: helperURL)
        try? FileManager.default.removeItem(at: helperURL)
        try write(exifData, for: item)

        let caption = await item.getCaption()
        XCTAssertEqual(caption?.hasPrefix("from exif"), true, caption ?? "nil")
    }

    func testUserPicturesHaveNoCaptionAndMissingFilesNothingToShare() async {
        let mine = AriMessageMediaItem(filename: unique(), isPrivate: false, isUserImage: true, userPrompt: "p")
        let caption = await mine.getCaption()
        XCTAssertNil(caption)
        XCTAssertTrue(url(of: mine).path.contains("/UserImages/"))

        XCTAssertNil(mine.sourceURL, "nothing on disk")
        let shared = await mine.getShareableItem()
        XCTAssertNil(shared)
        let imageURL = await mine.loadImageURL()
        XCTAssertNil(imageURL)
        let plaintext = await mine.sensitivePlaintextData()
        XCTAssertNil(plaintext)
    }

    func testAnimatedItemsAreNeverDiskCached() {
        let item = AriMessageMediaItem(filename: unique("gif"), isPrivate: false, isAnimated: true)
        XCTAssertEqual(item.type, .animatedImage)
        XCTAssertNil(item.diskCacheKey, "a JPEG thumbnail would lose the animation")
    }

    // MARK: Private pictures

    func testAPrivatePictureIsDecryptedInMemoryAndSharedDecrypted() async throws {
        let item = AriMessageMediaItem(filename: unique(), isPrivate: true)
        let data = pngData(width: 5, height: 4)
        try write(try EncryptionManager.shared.encrypt(data), for: item)

        XCTAssertNil(item.sourceURL, "a private file is never handed out as-is")
        let image = await item.loadImage()
        XCTAssertEqual(image?.size.width, 5)

        let plaintext = await item.sensitivePlaintextData()
        XCTAssertEqual(plaintext, data)

        let loadedURL = await item.loadImageURL()
        let decryptedURL = try XCTUnwrap(loadedURL)
        written.append(decryptedURL)
        XCTAssertEqual(try Data(contentsOf: decryptedURL), data)
        XCTAssertNotEqual(decryptedURL.standardizedFileURL, url(of: item).standardizedFileURL)

        let shareable = await item.getShareableItem()
        let shared = try XCTUnwrap(shareable as? URL)
        written.append(shared)
        XCTAssertEqual(try Data(contentsOf: shared), data)
    }

    func testAPrivatePictureThatWontDecryptLoadsNothing() async throws {
        let item = AriMessageMediaItem(filename: unique(), isPrivate: true)
        try write(Data("not ciphertext".utf8), for: item)
        let image = await item.loadImage()
        XCTAssertNil(image)
        let imageURL = await item.loadImageURL()
        XCTAssertNil(imageURL)
        let shared = await item.getShareableItem()
        XCTAssertNil(shared)
    }

    // MARK: Video

    func testVideoItemCaptionAndFolder() async {
        let item = ChatViewVideoMediaItem(filename: unique("mp4"), isPrivate: false, userPrompt: "a wave", modelName: "Grok Imagine Video")
        XCTAssertEqual(item.type, .video)
        XCTAssertTrue(item.sensitiveShieldKey.contains("/GeneratedVideos/"))
        let caption = await item.getCaption()
        XCTAssertEqual(caption, "a wave\n\nModel: Grok Imagine Video")
        let noModel = await ChatViewVideoMediaItem(filename: "x.mp4", isPrivate: true, userPrompt: "p").getCaption()
        XCTAssertEqual(noModel, "p")
        let none = await ChatViewVideoMediaItem(filename: "x.mp4", isPrivate: true).getCaption()
        XCTAssertNil(none)
        XCTAssertTrue(ChatViewVideoMediaItem(filename: "x.mp4", isPrivate: true).sensitiveShieldKey.contains("PrivateGeneratedVideos"))
    }

    func testAMissingVideoHasNothingToPlay() async {
        let item = ChatViewVideoMediaItem(filename: unique("mp4"), isPrivate: false)
        let url = await item.loadVideoURL()
        XCTAssertNil(url)
        let poster = await item.loadImage()
        XCTAssertNil(poster)
        let duration = await item.getVideoDuration()
        XCTAssertNil(duration)
        let animated = await item.getAnimatedImageDuration()
        XCTAssertNil(animated)
        let audio = await item.hasAudioTrack()
        XCTAssertFalse(audio)
        let shareable = await item.getShareableItem()
        XCTAssertNil(shareable)
        let plaintext = await item.sensitivePlaintextData()
        XCTAssertNil(plaintext, "no poster frame: the guard fails closed")
    }

    func testAPrivateVideoIsDecryptedToATemporaryFile() async throws {
        let item = ChatViewVideoMediaItem(filename: unique("mp4"), isPrivate: true)
        let url = URL(string: item.sensitiveShieldKey)!
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("pretend movie".utf8)
        try EncryptionManager.shared.encrypt(bytes).write(to: url)
        written.append(url)

        let loadedVideo = await item.loadVideoURL()
        let decrypted = try XCTUnwrap(loadedVideo)
        written.append(decrypted)
        XCTAssertEqual(try Data(contentsOf: decrypted), bytes)
        XCTAssertNotEqual(decrypted.standardizedFileURL, url.standardizedFileURL)
        // Not a real movie, so there is no frame and no duration to read.
        let poster = await item.loadImage()
        XCTAssertNil(poster)
    }
}
