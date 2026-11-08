//
//  ChatViewRemoteCompletionTests.swift
//  AriTests
//
//  What the chat screen does when a prompt this device sent to another device
//  comes back. The hosted screen installs two callbacks on the dispatch
//  processor; these tests call them the way the processor does, then read the
//  conversation:
//
//  - a failure is shown, with the reason, instead of silence;
//  - a result becomes the user's message plus the reply, tagged with the
//    prompt's id, with its picture/clip attached;
//  - a repeat run of one prompt keeps EVERY answer (matching by text used to
//    overwrite the first);
//  - a reply that already arrived by streaming is tagged, not doubled;
//  - while another device is mid-run, its sync file is merged in.
//

import XCTest
import SwiftUI
@testable import Ari

@MainActor
final class ChatViewRemoteCompletionTests: XCTestCase {

    private var chatModel: ChatModel { ChatModel.shared }
    private var root: URL!
    private var savedConversations: [Conversation] = []
    private var savedPrivate: [Conversation] = []
    private var savedCurrent: Conversation?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedQueue: [QueuedPrompt] = []
    private var host: ChatUIHost?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatRemote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.queueContainerOverride = root
        savedQueue = processor.queueItems
        processor.queueItems = []
        savedCompleted = processor.onRemotePromptCompleted
        savedProcessing = processor.onRemotePromptProcessing
        savedExecute = processor.onExecutePrompt
        savedConversations = chatModel.conversations
        savedPrivate = chatModel.privateConversations
        savedCurrent = chatModel.current
    }

    override func tearDown() async throws {
        host = nil
        let processor = DispatchQueueProcessor.shared
        processor.stopMonitoring()
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        processor.onExecutePrompt = savedExecute
        processor.queueItems = savedQueue
        processor.queueContainerOverride = nil
        chatModel.saveDebounceTask?.cancel()
        chatModel.conversations = savedConversations
        chatModel.privateConversations = savedPrivate
        chatModel.current = savedCurrent
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: Helpers

    private func show(_ convo: Conversation) async throws {
        if convo.isPrivate { chatModel.privateConversations = [convo] } else { chatModel.conversations = [convo] }
        chatModel.current = convo
        host = try XCTUnwrap(ChatUIHost(ChatView(Bot(nil, false, nil, false, forceCloudModel: true))))
        await host?.settle(turns: 8)
        DispatchQueueProcessor.shared.stopMonitoring()
    }

    private func completed(_ convo: Conversation, prompt: String = "draw a cat", result: String? = "Here is the cat",
                           status: QueuedPrompt.PromptStatus = .completed) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: prompt)
        p.status = status
        p.result = result
        p.conversationID = convo.id
        p.isPrivateConversation = convo.isPrivate
        p.selectedProvider = ModelProvider.openai.rawValue
        p.selectedModel = "gpt-5.5"
        return p
    }

    private func complete(_ prompt: QueuedPrompt) throws {
        let callback = try XCTUnwrap(DispatchQueueProcessor.shared.onRemotePromptCompleted, "the screen installs the callback when it appears")
        callback(prompt)
    }

    private func stored(_ convo: Conversation) throws -> Conversation {
        try XCTUnwrap(chatModel.conversations.first { $0.id == convo.id } ?? chatModel.privateConversations.first { $0.id == convo.id })
    }

    // MARK: Failure

    func testAFailedPromptShowsWhyAndWhoWasAsked() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        var failed = completed(convo, result: nil, status: .failed)
        failed.error = "The Mac went to sleep"
        try complete(failed)

        let last = try XCTUnwrap(stored(convo).messages.last)
        XCTAssertEqual(last.content, "❌ The Mac went to sleep")
        XCTAssertFalse(last.isCurrentUser)
        XCTAssertEqual(last.generatedByProvider, .openai)
        XCTAssertEqual(last.generatedByModel, "gpt-5.5")
    }

    func testAFailedBatchMemberBringsItsPromptSoItCanBeRetried() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        // Only the first prompt of a dispatched batch is posted up front, so this
        // one's error would otherwise land with nothing saying what failed.
        var failed = completed(convo, prompt: "a later batch member", result: nil, status: .failed)
        failed.error = "The Mac went to sleep"
        try complete(failed)

        let messages = try stored(convo).messages
        let prompt = try XCTUnwrap(messages.first { $0.isCurrentUser && $0.content == "a later batch member" })
        XCTAssertEqual(prompt.dispatchPromptID, failed.id)
        XCTAssertEqual(messages.last?.content, "❌ The Mac went to sleep")
        XCTAssertEqual(messages.last?.dispatchPromptID, failed.id)
        XCTAssertEqual(PromptRetry.plan(messages: messages).items(for: .failed).map(\.prompt), ["a later batch member"])
    }

    func testAFailedPromptAlreadyWaitingForItsReplyIsNotPostedTwice() async throws {
        var convo = Conversation(title: "remote")
        convo.messages.append(Message(content: "already here", isCurrentUser: true))
        try await show(convo)

        try complete(completed(convo, prompt: "already here", result: nil, status: .failed))

        let messages = try stored(convo).messages
        XCTAssertEqual(messages.filter { $0.isCurrentUser && $0.content == "already here" }.count, 1)
        XCTAssertEqual(PromptRetry.plan(messages: messages).items(for: .failed).count, 1)
    }

    func testAFailureWithNoReasonStillSaysSomethingWentWrong() async throws {
        let convo = Conversation(title: "remote", isPrivate: true)
        try await show(convo)
        try complete(completed(convo, result: nil, status: .failed))
        let last = try XCTUnwrap(stored(convo).messages.last)
        XCTAssertTrue(last.content.hasPrefix("❌ "), last.content)
        XCTAssertGreaterThan(last.content.count, 4)
        XCTAssertTrue(chatModel.privateConversations.contains { $0.id == convo.id }, "a private chat's failure stays in the private list")
    }

    // MARK: Result

    func testAResultBecomesTheUsersMessageAndTheReplyTaggedWithThePromptID() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        var done = completed(convo)
        done.resultImageFilename = "cat.png"
        done.resultImageURL = "https://example.com/cat.png"
        done.resultVideoURL = "cat.mp4"
        try complete(done)

        let messages = try stored(convo).messages
        XCTAssertEqual(messages.count, 3, "the greeting, the question, the answer")
        let user = messages[1], reply = messages[2]
        XCTAssertTrue(user.isCurrentUser)
        XCTAssertEqual(user.content, "draw a cat")
        XCTAssertEqual(user.dispatchPromptID, done.id)
        XCTAssertFalse(reply.isCurrentUser)
        XCTAssertEqual(reply.content, "Here is the cat")
        XCTAssertEqual(reply.dispatchPromptID, done.id)
        XCTAssertEqual(reply.imageFilename, "cat.png")
        XCTAssertEqual(reply.remoteImageURL?.absoluteString, "https://example.com/cat.png")
        XCTAssertEqual(reply.videoFilename, "cat.mp4")
        XCTAssertEqual(reply.generatedByProvider, .openai)
        XCTAssertEqual(reply.generatedByModel, "gpt-5.5")
        XCTAssertTrue(try stored(convo).hasUnreadMessages)
        XCTAssertEqual(chatModel.current?.messages.count, 3, "the open conversation is refreshed too")
    }

    func testALocalOnlyImageURLIsNotCopiedToTheReply() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        var done = completed(convo)
        done.resultImageURL = "file:///private/var/not-a-web-url.png"
        try complete(done)
        XCTAssertNil(try stored(convo).messages.last?.remoteImageURL)
    }

    func testAUserMessageThatWasAlreadyAppendedGetsOnlyTheReply() async throws {
        var convo = Conversation(title: "remote")
        let prompt = completed(convo, prompt: "already asked")
        var asked = Message(content: "already asked", isCurrentUser: true)
        asked.dispatchPromptID = prompt.id
        convo.messages.append(asked)
        try await show(convo)

        try complete(prompt)
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.filter { $0.isCurrentUser && $0.content == "already asked" }.count, 1, "the question is not doubled")
        XCTAssertEqual(messages.last?.content, "Here is the cat")
    }

    func testAReplyAlreadyTaggedWithThisPromptIsUpdatedInPlace() async throws {
        var convo = Conversation(title: "remote")
        let prompt = completed(convo, prompt: "again", result: "final answer")
        var asked = Message(content: "again", isCurrentUser: true)
        asked.dispatchPromptID = prompt.id
        var partial = Message(content: "partial ans", isCurrentUser: false)
        partial.dispatchPromptID = prompt.id
        convo.messages.append(contentsOf: [asked, partial])
        try await show(convo)

        try complete(prompt)
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages.last?.content, "final answer")
    }

    func testAnUntaggedExchangeIsMatchedByTextForAPromptThatIsNotInABatch() async throws {
        var convo = Conversation(title: "remote")
        convo.messages.append(Message(content: "legacy question", isCurrentUser: true))
        convo.messages.append(Message(content: "stale reply", isCurrentUser: false))
        try await show(convo)

        let prompt = completed(convo, prompt: "legacy question", result: "fresh reply")
        try complete(prompt)
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.count, 3, "the existing reply is rewritten, not followed by a second one")
        XCTAssertEqual(messages.last?.content, "fresh reply")
        XCTAssertEqual(messages.last?.dispatchPromptID, prompt.id)
    }

    func testARepeatRunKeepsEveryAnswerEvenWhenThePromptTextIsIdentical() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        let batch = UUID()
        for index in 1...3 {
            var p = completed(convo, prompt: "same prompt", result: "answer \(index)")
            p.batchID = batch; p.batchIndex = index; p.batchTotal = 3
            try complete(p)
        }
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.filter { !$0.isCurrentUser && $0.content.hasPrefix("answer") }.map(\.content),
                       ["answer 1", "answer 2", "answer 3"])
        XCTAssertEqual(messages.filter { $0.isCurrentUser && $0.content == "same prompt" }.count, 3)
    }

    func testAReplyThatAlreadyStreamedInIsTaggedNotDoubled() async throws {
        var convo = Conversation(title: "remote")
        convo.messages.append(Message(content: "question", isCurrentUser: true))
        convo.messages.append(Message(content: "streamed answer", isCurrentUser: false))
        try await show(convo)
        let prompt = completed(convo, prompt: "something else", result: "streamed answer")
        try complete(prompt)
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.filter { $0.content == "streamed answer" }.count, 1)
        XCTAssertEqual(messages.last?.dispatchPromptID, prompt.id)
    }

    func testAPrivateConversationsResultStaysInThePrivateList() async throws {
        let convo = Conversation(title: "secret", isPrivate: true)
        try await show(convo)
        try complete(completed(convo, prompt: "quiet", result: "hush"))
        let messages = try stored(convo).messages
        XCTAssertEqual(messages.last?.content, "hush")
        XCTAssertFalse(chatModel.conversations.contains { $0.id == convo.id })
    }

    // MARK: Progress from another device

    func testWhileAnotherDeviceIsMidRunItsSyncFileIsMergedIn() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)

        var ahead = convo
        ahead.messages.append(Message(content: "asked remotely", isCurrentUser: true))
        ahead.messages.append(Message(content: "answered remotely", isCurrentUser: false))
        let syncDir = root.appendingPathComponent("ConversationSync", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(ahead).write(to: syncDir.appendingPathComponent("sync_\(convo.id.uuidString).json"))

        var running = QueuedPrompt(prompt: "asked remotely")
        running.status = .processing
        running.conversationID = convo.id
        running.sourceDeviceID = DeviceIdentification.deviceID
        running.assignedDeviceID = "another-device"
        DispatchQueueProcessor.shared.queueItems = [running]

        let progress = try XCTUnwrap(DispatchQueueProcessor.shared.onRemotePromptProcessing)
        progress()
        XCTAssertEqual(try stored(convo).messages.map(\.content), [defaultMessage.content, "asked remotely", "answered remotely"])
        XCTAssertEqual(chatModel.current?.messages.count, 3)
    }

    func testAPrivateRunsSyncFileIsEncryptedAndStillMerges() async throws {
        let convo = Conversation(title: "secret", isPrivate: true)
        try await show(convo)

        var ahead = convo
        ahead.messages.append(Message(content: "asked quietly", isCurrentUser: true))
        ahead.messages.append(Message(content: "answered quietly", isCurrentUser: false))
        let syncDir = root.appendingPathComponent("ConversationSync", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sealed = try EncryptionManager.shared.encrypt(encoder.encode(ahead))
        try sealed.write(to: syncDir.appendingPathComponent("sync_\(convo.id.uuidString).encrypted"))

        var running = QueuedPrompt(prompt: "asked quietly")
        running.status = .assigned
        running.conversationID = convo.id
        running.isPrivateConversation = true
        running.sourceDeviceID = DeviceIdentification.deviceID
        running.assignedDeviceID = "another-device"
        DispatchQueueProcessor.shared.queueItems = [running]

        let progress = try XCTUnwrap(DispatchQueueProcessor.shared.onRemotePromptProcessing)
        progress()
        XCTAssertEqual(try stored(convo).messages.last?.content, "answered quietly")
        XCTAssertFalse(chatModel.conversations.contains { $0.id == convo.id })
    }

    func testProgressWithNothingToMergeLeavesTheConversationAlone() async throws {
        let convo = Conversation(title: "remote")
        try await show(convo)
        DispatchQueueProcessor.shared.queueItems = []
        let progress = try XCTUnwrap(DispatchQueueProcessor.shared.onRemotePromptProcessing)
        progress()
        XCTAssertEqual(try stored(convo).messages.count, 1)
    }
}
