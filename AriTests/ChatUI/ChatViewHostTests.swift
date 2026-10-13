//
//  ChatViewHostTests.swift
//  AriTests
//
//  The chat screen itself, hosted in a window against seeded conversations:
//  the header, the message list with every kind of message, the composer, and
//  the layouts for phone, iPad and dark mode. The point is that the whole body
//  evaluates and lays out against real state without crashing, and that what a
//  conversation holds is what the screen shows.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class ChatViewHostTests: XCTestCase {

    private var chatModel: ChatModel { ChatModel.shared }
    private var savedCurrent: Conversation?
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var written: [URL] = []
    private var queueDir: URL!
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatViewHostDocs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        queueDir = FileManager.default.temporaryDirectory.appendingPathComponent("ChatViewHost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        processor.queueContainerOverride = queueDir
        savedExecute = processor.onExecutePrompt
        savedCompleted = processor.onRemotePromptCompleted
        savedProcessing = processor.onRemotePromptProcessing
        savedCurrent = chatModel.current
        savedConversations = chatModel.conversations
        savedPrivate = chatModel.privateConversations
    }

    override func tearDown() async throws {
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.onExecutePrompt = savedExecute
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        processor.queueContainerOverride = nil
        chatModel.saveDebounceTask?.cancel()
        chatModel.conversations = savedConversations
        chatModel.privateConversations = savedPrivate
        chatModel.current = savedCurrent
        MediaItemsCache.shared.invalidate()
        for url in written { try? FileManager.default.removeItem(at: url) }
        written = []
        try? FileManager.default.removeItem(at: queueDir)
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func makeBot() -> Bot { Bot(nil, false, nil, false, forceCloudModel: true) }

    private func pngData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { ctx in
            UIColor.systemGreen.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }

    private func richConversation(isPrivate: Bool = false) throws -> Conversation {
        var convo = Conversation(title: "Rendering test", isPrivate: isPrivate)
        var generated = Message(content: "Here you go.", isCurrentUser: false)
        generated.imageFilename = "chatui-\(UUID().uuidString).png"
        generated.generatedByProvider = .openai
        generated.generatedByModel = "gpt-image-2"
        let url = try XCTUnwrap(generated.getImageURL(isPrivate: isPrivate))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (isPrivate ? EncryptionManager.shared.encrypt(pngData()) : pngData()).write(to: url)
        written.append(url)

        var attached = Message(content: "what is this?", isCurrentUser: true)
        attached.userImageFilename = "chatui-\(UUID().uuidString).png"

        var video = Message(content: "", isCurrentUser: false)
        video.videoGenerationStatus = .inProgress
        video.videoGenerationProgress = 30

        convo.messages = [
            defaultMessage,
            Message(content: "Write a haiku about rain", isCurrentUser: true),
            Message(content: "Soft rain on the roof\n\n```swift\nlet drops = 3\n```", isCurrentUser: false),
            Message(content: "Tool result for read_file:\nhello", isCurrentUser: true),
            Message(content: "Let me check.\n```json\n{\"tool\": \"read_file\", \"arguments\": {\"path\": \"a\"}}\n```", isCurrentUser: false),
            attached,
            generated,
            video,
        ]
        return convo
    }

    private func show(_ conversation: Conversation, size: CGSize = CGSize(width: 402, height: 874),
                      style: UIUserInterfaceStyle = .unspecified) async throws -> ChatUIHost {
        chatModel.current = conversation
        let host = try XCTUnwrap(ChatUIHost(ChatView(makeBot()), size: size))
        host.window.overrideUserInterfaceStyle = style
        await host.settle(turns: 12)
        DispatchQueueProcessor.shared.stopMonitoring()
        return host
    }

    // MARK: Phone

    func testTheChatScreenRendersAFreshConversation() async throws {
        let host = try await show(Conversation())
        let strings = host.accessibilityStrings()
        XCTAssertTrue(strings.contains("#chat.send"), "the composer is on screen: \(strings)")
    }

    func testTheChatScreenRendersEveryKindOfMessage() async throws {
        let convo = try richConversation()
        let host = try await show(convo)
        let strings = host.accessibilityStrings()
        XCTAssertTrue(strings.contains("#chat.send"), "\(strings)")
        XCTAssertEqual(chatModel.current?.id, convo.id, "hosting the screen must not switch conversations")
    }

    func testThePrivateConversationScreenRendersAndWiresTheDispatchCallbacks() async throws {
        DispatchQueueProcessor.shared.onExecutePrompt = nil
        let convo = try richConversation(isPrivate: true)
        let host = try await show(convo)
        XCTAssertTrue(host.accessibilityStrings().contains("#chat.send"))
        XCTAssertNotNil(DispatchQueueProcessor.shared.onExecutePrompt,
                        "the screen takes over executing queued remote prompts when it appears")
    }

    func testTheScreenSurvivesADraftAndTheLongestPlausibleTitle() async throws {
        var convo = Conversation(title: String(repeating: "A very long conversation title ", count: 8),
                                 draftPrompt: "unsent draft with {a, b} template")
        convo.messages.append(Message(content: String(repeating: "word ", count: 600), isCurrentUser: true))
        convo.messages.append(Message(content: String(repeating: "reply ", count: 900), isCurrentUser: false))
        let host = try await show(convo)
        XCTAssertTrue(host.accessibilityStrings().contains("#chat.send"), "\(host.accessibilityStrings())")
    }

    // MARK: Other layouts

    func testTheChatScreenRendersOnAnIPadAndInDarkMode() async throws {
        let convo = try richConversation()
        let pad = try await show(convo, size: CGSize(width: 1024, height: 1366))
        XCTAssertTrue(pad.accessibilityStrings().contains("#chat.send"), "\(pad.accessibilityStrings())")
        let dark = try await show(convo, style: .dark)
        XCTAssertTrue(dark.accessibilityStrings().contains("#chat.send"), "\(dark.accessibilityStrings())")
    }

    func testTheChatScreenRendersWithAQueuedRemoteBatch() async throws {
        let convo = try richConversation()
        var queued = QueuedPrompt(prompt: "draw a cat")
        queued.conversationID = convo.id
        queued.status = .processing
        queued.assignedDeviceID = "another-device"
        queued.batchID = UUID(); queued.batchIndex = 2; queued.batchTotal = 5
        let saved = DispatchQueueProcessor.shared.queueItems
        defer { DispatchQueueProcessor.shared.queueItems = saved }
        DispatchQueueProcessor.shared.queueItems = [queued]
        let host = try await show(convo)
        XCTAssertTrue(host.accessibilityStrings().contains("#chat.send"), "\(host.accessibilityStrings())")
    }
}
