//
//  ChatViewDispatchFlowTests.swift
//  AriTests
//
//  The chat screen's real work, driven the way a remote device drives it: the
//  hosted screen installs `onExecutePrompt` on the dispatch processor, and
//  these tests call it with a queued prompt exactly as the processor would.
//  That runs executeRemotePrompt -> executeQuery -> the bot -> the provider
//  (answered by ProviderStub) -> the reply written into the conversation, with
//  no MLX and no network.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class ChatViewDispatchFlowTests: XCTestCase {

    private static let defaultsKeys = [
        "UseSelectedModel", "SelectedCloudProvider", "SelectedOpenAIModel", "AutoSelectOpenAI",
        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "Ari.SessionMemory.enabled", "AppStoreRating_LastReviewRequestDate", "TTS",
        "Grok_Prefer_SuperGrok_OAuth", "Grok_SuperGrok_Only_No_API_Key",
    ]
    private static let keychainKeys = [KeychainManager.openAIAPIKey, KeychainManager.grokAPIKey, KeychainManager.geminiAPIKey]

    private var chatModel: ChatModel { ChatModel.shared }
    private var defaults: SavedDefaults!
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var savedQueue: [QueuedPrompt] = []
    private var savedKeys: [String: String] = [:]
    private var host: ChatUIHost?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        defaults = SavedDefaults(Self.defaultsKeys)
        UserDefaults.standard.set(Date(), forKey: "AppStoreRating_LastReviewRequestDate")
        UserDefaults.standard.set(false, forKey: "Ari.SessionMemory.enabled")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatDispatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root

        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.queueContainerOverride = root
        savedQueue = processor.queueItems
        processor.queueItems = []
        savedExecute = processor.onExecutePrompt
        savedCompleted = processor.onRemotePromptCompleted
        savedProcessing = processor.onRemotePromptProcessing

        savedConversations = chatModel.conversations
        savedPrivate = chatModel.privateConversations
        savedCurrent = chatModel.current

        for key in Self.keychainKeys {
            if let value = KeychainManager.shared.getString(forKey: key) { savedKeys[key] = value }
            KeychainManager.shared.setString("test-key", forKey: key)
        }
        UserDefaults.standard.set(false, forKey: "Grok_Prefer_SuperGrok_OAuth")
        ProviderStub.install()
        ProviderStub.requiredBodyMarker = "zqchat"
    }

    override func tearDown() async throws {
        host = nil
        ProviderStub.uninstall()
        for key in Self.keychainKeys {
            if let value = savedKeys[key] { KeychainManager.shared.setString(value, forKey: key) }
            else { KeychainManager.shared.delete(forKey: key) }
        }
        savedKeys = [:]
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.onExecutePrompt = savedExecute
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        processor.queueItems = savedQueue
        processor.queueContainerOverride = nil
        chatModel.saveDebounceTask?.cancel()
        chatModel.conversations = savedConversations
        chatModel.privateConversations = savedPrivate
        chatModel.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        defaults.restore()
        try await super.tearDown()
    }

    // MARK: Helpers

    private func openAIStream(_ text: String) -> ProviderStub.Reply {
        .text("data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\ndata: [DONE]\n\n")
    }

    /// A screen showing a fresh conversation, wired as the executor.
    private func hostedConversation(private isPrivate: Bool = false, provider: ModelProvider = .openai,
                                    model: String = "gpt-5.5") async throws -> Conversation {
        var convo = Conversation(title: "Dispatch target", selectedProvider: provider, selectedModel: model, isPrivate: isPrivate)
        convo.messages = [defaultMessage]
        if isPrivate { chatModel.privateConversations = [convo] } else { chatModel.conversations = [convo] }
        chatModel.current = convo
        let bot = Bot(nil, false, nil, false, forceCloudModel: true)
        host = try XCTUnwrap(ChatUIHost(ChatView(bot)))
        await host?.settle(turns: 8)
        DispatchQueueProcessor.shared.stopMonitoring()
        return convo
    }

    private func queued(_ text: String, in convo: Conversation, provider: ModelProvider = .openai,
                        model: String = "gpt-5.5") -> QueuedPrompt {
        var p = QueuedPrompt(prompt: text)
        p.status = .processing
        p.conversationID = convo.id
        p.isPrivateConversation = convo.isPrivate
        p.selectedProvider = provider.rawValue
        p.selectedModel = model
        p.assignedDeviceID = DeviceIdentification.deviceID
        p.startedAt = Date()
        return p
    }

    /// The conversation turn itself. Housekeeping calls (a title for a new
    /// chat) go to the same endpoint afterwards, so `last` is not the turn.
    private func chatRequests() -> [ProviderStub.Recorded] {
        ProviderStub.recorded.filter { $0.url.hasSuffix("/chat/completions") }
    }

    private func conversation(_ id: UUID) -> Conversation? {
        chatModel.conversations.first { $0.id == id } ?? chatModel.privateConversations.first { $0.id == id }
    }

    // MARK: Text

    func testADispatchedPromptIsAnsweredAndWrittenIntoTheConversation() async throws {
        let convo = try await hostedConversation()
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt, "the screen installs itself as executor")
        ProviderStub.enqueue(openAIStream("pong from the stub"))

        let prompt = queued("ping zqchat", in: convo)
        DispatchQueueProcessor.shared.queueItems = [prompt]
        let reply = await execute(prompt, convo.id)

        XCTAssertEqual(reply, "pong from the stub")
        let stored = try XCTUnwrap(conversation(convo.id))
        XCTAssertTrue(stored.messages.contains { $0.isCurrentUser && $0.content.contains("ping zqchat") })
        XCTAssertEqual(stored.messages.last(where: { !$0.isCurrentUser })?.content, "pong from the stub")
        let chat = try XCTUnwrap(chatRequests().first, "a chat-completions request went to OpenAI")
        XCTAssertEqual(chat.url, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(chat.header("Authorization"), "Bearer test-key")
    }

    func testTheSendersModelChoiceIsAppliedToTheConversation() async throws {
        let convo = try await hostedConversation(model: "gpt-5.5")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(openAIStream("ok"))
        var prompt = queued("which model zqchat", in: convo, model: "gpt-5.4")
        prompt.selectedModel = "gpt-5.4"
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)
        XCTAssertEqual(conversation(convo.id)?.selectedModel, "gpt-5.4")
        XCTAssertEqual(chatRequests().first?.json?["model"] as? String, "gpt-5.4",
                       "the executor uses the model the sender picked, not its own setting")
    }

    func testAProviderFailureBecomesAReadableReplyNotASilentDrop() async throws {
        let convo = try await hostedConversation()
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(.json(["error": ["message": "Incorrect API key provided"]], status: 401))
        let prompt = queued("fail zqchat", in: convo)
        DispatchQueueProcessor.shared.queueItems = [prompt]
        let reply = await execute(prompt, convo.id)
        let text = try XCTUnwrap(reply)
        XCTAssertFalse(text.isEmpty)
        let stored = try XCTUnwrap(conversation(convo.id))
        XCTAssertEqual(stored.messages.last(where: { !$0.isCurrentUser })?.content, text,
                       "the sender is told what happened")
    }

    func testAPrivateConversationIsAnsweredInThePrivateSection() async throws {
        let convo = try await hostedConversation(private: true)
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(openAIStream("quiet answer"))
        let prompt = queued("secret zqchat", in: convo)
        DispatchQueueProcessor.shared.queueItems = [prompt]
        let reply = await execute(prompt, convo.id)
        XCTAssertEqual(reply, "quiet answer")
        XCTAssertNotNil(chatModel.privateConversations.first { $0.id == convo.id }?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertFalse(chatModel.conversations.contains { $0.id == convo.id }, "a private chat never leaks into the regular list")
    }

    // MARK: Video

    func testASoraModelPromptRunsAVideoJobToCompletionAndSavesTheClip() async throws {
        ProviderStub.requiredBodyMarker = nil   // the poll and download calls are GETs with no body
        ProviderStub.chunkSize = 4096
        ProviderStub.route("api.openai.com/v1/videos") { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("variant=video") { return .data(Data("MP4DATA".utf8)) }
            if url.contains("variant=thumbnail") { return .text("", status: 404) }
            return .json(["id": "video_123", "object": "video", "created_at": 1, "model": "sora-2",
                          "status": request.httpMethod == "POST" ? "queued" : "completed", "progress": 100])
        }
        let convo = try await hostedConversation(model: "sora-2")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        var prompt = queued("a wave breaking zqchat", in: convo, model: "sora-2")
        prompt.selectedModel = "sora-2"
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)

        let reply = try XCTUnwrap(conversation(convo.id)?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertNotNil(reply.videoFilename, "the finished clip is saved and referenced by filename")
        if let url = reply.getVideoURL(isPrivate: false) {
            XCTAssertEqual(try? Data(contentsOf: url), Data("MP4DATA".utf8))
        }
        XCTAssertTrue(ProviderStub.recorded.contains { $0.request.httpMethod == "POST" && $0.url.hasSuffix("/v1/videos") })
    }

    func testASoraJobThatFailsLeavesAReadableMessageNotAStuckSpinner() async throws {
        ProviderStub.requiredBodyMarker = nil
        ProviderStub.route("api.openai.com/v1/videos") { request, _ in
            if request.httpMethod == "POST" {
                return .json(["id": "video_9", "object": "video", "created_at": 1, "status": "queued", "model": "sora-2"])
            }
            return .json(["id": "video_9", "object": "video", "created_at": 1, "status": "failed", "model": "sora-2",
                          "error": ["message": "content policy"]])
        }
        let convo = try await hostedConversation(model: "sora-2")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        var prompt = queued("a storm zqchat", in: convo, model: "sora-2")
        prompt.selectedModel = "sora-2"
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)

        let reply = try XCTUnwrap(conversation(convo.id)?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertNil(reply.videoFilename)
        XCTAssertNotEqual(reply.videoGenerationStatus, .inProgress, "a failed job must not be left spinning")
        XCTAssertFalse(reply.content.isEmpty)
    }

    func testAGrokVideoPromptRunsTheJobAndSavesTheClip() async throws {
        ProviderStub.requiredBodyMarker = nil
        ProviderStub.chunkSize = 4096
        ProviderStub.route("x.ai") { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("vidgen.x.ai") { return .data(Data("GROKCLIP".utf8)) }
            if request.httpMethod == "POST" { return .json(["request_id": "req_1"]) }
            return .json(["video": ["url": "https://vidgen.x.ai/out.mp4", "duration": 5, "aspect_ratio": "16:9", "resolution": "720p"]])
        }
        let convo = try await hostedConversation(provider: .grok, model: "grok-imagine-video")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        let prompt = queued("a kite zqchat", in: convo, provider: .grok, model: "grok-imagine-video")
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)

        let reply = try XCTUnwrap(conversation(convo.id)?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertNotNil(reply.videoFilename)
        XCTAssertEqual(reply.generatedByProvider, .grok)
        XCTAssertEqual(reply.videoGenerationStatus, .completed)
        if let url = reply.getVideoURL(isPrivate: false) {
            XCTAssertEqual(try? Data(contentsOf: url), Data("GROKCLIP".utf8))
        }
    }

    func testAGeminiVeoPromptRunsTheOperationAndSavesTheClip() async throws {
        ProviderStub.requiredBodyMarker = nil
        ProviderStub.chunkSize = 4096
        ProviderStub.route("generativelanguage.googleapis.com") { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.contains("alt=media") { return .data(Data("VEOCLIP".utf8)) }
            if request.httpMethod == "POST" { return .json(["name": "operations/abc"]) }
            return .json(["name": "operations/abc", "done": true, "response": ["generateVideoResponse": ["generatedSamples": [
                ["video": ["uri": "https://generativelanguage.googleapis.com/v1beta/files/xyz:download?alt=media"]],
            ]]]])
        }
        let model = "veo-3.1-fast-generate-preview"
        let convo = try await hostedConversation(provider: .gemini, model: model)
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        let prompt = queued("sunrise zqchat", in: convo, provider: .gemini, model: model)
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)

        let reply = try XCTUnwrap(conversation(convo.id)?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertNotNil(reply.videoFilename)
        XCTAssertEqual(reply.generatedByProvider, .gemini)
        if let url = reply.getVideoURL(isPrivate: false) {
            XCTAssertEqual(try? Data(contentsOf: url), Data("VEOCLIP".utf8))
        }
    }

    // MARK: Pictures

    private func pngData() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).pngData { ctx in
            UIColor.systemOrange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
    }

    func testAnImageModelPromptMakesAPictureAndAttachesItToTheReply() async throws {
        let convo = try await hostedConversation(model: "gpt-image-2")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(.json(["data": [["b64_json": pngData().base64EncodedString()]]]))
        var prompt = queued("a red fox zqchat", in: convo, model: "gpt-image-2")
        prompt.selectedModel = "gpt-image-2"
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)

        XCTAssertTrue(ProviderStub.recorded.contains { $0.url.hasSuffix("/images/generations") },
                      "the picture is asked for: \(ProviderStub.recorded.map(\.url))")
        XCTAssertFalse(chatRequests().contains { ($0.json?["model"] as? String) == "gpt-5.5" && $0.text.contains("red fox") },
                       "the executor must not answer a picture request in words")
        let reply = try XCTUnwrap(conversation(convo.id)?.messages.last(where: { !$0.isCurrentUser }))
        XCTAssertNotNil(reply.imageFilename, "the generated picture is saved and referenced by filename")
        if let url = reply.getImageURL(isPrivate: false) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testWordingAloneNeverMakesADispatchedChatPromptAPicture() async throws {
        let convo = try await hostedConversation(model: "gpt-5.5")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(openAIStream("a fox is a small canid"))
        let prompt = queued("draw a picture of a fox zqchat", in: convo)
        DispatchQueueProcessor.shared.queueItems = [prompt]
        let reply = await execute(prompt, convo.id)
        XCTAssertEqual(reply, "a fox is a small canid")
        XCTAssertFalse(ProviderStub.recorded.contains { $0.url.hasSuffix("/images/generations") })
    }

    func testAskingAnImageModelForAPromptStaysText() async throws {
        let convo = try await hostedConversation(model: "gpt-image-2")
        let execute = try XCTUnwrap(DispatchQueueProcessor.shared.onExecutePrompt)
        ProviderStub.enqueue(openAIStream("A fox at dawn, soft light"))
        var prompt = queued("write me a dalle prompt for a fox zqchat", in: convo, model: "gpt-image-2")
        prompt.selectedModel = "gpt-image-2"
        DispatchQueueProcessor.shared.queueItems = [prompt]
        _ = await execute(prompt, convo.id)
        XCTAssertFalse(ProviderStub.recorded.contains { $0.url.hasSuffix("/images/generations") },
                       "a request for prompt text is not a request for a picture")
    }
}
