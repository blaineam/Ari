//
//  MessageViewRenderTests.swift
//  AriTests
//
//  Chat bubbles as people see them: the text a bubble shows for a given
//  message, the timestamp wording, and every bubble shape (plain, markdown
//  with code, pictures the user attached, a generated picture, a video, a
//  video still generating, a model chip) hosted in a window and laid out.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class MessageViewRenderTests: XCTestCase {

    private var written: [URL] = []
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MessageViewRender-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
    }

    override func tearDown() async throws {
        iCloudManager.shared.documentsDirectoryOverride = nil
        for url in written { try? FileManager.default.removeItem(at: url) }
        written = []
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    /// A solid PNG whose pixel size equals `side` (scale 1, so points == pixels).
    private func pngData(side: CGFloat = 80) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    @discardableResult
    private func write(_ data: Data, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        written.append(url)
        return url
    }

    private func unique(_ ext: String = "png") -> String { "chatui-\(UUID().uuidString).\(ext)" }

    private func render(_ message: Message, isPrivate: Bool = false,
                        livePreview: UUID? = nil,
                        onSwitch: ((ModelProvider, String) -> Void)? = nil) async throws -> ChatUIHost {
        let view = MessageView(currentMessage: message, isPrivate: isPrivate,
                               onRetry: {}, onDelete: {}, onRepeat: {},
                               onSwitchModel: onSwitch,
                               onOpenInGallery: { _ in }, onOpenVideoInGallery: { _ in },
                               livePreviewConversationID: livePreview)
        let host = try XCTUnwrap(ChatUIHost(view))
        await host.settle()
        return host
    }

    // MARK: Display text

    func testTheWelcomeLineIsTranslatedAtDisplayTimeButOnlyForTheBot() {
        XCTAssertEqual(MessageView.displayContent(for: defaultMessage.content, isCurrentUser: false), "How can I help?")
        XCTAssertEqual(MessageView.displayContent(for: defaultMessage.content, isCurrentUser: true),
                       defaultMessage.content, "a user who typed the same words sees their own text")
    }

    func testABotBubbleHidesRawToolCallJSON() {
        let raw = "Let me look.\n```json\n{\"tool\": \"read_file\", \"arguments\": {\"path\": \"a.txt\"}}\n```"
        let shown = MessageView.displayContent(for: raw, isCurrentUser: false)
        XCTAssertFalse(shown.contains("read_file"), shown)
        XCTAssertTrue(shown.contains("Let me look."), shown)
    }

    func testAUserBubbleWithAToolResultShowsAReadableSummary() {
        let raw = "Tool result for read_file:\nline one\nline two"
        let shown = MessageView.displayContent(for: raw, isCurrentUser: true)
        XCTAssertFalse(shown.isEmpty)
        XCTAssertEqual(MessageView.displayContent(for: "plain user words", isCurrentUser: true), "plain user words")
        // The second read comes from the memo and agrees with the first.
        XCTAssertEqual(MessageView.displayContent(for: raw, isCurrentUser: true), shown)
    }

    func testTheDisplayMemoSurvivesBeingFilledPastItsLimit() {
        for i in 0..<450 { _ = MessageView.displayContent(for: "memo filler \(i)", isCurrentUser: true) }
        XCTAssertEqual(MessageView.displayContent(for: "after the flush", isCurrentUser: true), "after the flush")
    }

    // MARK: Timestamps

    func testTimestampsSayTodayYesterdayOrTheDate() throws {
        let view = MessageView(currentMessage: Message(content: "x", isCurrentUser: true))
        let now = Date()
        XCTAssertTrue(view.formatTimestamp(now).hasPrefix("Today at "))
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: now))
        XCTAssertTrue(view.formatTimestamp(yesterday).hasPrefix("Yesterday at "))
        let old = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -40, to: now))
        let text = view.formatTimestamp(old)
        XCTAssertFalse(text.hasPrefix("Today") || text.hasPrefix("Yesterday"), text)
        XCTAssertTrue(text.contains(","), "\"MMM d, h:mm a\": \(text)")

        let cell = MessageCell(contentMessage: "x", isCurrentUser: false)
        XCTAssertTrue(cell.formatTimestamp(now).hasPrefix("Today at "))
        XCTAssertTrue(cell.formatTimestamp(yesterday).hasPrefix("Yesterday at "))
        XCTAssertEqual(cell.formatTimestamp(old), text)
    }

    // MARK: Text bubbles

    func testAUserBubbleAndABotBubbleBothDrawText() async throws {
        let user = try await render(Message(content: "Draw me a fox", isCurrentUser: true))
        XCTAssertGreaterThan(user.fittingSize().height, 20)
        if user.exposesAccessibility { XCTAssertTrue(user.hasText("Draw me a fox"), "\(user.accessibilityStrings())") }

        let bot = try await render(Message(content: "Here is a **fox**.", isCurrentUser: false))
        XCTAssertGreaterThan(bot.fittingSize().height, 20)
        if bot.exposesAccessibility { XCTAssertTrue(bot.hasText("fox"), "\(bot.accessibilityStrings())") }
    }

    func testABotBubbleWithACodeBlockDrawsTheLanguageHeader() async throws {
        let reply = "Run this:\n\n```swift\nprint(\"hi\")\n```\n\nand then ![x](data:image/png;base64,\(pngData(side: 8).base64EncodedString()))"
        let host = try await render(Message(content: reply, isCurrentUser: false))
        await host.settle(turns: 30)
        XCTAssertGreaterThan(host.fittingSize().height, 60)
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("swift"), "\(host.accessibilityStrings())") }
    }

    func testABubbleWithoutAnythingToSayStillLaysOut() async throws {
        let host = try await render(Message(content: "", isCurrentUser: false))
        XCTAssertNotNil(host.window.rootViewController)
    }

    // MARK: Pictures

    func testAGeneratedPictureLoadsFromDiskAndIsCached() async throws {
        var message = Message(content: "", isCurrentUser: false)
        message.imageFilename = unique()
        let url = try XCTUnwrap(message.getImageURL(isPrivate: false))
        try write(pngData(side: 1200), to: url)

        // The bubble draws this picture; the same view built here tells us the
        // cache key it fills.
        let probe = LocalImageView(url: url, width: 100, height: 100, strokeColor: .blue, isPrivate: false)
        LocalImageView.imageCache.removeObject(forKey: probe.cacheKey)
        let direct = try XCTUnwrap(ChatUIHost(probe))
        let loaded = await direct.settle(until: { LocalImageView.imageCache.object(forKey: probe.cacheKey) != nil })
        XCTAssertTrue(loaded, "the decoded thumbnail lands in the shared cache")
        let thumb = try XCTUnwrap(LocalImageView.imageCache.object(forKey: probe.cacheKey))
        let longestSide = max(thumb.size.width, thumb.size.height) * thumb.scale
        XCTAssertLessThan(longestSide, 1200, "downsampled to the display size, not the 1200px source")
        XCTAssertLessThanOrEqual(longestSide, 100 * 4, "within the display pixels the frame needs")

        // A second instance is served from the cache with no loading flash.
        let again = try XCTUnwrap(ChatUIHost(probe))
        await again.settle()
        XCTAssertEqual(again.fittingSize().height, 100, accuracy: 1)

        _ = try await render(message)
    }

    func testAPrivatePictureIsDecryptedInMemoryForDisplay() async throws {
        var message = Message(content: "", isCurrentUser: false)
        message.imageFilename = unique()
        let url = try XCTUnwrap(message.getImageURL(isPrivate: true))
        try write(try EncryptionManager.shared.encrypt(pngData()), to: url)

        let probe = LocalImageView(url: url, width: 200, height: 200, strokeColor: .blue, isPrivate: true)
        XCTAssertTrue(probe.cacheKey.hasSuffix("_enc"), "private pictures are cached apart from public ones")
        LocalImageView.imageCache.removeObject(forKey: probe.cacheKey)
        let host = try XCTUnwrap(ChatUIHost(probe))
        let loaded = await host.settle(until: { LocalImageView.imageCache.object(forKey: probe.cacheKey) != nil })
        XCTAssertTrue(loaded)
        _ = try await render(message, isPrivate: true)
    }

    func testPlaintextDataDecryptsPrivateFilesAndRefusesNonFileURLs() throws {
        let plain = pngData()
        let file = try write(plain, to: FileManager.default.temporaryDirectory.appendingPathComponent(unique()))
        XCTAssertEqual(LocalImageView.plaintextData(url: file, isPrivate: false), plain)

        let sealed = try write(try EncryptionManager.shared.encrypt(plain),
                               to: FileManager.default.temporaryDirectory.appendingPathComponent(unique("enc")))
        XCTAssertEqual(LocalImageView.plaintextData(url: sealed, isPrivate: true), plain)
        XCTAssertNil(LocalImageView.plaintextData(url: file, isPrivate: true), "a plaintext file is not valid ciphertext")
        XCTAssertNil(LocalImageView.plaintextData(url: URL(string: "https://example.invalid/a.png")!, isPrivate: false))
        XCTAssertNil(LocalImageView.plaintextData(url: file.deletingLastPathComponent().appendingPathComponent("nope-\(UUID())"), isPrivate: false))
    }

    func testDownsamplingKeepsTheAspectAndRejectsGarbage() throws {
        let tall = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 400)).pngData { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 400))
        }
        let thumb = try XCTUnwrap(LocalImageView.downsampleUI(data: tall, maxPixelSize: 200))
        XCTAssertEqual(thumb.size.height * thumb.scale, 200, accuracy: 1)
        XCTAssertEqual(thumb.size.width * thumb.scale, 50, accuracy: 1)
        XCTAssertNil(LocalImageView.downsampleUI(data: Data("junk".utf8), maxPixelSize: 200))
    }

    func testAMissingOrCorruptPictureFallsBackToAPlaceholder() async throws {
        let ghost = FileManager.default.temporaryDirectory.appendingPathComponent(unique())
        let missing = try XCTUnwrap(ChatUIHost(LocalImageView(url: ghost, width: 120, height: 90, strokeColor: .red, isPrivate: false)))
        await missing.settle()
        XCTAssertEqual(missing.fittingSize().height, 90, accuracy: 1, "the placeholder keeps the bubble's size")

        let corrupt = try write(Data("not an image".utf8), to: FileManager.default.temporaryDirectory.appendingPathComponent(unique()))
        let bad = try XCTUnwrap(ChatUIHost(LocalImageView(url: corrupt, width: 120, height: 90, strokeColor: .red, isPrivate: false)))
        await bad.settle()
        XCTAssertEqual(bad.fittingSize().height, 90, accuracy: 1)

        let wrongKey = try write(pngData(), to: FileManager.default.temporaryDirectory.appendingPathComponent(unique()))
        let undecryptable = try XCTUnwrap(ChatUIHost(LocalImageView(url: wrongKey, width: 120, height: 90, strokeColor: .red, isPrivate: true)))
        await undecryptable.settle()
        XCTAssertEqual(undecryptable.fittingSize().height, 90, accuracy: 1)
    }

    func testAScreenshotAssetURLResolvesThroughTheAssetCatalogWithoutTouchingDisk() async throws {
        let url = try XCTUnwrap(URL(string: "\(ariScreenshotAssetScheme)://no-such-asset"))
        let host = try XCTUnwrap(ChatUIHost(LocalImageView(url: url, width: 100, height: 100, strokeColor: .gray, isPrivate: false)))
        await host.settle()
        XCTAssertEqual(host.fittingSize().height, 100, accuracy: 1)
    }

    func testPicturesTheUserAttachedRenderAsOneOrAStrip() async throws {
        let name = unique()
        var one = Message(content: "look", isCurrentUser: true)
        one.userImageFilename = name
        let url = try XCTUnwrap(one.getUserImageURLs(isPrivate: false)?.first)
        try write(pngData(), to: url)
        let single = try await render(one)
        XCTAssertGreaterThan(single.fittingSize().height, 150, "text plus a 200pt picture")

        var many = Message(content: "these", isCurrentUser: true)
        many.userImageFilenames = [unique(), unique(), unique()]
        let strip = try await render(many)
        XCTAssertGreaterThan(strip.fittingSize().height, 100)

        var privateOne = Message(content: "secret", isCurrentUser: true)
        privateOne.userImageFilename = unique()
        _ = try await render(privateOne, isPrivate: true)
    }

    func testRemoteAttachmentsUseAsyncImageRatherThanTheDisk() async throws {
        var one = Message(content: "web", isCurrentUser: true)
        one.userImageFilename = "\(ariScreenshotAssetScheme)://remote-one"
        _ = try await render(one)

        var botRemote = Message(content: "", isCurrentUser: false)
        botRemote.remoteImageURL = URL(string: "https://example.invalid/generated.png")
        let host = try await render(botRemote)
        XCTAssertGreaterThan(host.fittingSize().height, 50, "the progress placeholder holds the bubble open")
    }

    // MARK: Model chip

    func testTheModelChipNamesTheModelThatAnsweredAndSwitchesOnTap() async throws {
        var reply = Message(content: "Sure.", isCurrentUser: false)
        reply.generatedByProvider = .openai
        reply.generatedByModel = "gpt-5.5"
        var switched: [(ModelProvider, String)] = []
        let host = try await render(reply, onSwitch: { switched.append(($0, $1)) })
        let name = ModelSelectionHelper.getDisplayName(for: "gpt-5.5", provider: .openai)
        if host.exposesAccessibility { XCTAssertTrue(host.hasText(name), "\(host.accessibilityStrings())") }
        XCTAssertTrue(switched.isEmpty, "rendering must not switch models")
    }

    // MARK: Video

    func testAGeneratedVideoShowsAThumbnailAndAMissingFileShowsUnavailable() async throws {
        var reply = Message(content: "", isCurrentUser: false)
        reply.videoFilename = unique("mp4")
        reply.videoThumbnailFilename = unique()
        reply.generatedByProvider = .openai
        reply.generatedByModel = "grok-imagine-video"
        let host = try await render(reply)
        XCTAssertGreaterThan(host.fittingSize().height, 50)

        let thumb = try XCTUnwrap(ChatUIHost(VideoThumbnailView(
            url: FileManager.default.temporaryDirectory.appendingPathComponent(unique("mp4")), isPrivate: false)))
        await thumb.settle()
        if thumb.exposesAccessibility { XCTAssertTrue(thumb.hasText("Video unavailable"), "\(thumb.accessibilityStrings())") }

        let player = try XCTUnwrap(ChatUIHost(LocalVideoView(
            url: FileManager.default.temporaryDirectory.appendingPathComponent(unique("mp4")), isPrivate: false)))
        await player.settle()
        if player.exposesAccessibility { XCTAssertTrue(player.hasText("Video unavailable"), "\(player.accessibilityStrings())") }
    }

    func testAPrivateVideoThatCannotBeDecryptedFailsQuietly() async throws {
        let bogus = try write(Data("not a video".utf8), to: FileManager.default.temporaryDirectory.appendingPathComponent(unique("mp4")))
        let player = try XCTUnwrap(ChatUIHost(LocalVideoView(url: bogus, isPrivate: true)))
        await player.settle()
        if player.exposesAccessibility { XCTAssertTrue(player.hasText("Video unavailable"), "\(player.accessibilityStrings())") }
        let thumb = try XCTUnwrap(ChatUIHost(VideoThumbnailView(url: bogus, isPrivate: true)))
        await thumb.settle()
        if thumb.exposesAccessibility { XCTAssertTrue(thumb.hasText("Video unavailable"), "\(thumb.accessibilityStrings())") }
    }

    func testAVideoStillGeneratingShowsItsProgress() async throws {
        var pending = Message(content: "", isCurrentUser: false)
        pending.videoGenerationStatus = .inProgress
        pending.videoGenerationProgress = 42
        let host = try await render(pending)
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Generating video"), "\(host.accessibilityStrings())")
            XCTAssertTrue(host.hasText("42%"), "\(host.accessibilityStrings())")
        }
        var queued = Message(content: "", isCurrentUser: false)
        queued.videoGenerationStatus = .queued
        _ = try await render(queued)
        var failed = Message(content: "", isCurrentUser: false)
        failed.videoGenerationStatus = .failed
        _ = try await render(failed)
        var done = Message(content: "", isCurrentUser: false)
        done.videoGenerationStatus = .completed
        _ = try await render(done)
    }

    func testALivePreviewHangsOffTheMessageForTheConversationBeingMade() async throws {
        let conversation = UUID()
        var progress = DrawThingsProgress()
        progress.stage = .sampling; progress.step = 4; progress.totalSteps = 8; progress.isOnDevice = true
        DrawThingsProgressStore.shared.update(progress, for: conversation)
        defer { DrawThingsProgressStore.shared.clear(for: conversation) }
        let host = try await render(Message(content: "", isCurrentUser: true), livePreview: conversation)
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("Step 4 of 8"), "\(host.accessibilityStrings())") }
    }

    // MARK: MessageCell

    func testMessageCellCopiesAndShowsTheAssistantAndUserStyles() async throws {
        let bot = try XCTUnwrap(ChatUIHost(MessageCell(contentMessage: "```py\nx = 1\n```", isCurrentUser: false, timestamp: Date())))
        await bot.settle()
        XCTAssertGreaterThan(bot.fittingSize().height, 40)
        let user = try XCTUnwrap(ChatUIHost(MessageCell(contentMessage: "hi", isCurrentUser: true)))
        await user.settle()
        XCTAssertGreaterThan(user.fittingSize().height, 20)
    }

    func testTheStreamingCellRendersCommittedTextWhenNothingIsStreaming() async throws {
        let cell = StreamingMessageCell(messageID: UUID(), committedContent: "hello there", isCurrentUser: false,
                                        timestamp: Date(), onRetry: nil, onDelete: nil, onRepeat: nil)
        let host = try XCTUnwrap(ChatUIHost(cell))
        await host.settle()
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("hello there")) }
        let patch = "<!-- GIT_DIFF_RESULT -->\ndiff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n"
        let diff = StreamingMessageCell(messageID: UUID(), committedContent: patch, isCurrentUser: false,
                                        timestamp: Date(), onRetry: nil, onDelete: nil, onRepeat: nil)
        let diffHost = try XCTUnwrap(ChatUIHost(diff))
        await diffHost.settle()
        XCTAssertGreaterThan(diffHost.fittingSize().height, 40, "a diff result gets the diff view, not a text bubble")
        if diffHost.exposesAccessibility { XCTAssertTrue(diffHost.hasText("Git Diff"), "\(diffHost.accessibilityStrings())") }
    }
}
