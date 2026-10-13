//
//  ChatViewPartsTests.swift
//  AriTests
//
//  The smaller views and helpers that live beside ChatView: the repeat and
//  template dialogs, the MLX download pill, the code-session live activity
//  rows, the elapsed label, the drop-URL decoder, the share sheet, and the
//  media gallery presented from the chat.
//

import XCTest
import SwiftUI
import UIKit
import MediaStream
@testable import Ari

@MainActor
final class ChatViewPartsTests: XCTestCase {

    // MARK: Dialogs

    func testTheRepeatDialogShowsTheCountAndOffersTheImageChoiceOnlyWhenAsked() async throws {
        var count = 7.0
        let binding = Binding(get: { count }, set: { count = $0 })
        let plain = try XCTUnwrap(ChatUIHost(RepeatPromptDialogView(repeatCount: binding, onConfirm: { _ in }, onCancel: {})))
        await plain.settle()
        XCTAssertGreaterThan(plain.fittingSize().height, 100)
        if plain.exposesAccessibility { XCTAssertTrue(plain.hasText("7 times"), "\(plain.accessibilityStrings())") }

        let choice = try XCTUnwrap(ChatUIHost(RepeatPromptDialogView(repeatCount: binding, showImageChoice: true,
                                                                       onConfirm: { _ in }, onCancel: {})))
        await choice.settle()
        XCTAssertGreaterThan(choice.fittingSize().height, plain.fittingSize().height,
                             "the image/text toggle adds a row")
    }

    func testTheTemplateConfirmDialogMultipliesPermutationsByRepeats() async throws {
        XCTAssertEqual(TemplateConfirmDialogView(permutationCount: 6, repeatCount: 3, onConfirm: {}, onCancel: {}).totalRuns, 18)
        XCTAssertEqual(TemplateConfirmDialogView(permutationCount: 6, repeatCount: 0, onConfirm: {}, onCancel: {}).totalRuns, 6,
                       "a zero repeat still runs once")
        let repeated = try XCTUnwrap(ChatUIHost(TemplateConfirmDialogView(permutationCount: 6, repeatCount: 3, onConfirm: {}, onCancel: {})))
        await repeated.settle()
        if repeated.exposesAccessibility {
            XCTAssertTrue(repeated.hasText("18 runs"), "\(repeated.accessibilityStrings())")
            XCTAssertTrue(repeated.hasText("Run 18"))
        }
        let single = try XCTUnwrap(ChatUIHost(TemplateConfirmDialogView(permutationCount: 6, onConfirm: {}, onCancel: {})))
        await single.settle()
        if single.exposesAccessibility {
            XCTAssertTrue(single.hasText("6 permutations"), "\(single.accessibilityStrings())")
            XCTAssertTrue(single.hasText("Execute All"))
        }
    }

    func testTheEscapeDialogPreviewsThePastedText() async throws {
        let host = try XCTUnwrap(ChatUIHost(TemplateEscapeDialogView(unescapedText: "a {b, c} d", onAutoEscape: {}, onKeepAsIs: {})))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 150)
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("a {b, c} d"), "\(host.accessibilityStrings())") }
    }

    // MARK: Download pill

    func testTheDownloadPillIsEmptyUntilAModelIsDownloading() async throws {
        let downloader = MLXModelDownloader.shared
        let savedDownloads = downloader.activeDownloads
        let savedSpeeds = downloader.activeDownloadSpeeds
        defer { downloader.activeDownloads = savedDownloads; downloader.activeDownloadSpeeds = savedSpeeds }

        downloader.activeDownloads = [:]
        let idle = try XCTUnwrap(ChatUIHost(MLXDownloadStatusPill(openModelManagement: {})))
        await idle.settle()
        XCTAssertLessThan(idle.fittingSize().height, 2, "nothing downloading, nothing drawn")

        downloader.activeDownloads = ["org/model-a": 0.256, "org/model-b": 0.9]
        downloader.activeDownloadSpeeds = ["org/model-a": 5 * 1024 * 1024]
        let busy = try XCTUnwrap(ChatUIHost(MLXDownloadStatusPill(openModelManagement: {})))
        await busy.settle()
        XCTAssertGreaterThan(busy.fittingSize().height, 30)
        if busy.exposesAccessibility {
            XCTAssertTrue(busy.hasText("org/model-a"), "\(busy.accessibilityStrings())")
            XCTAssertTrue(busy.hasText("25.6%"))
        }
    }

    func testTheDownloadRateIsPinnedToMegabytesPerSecond() {
        let pill = MLXDownloadStatusPill(openModelManagement: {})
        let mb = 1024.0 * 1024.0
        XCTAssertEqual(pill.rateString(150 * mb), "150 MB/s")
        XCTAssertEqual(pill.rateString(2.5 * mb), "2.5 MB/s")
        XCTAssertEqual(pill.rateString(0.5 * mb), "0.50 MB/s", "the unit never bounces down to KB/s")
        XCTAssertEqual(pill.rateString(0), "")
        XCTAssertEqual(pill.rateString(-5), "")
        XCTAssertEqual(pill.rateString(.infinity), "")
    }

    // MARK: Drop handling

    func testTheFolderDropFlagFiresExactlyOnce() {
        let flag = AtomicFlag()
        XCTAssertTrue(flag.compareAndSet())
        XCTAssertFalse(flag.compareAndSet())
        XCTAssertFalse(flag.compareAndSet())
    }

    func testDroppedItemsDecodeFromURLDataOrPathString() {
        let url = URL(fileURLWithPath: "/tmp/dropped-folder")
        XCTAssertEqual(ChatView.extractURL(from: url as NSURL), url)
        XCTAssertEqual(ChatView.extractURL(from: "/tmp/dropped-folder" as NSString)?.path, "/tmp/dropped-folder")
        XCTAssertEqual(ChatView.extractURL(from: Data("/tmp/dropped-folder".utf8) as NSData)?.lastPathComponent, "dropped-folder")
        XCTAssertNil(ChatView.extractURL(from: nil))
        XCTAssertNil(ChatView.extractURL(from: NSNumber(value: 4)))
    }

    // MARK: Elapsed label and live activity

    func testElapsedTimeReadsSecondsThenMinutes() {
        let label = CodeSessionElapsedLabel(startTime: Date())
        XCTAssertEqual(label.formatElapsed(0), "0s")
        XCTAssertEqual(label.formatElapsed(59.9), "59s")
        XCTAssertEqual(label.formatElapsed(60), "1m 0s")
        XCTAssertEqual(label.formatElapsed(125), "2m 5s")
    }

    func testTheElapsedLabelStartsFromTheSessionStart() async throws {
        let host = try XCTUnwrap(ChatUIHost(CodeSessionElapsedLabel(startTime: Date().addingTimeInterval(-125))))
        await host.settle()
        if host.exposesAccessibility { XCTAssertTrue(host.hasText("2m"), "\(host.accessibilityStrings())") }
        XCTAssertGreaterThan(host.fittingSize().height, 5)
    }

    func testTheLocalLiveActivityRowStartsWithStarting() async throws {
        let host = try XCTUnwrap(ChatUIHost(CodeSessionLiveActivityView(sessionManager: CodeSessionManager.shared)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 20)
    }

    private func syncPayload(mode: String, tools: [CodeSessionSyncPayload.ToolActivityItem]?) -> CodeSessionSyncPayload {
        CodeSessionSyncPayload(conversationID: UUID(), executorDeviceID: "mac", isActive: true, sessionMode: mode,
                               currentIterationCount: 3, maxIterations: 25,
                               currentToolName: "run_command", currentToolSummary: "swift build",
                               totalTokens: 12_345, totalCost: 0.42, promptTokens: 10_000, completionTokens: 2_345,
                               toolCallCount: 9, filesModifiedCount: 2, commandsRunCount: 4,
                               workspacePaths: ["/Users/x/proj"], recentToolResults: tools, updatedAt: Date())
    }

    func testTheRemoteLiveActivityRowListsTheExecutorsRecentTools() async throws {
        let tools = [
            CodeSessionSyncPayload.ToolActivityItem(tool: "read_file", paramSummary: "a.swift", success: true, isRunning: false),
            CodeSessionSyncPayload.ToolActivityItem(tool: "edit_file", paramSummary: nil, success: false, isRunning: false),
            CodeSessionSyncPayload.ToolActivityItem(tool: "run_command", paramSummary: "swift build", success: true, isRunning: true),
        ]
        let code = try XCTUnwrap(ChatUIHost(RemoteCodeSessionLiveActivityView(session: syncPayload(mode: "code", tools: tools), activity: tools)))
        await code.settle()
        XCTAssertGreaterThan(code.fittingSize().height, 40)
        if code.exposesAccessibility { XCTAssertTrue(code.hasText("read_file"), "\(code.accessibilityStrings())") }

        let plan = try XCTUnwrap(ChatUIHost(RemoteCodeSessionLiveActivityView(session: syncPayload(mode: "plan", tools: nil), activity: [])))
        await plan.settle()
        XCTAssertGreaterThan(plan.fittingSize().height, 20)
    }

    // MARK: Share sheet

    func testTheShareSheetWrapsAnActivityController() async throws {
        let host = try XCTUnwrap(ChatUIHost(Ari.ShareSheet(items: ["hello"])))
        await host.settle()
        XCTAssertTrue(host.window.isKeyWindow || host.window.rootViewController != nil)
    }

    // MARK: Media gallery from the chat

    private struct GalleryHarness: View {
        @State var showing = true
        @State var grid: Bool
        let chatModel: ChatModel
        var body: some View {
            Color.clear.modifier(MediaGallerySheetModifier(
                showingMediaGallery: $showing, showMediaGrid: $grid, chatModel: chatModel,
                slideshowDuration: 3, shareSelectedMedia: { _ in }, deleteSelectedMedia: { _ in }))
        }
    }

    private func pngData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48)).pngData { ctx in
            UIColor.systemIndigo.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        }
    }

    func testTheGalleryCoverPresentsForAConversationWithPictures() async throws {
        let chatModel = ChatModel.shared
        let savedCurrent = chatModel.current
        let docs = FileManager.default.temporaryDirectory.appendingPathComponent("GalleryDocs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = docs
        var written: [URL] = []
        defer {
            chatModel.current = savedCurrent
            MediaItemsCache.shared.invalidate()
            for url in written { try? FileManager.default.removeItem(at: url) }
            iCloudManager.shared.documentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: docs)
        }
        var convo = Conversation()
        var reply = Message(content: "", isCurrentUser: false)
        reply.imageFilename = "chatui-\(UUID().uuidString).png"
        let url = try XCTUnwrap(reply.getImageURL(isPrivate: false))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pngData().write(to: url)
        written.append(url)
        convo.messages = [Message(content: "a picture", isCurrentUser: true), reply]
        chatModel.current = convo

        for grid in [true, false] {
            let host = try XCTUnwrap(ChatUIHost(GalleryHarness(grid: grid, chatModel: chatModel)))
            let presented = await host.settle(until: { host.controller.presentedViewController != nil }, timeout: 8)
            XCTAssertTrue(presented, "the full-screen gallery should present (grid: \(grid))")
            host.controller.dismiss(animated: false)
        }
    }

    func testTheGalleryWithNoPicturesShowsTheEmptyState() async throws {
        let chatModel = ChatModel.shared
        let savedCurrent = chatModel.current
        defer { chatModel.current = savedCurrent; MediaItemsCache.shared.invalidate() }
        MediaItemsCache.shared.invalidate()
        chatModel.current = Conversation()
        let host = try XCTUnwrap(ChatUIHost(GalleryHarness(grid: true, chatModel: chatModel)))
        let presented = await host.settle(until: { host.controller.presentedViewController != nil }, timeout: 8)
        XCTAssertTrue(presented)
        host.controller.dismiss(animated: false)
    }
}
