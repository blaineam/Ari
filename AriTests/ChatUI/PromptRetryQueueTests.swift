//
//  PromptRetryQueueTests.swift
//  AriTests
//
//  The retry queue running for real: the chat screen hosted in a window, a
//  checkpoint for it to resume, the provider answered by ProviderStub. The menu
//  and dialog are driven in PromptRetryUITests. Here is what happens to the
//  conversation afterwards, and the parts a menu tap can't reach.
//

import XCTest
import SwiftUI
@testable import Ari

#if canImport(UIKit)
import UIKit

@MainActor
final class PromptRetryQueueTests: XCTestCase {

    private static let defaultsKeys = [
        "UseSelectedModel", "SelectedCloudProvider", "SelectedOpenAIModel", "AutoSelectOpenAI",
        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "Ari.SessionMemory.enabled", "AppStoreRating_LastReviewRequestDate", "TTS",
        "StartInConversationMode",
    ]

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
    private var savedKey: String?
    private var host: ChatUIHost?
    private var checkpoints: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        defaults = SavedDefaults(Self.defaultsKeys)
        UserDefaults.standard.set(Date(), forKey: "AppStoreRating_LastReviewRequestDate")
        UserDefaults.standard.set(false, forKey: "Ari.SessionMemory.enabled")
        UserDefaults.standard.set(true, forKey: "UseSelectedModel")
        UserDefaults.standard.set(ModelProvider.openai.rawValue, forKey: "SelectedCloudProvider")
        UserDefaults.standard.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        UserDefaults.standard.set(false, forKey: "AutoSelectOpenAI")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PromptRetry-\(UUID().uuidString)", isDirectory: true)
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
        savedKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey)
        KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        ProviderStub.install()
        ProviderStub.requiredBodyMarker = "zqretry"
    }

    override func tearDown() async throws {
        host = nil
        ProviderStub.uninstall()
        for id in checkpoints {
            BatchCheckpointStore.shared.clear(conversationID: id)
            BatchCheckpointStore.shared.clearStopped(conversationID: id)
        }
        if let savedKey { KeychainManager.shared.setString(savedKey, forKey: KeychainManager.openAIAPIKey) }
        else { KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey) }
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

    private func user(_ text: String) -> Message { Message(content: text, isCurrentUser: true) }
    private func reply(_ text: String) -> Message { Message(content: text, isCurrentUser: false) }

    private func openAIStream(_ text: String) -> ProviderStub.Reply {
        .text("data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\ndata: [DONE]\n\n")
    }

    /// A conversation holding `messages`, with `items` waiting to be resumed.
    private func hostResumableQueue(messages: [Message], items: (([Message]) -> [PromptRetry.Item])? = nil) async throws -> Conversation {
        var convo = Conversation(title: "retry", selectedProvider: .openai, selectedModel: "gpt-5.5")
        convo.messages = [defaultMessage] + messages
        chatModel.conversations = [convo]
        chatModel.privateConversations = []
        chatModel.current = convo
        checkpoints.append(convo.id)

        let planned = items?(convo.messages) ?? PromptRetry.plan(messages: convo.messages).items(for: .failed)
        BatchCheckpointStore.shared.begin(PendingBatch(
            conversationID: convo.id, kind: .promptRetry, isPrivate: false,
            total: planned.count, completed: 0, retryItems: planned
        ))
        host = try XCTUnwrap(ChatUIHost(ChatView(Bot(nil, false, nil, false, forceCloudModel: true))))
        await host?.settle(turns: 10)
        DispatchQueueProcessor.shared.stopMonitoring()
        return convo
    }

    private func stored(_ convo: Conversation) throws -> Conversation {
        try XCTUnwrap(chatModel.conversations.first { $0.id == convo.id })
    }

    private func pressResume() async -> Bool {
        let appeared = await spinUntil(timeout: 20) { self.host?.accessibilityElement(identifier: "batch.resume") != nil }
        guard appeared else { return false }
        XCTAssertTrue(host?.hasText("Retry interrupted") == true, "the banner should say which kind of batch stopped")
        return host?.accessibilityElement(identifier: "batch.resume")?.accessibilityActivate() ?? false
    }

    private func waitForQueueToEnd(_ convo: Conversation, sawBanner: inout Bool) async -> Bool {
        var saw = false
        let ended = await spinUntil(timeout: 60) {
            if self.host?.presentedAlert != nil { _ = self.host?.tapAlertAction(titled: "I Understand") }
            if self.host?.accessibilityStrings().contains(where: { $0.hasPrefix("Retrying:") }) == true { saw = true }
            return self.chatModel.retryQueueConversations.contains(convo.id) == false
                && self.chatModel.repeatExecutionProgress[convo.id] == nil
                && self.chatModel.repeatExecutionTasks[convo.id] == nil
        }
        sawBanner = saw
        return ended
    }

    // MARK: The queue

    func testResumedQueueReplacesEachFailureWithItsNewRun() async throws {
        let keptPrompt = user("kept zqretry")
        let keptReply = reply("kept answer")
        let convo = try await hostResumableQueue(messages: [
            user("first zqretry"), reply("❌ An error occurred"),
            keptPrompt, keptReply,
            user("second zqretry"), reply("❌ An error occurred")
        ])

        ProviderStub.enqueue(openAIStream("fresh one"), openAIStream("fresh two"))
        let pressed = await pressResume()
        XCTAssertTrue(pressed, "the interrupted queue should offer Resume; saw \(host?.accessibilityStrings() ?? [])")

        let started = await spinUntil(timeout: 20) { self.chatModel.retryQueueConversations.contains(convo.id) }
        XCTAssertTrue(started, "resuming should start the retry queue")
        var sawBanner = false
        let ended = await waitForQueueToEnd(convo, sawBanner: &sawBanner)
        XCTAssertTrue(ended, "the queue should finish")
        XCTAssertTrue(sawBanner, "the queue should show its own progress")

        let settled = await spinUntil(timeout: 10) {
            ((try? self.stored(convo).messages) ?? []).filter { $0.content.hasPrefix("fresh") }.count == 2
        }
        XCTAssertTrue(settled, "both prompts should be answered")

        let messages = try stored(convo).messages
        XCTAssertFalse(messages.contains { $0.content.hasPrefix("❌") }, "the old errors are gone: \(messages.map(\.content))")
        XCTAssertEqual(messages.filter(\.isCurrentUser).map(\.content), ["kept zqretry", "first zqretry", "second zqretry"],
                       "each prompt appears once, after what was already fine")
        XCTAssertTrue(messages.contains { $0.id == keptPrompt.id })
        XCTAssertTrue(messages.contains { $0.id == keptReply.id })
        XCTAssertTrue(PromptRetry.plan(messages: messages).items.isEmpty, "nothing is left to retry")
        XCTAssertNil(BatchCheckpointStore.shared.load(conversationID: convo.id), "a finished queue leaves no checkpoint")
        XCTAssertEqual(try stored(convo).selectedProvider, .openai, "it ran on the selected model")
        XCTAssertEqual(try stored(convo).selectedModel, "gpt-5.5")
    }

    func testPromptWhoseAttachmentHasGoneIsLeftAloneAndTheRestRun() async throws {
        var withAttachment = user("needs its picture zqretry")
        withAttachment.userImageFilenames = ["deleted-long-ago.jpg"]
        let attachmentFailure = reply("❌ An error occurred")

        let convo = try await hostResumableQueue(messages: [
            withAttachment, attachmentFailure,
            user("plain zqretry"), reply("❌ An error occurred")
        ])

        ProviderStub.enqueue(openAIStream("fresh plain"))
        let pressed = await pressResume()
        XCTAssertTrue(pressed)
        let started = await spinUntil(timeout: 20) { self.chatModel.retryQueueConversations.contains(convo.id) }
        XCTAssertTrue(started)
        var sawBanner = false
        let ended = await waitForQueueToEnd(convo, sawBanner: &sawBanner)
        XCTAssertTrue(ended)

        let answered = await spinUntil(timeout: 10) {
            ((try? self.stored(convo).messages) ?? []).contains { $0.content == "fresh plain" }
        }
        XCTAssertTrue(answered)
        let messages = try stored(convo).messages
        XCTAssertTrue(messages.contains { $0.id == withAttachment.id }, "a prompt that can't be sent whole stays where it is")
        XCTAssertTrue(messages.contains { $0.id == attachmentFailure.id })
        XCTAssertEqual(PromptRetry.plan(messages: messages).items(for: .failed).map(\.prompt), ["needs its picture zqretry"])
    }

    /// ari.guards.unanimated-bottom-follow: with the animation back, the test
    /// above freezes the main thread only some of the time, and a freeze hangs
    /// the run instead of failing it. This fails straight away.
    func testTheChatNeverAnimatesItsAutomaticScrollToTheBottom() throws {
        let chatView = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Ari/ChatUI/ChatView.swift")
        let source = try String(contentsOf: chatView, encoding: .utf8)
        let list = try XCTUnwrap(source.range(of: "private var messagesScrollView: some View {"))
        let listEnd = try XCTUnwrap(source.range(of: ".defaultScrollAnchor(", range: list.upperBound..<source.endIndex))
        let helper = try XCTUnwrap(source.range(of: "private func scrollToBottom(with proxy: ScrollViewProxy) {"))
        let helperEnd = try XCTUnwrap(source.range(of: "// MARK:", range: helper.upperBound..<source.endIndex))

        for body in [source[list.upperBound..<listEnd.lowerBound], source[helper.upperBound..<helperEnd.lowerBound]] {
            XCTAssertTrue(body.contains("scrollTo"), "the guard lost its target")
            let code = body.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
            let animated = zip(code, code.dropFirst()).contains { $0.hasPrefix("withAnimation") && $1.hasPrefix("proxy.scrollTo") }
            XCTAssertFalse(animated, "an animated scrollTo here can freeze the app while a queue runs")
        }
    }

    // MARK: Attachments and dispatch

    func testAttachmentsComeBackForRegularAndPrivateConversations() async throws {
        for isPrivate in [false, true] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            let imageName = try await ImageEncryptionHelper.shared.saveUserImage(image, isPrivate: isPrivate)
            let documentName = try ImageEncryptionHelper.shared.saveAttachedDocument(name: "notes.txt", content: "the notes", isPrivate: isPrivate)

            var prompt = user("with attachments")
            prompt.userImageFilenames = [imageName]
            prompt.attachedDocumentFilenames = [documentName]
            var convo = Conversation(title: "attachments")
            convo.isPrivate = isPrivate
            convo.messages = [prompt, reply("❌ no")]

            let item = try XCTUnwrap(PromptRetry.plan(messages: convo.messages).items.first)
            let attachments = try XCTUnwrap(PromptRetry.attachments(of: item, in: convo))
            XCTAssertEqual(attachments.images.count, 1)
            XCTAssertEqual(attachments.documents.map(\.content), ["the notes"])
        }
    }

    func testAMissingDocumentMeansThePromptCantBeSentWhole() throws {
        var prompt = user("with a document")
        prompt.attachedDocumentFilenames = ["gone.txt"]
        var convo = Conversation(title: "attachments")
        convo.messages = [prompt, reply("❌ no")]
        let item = try XCTUnwrap(PromptRetry.plan(messages: convo.messages).items.first)
        XCTAssertNil(PromptRetry.attachments(of: item, in: convo))
    }

    func testPromptsWithNoMessageNeedNoAttachments() throws {
        let attachments = PromptRetry.attachments(of: PromptRetry.Item(outcome: .cancelled, prompt: "never ran"), in: Conversation(title: "x"))
        XCTAssertEqual(attachments?.images.count, 0)
        XCTAssertEqual(attachments?.documents.count, 0)
    }

    func testDispatchBatchCarriesTheSelectedModelAndSkipsWhatCantBeSent() throws {
        var promptOne = user("one")
        promptOne.negativePrompt = "fog"
        var missing = user("two")
        missing.attachedDocumentFilenames = ["gone.txt"]
        var convo = Conversation(title: "remote")
        convo.isPrivate = true
        convo.codeSessionIsActive = true
        convo.codeSessionWorkspacePaths = ["/tmp/project"]
        convo.messages = [promptOne, reply("❌ no"), missing, reply("❌ no"), user("three"), reply("❌ no")]

        let batch = PromptRetry.dispatchBatch(
            PromptRetry.plan(messages: convo.messages).items,
            conversation: convo, deviceID: "mac", provider: "OpenAI", model: "gpt-5.5", pictureModelID: "pictures"
        )

        XCTAssertEqual(batch.sent.map(\.prompt), ["one", "three"])
        XCTAssertEqual(batch.prompts.map(\.prompt), ["one", "three"])
        XCTAssertEqual(batch.prompts.map(\.batchIndex), [1, 2])
        XCTAssertEqual(batch.prompts.map(\.batchTotal), [2, 2])
        XCTAssertEqual(Set(batch.prompts.compactMap(\.batchID)).count, 1, "one batch")
        let first = try XCTUnwrap(batch.prompts.first)
        XCTAssertEqual(first.targetDeviceID, "mac")
        XCTAssertEqual(first.conversationID, convo.id)
        XCTAssertTrue(first.isPrivateConversation)
        XCTAssertEqual(first.selectedProvider, "OpenAI")
        XCTAssertEqual(first.selectedModel, "gpt-5.5")
        XCTAssertEqual(first.pictureModelID, "pictures")
        XCTAssertEqual(first.drawThingsSettings?.negativePrompt, "fog")
        XCTAssertNil(batch.prompts.last?.drawThingsSettings)
        XCTAssertEqual(first.codeSessionWorkspacePaths, ["/tmp/project"])
    }

    func testRemovingMessagesReachesWhicheverListHoldsTheConversation() throws {
        for isPrivate in [false, true] {
            let prompt = user("broke")
            let failure = reply("❌ no")
            var convo = Conversation(title: "lists")
            convo.isPrivate = isPrivate
            convo.messages = [defaultMessage, prompt, failure]
            chatModel.conversations = isPrivate ? [] : [convo]
            chatModel.privateConversations = isPrivate ? [convo] : []
            chatModel.current = convo

            let item = try XCTUnwrap(PromptRetry.plan(messages: convo.messages).items.first)
            let removed = chatModel.removeMessages(replacedBy: item, fromConversationID: convo.id)

            XCTAssertEqual(Set(removed.map(\.id)), [prompt.id, failure.id])
            XCTAssertEqual(chatModel.current?.messages.count, 1, "the conversation on screen follows")
            XCTAssertTrue(chatModel.removeMessages(replacedBy: item, fromConversationID: convo.id).isEmpty, "already gone")
        }
        XCTAssertTrue(chatModel.removeMessages(replacedBy: PromptRetry.Item(outcome: .failed, prompt: "x"), fromConversationID: UUID()).isEmpty)
    }

    func testForgettingOnlyTouchesFinishedPrompts() throws {
        let processor = DispatchQueueProcessor.shared
        var cancelled = QueuedPrompt(prompt: "cancelled")
        cancelled.status = .cancelled
        var failed = QueuedPrompt(prompt: "failed")
        failed.status = .failed
        var queued = QueuedPrompt(prompt: "still waiting")
        queued.status = .queued
        var untouched = QueuedPrompt(prompt: "not named")
        untouched.status = .cancelled
        for prompt in [cancelled, failed, queued, untouched] { processor.savePrompt(prompt) }
        processor.queueItems = [cancelled, failed, queued, untouched]

        processor.forgetFinishedPrompts([cancelled.id, failed.id, queued.id])

        XCTAssertEqual(Set(processor.queueItems.map(\.id)), [queued.id, untouched.id])
        XCTAssertEqual(Set(processor.loadQueue().map(\.id)), [queued.id, untouched.id],
                       "a live prompt survives even when named, and an unnamed one is never touched")
        processor.forgetFinishedPrompts([])
        XCTAssertEqual(processor.queueItems.count, 2)
    }

    // MARK: Settling earlier records

    private func makeStore() -> BatchCheckpointStore {
        let store = BatchCheckpointStore(
            directory: root.appendingPathComponent("Batches-\(UUID().uuidString)", isDirectory: true),
            encrypt: { $0 }, decrypt: { $0 }
        )
        return store
    }

    func testRetryingFailedOnlyKeepsAnInterruptedBatchForLater() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a", "b"], total: 2, completed: 0))

        store.settleForRetry(conversationID: id, selection: .failed, hasInterruptedBatch: true)

        XCTAssertNil(store.load(conversationID: id))
        XCTAssertEqual(store.stoppedBatches(conversationID: id).flatMap { $0.remainingRetryItems() }.map(\.prompt), ["a", "b"])
    }

    func testRetryingCancelledUsesUpWhatWasKept() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a"], total: 1, completed: 0))
        store.recordStop(conversationID: id)
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["b"], total: 1, completed: 0))

        store.settleForRetry(conversationID: id, selection: .all, hasInterruptedBatch: true)

        XCTAssertNil(store.load(conversationID: id))
        XCTAssertTrue(store.stoppedBatches(conversationID: id).isEmpty)
    }

    func testNoInterruptedBatchMeansTheCheckpointIsNotTouched() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a"], total: 1, completed: 0))

        store.settleForRetry(conversationID: id, selection: .failed, hasInterruptedBatch: false)
        XCTAssertNotNil(store.load(conversationID: id))
        store.settleForRetry(conversationID: id, selection: .cancelled, hasInterruptedBatch: false)
        XCTAssertNotNil(store.load(conversationID: id))
    }

    // MARK: The dialog

    private func hostDialog(_ plan: PromptRetry.Plan, onRetry: @escaping (PromptRetry.Selection) -> Void) throws -> ChatUIHost {
        struct Dialog: View {
            @State var isPresented = false
            @State var notice: PromptRetry.Notice?
            let plan: PromptRetry.Plan
            let onRetry: (PromptRetry.Selection) -> Void
            var body: some View {
                Color.clear
                    .modifier(PromptRetryDialogModifier(isPresented: $isPresented, notice: $notice, plan: plan, modelName: "GPT-5.5", onRetry: onRetry))
                    .onAppear { isPresented = true }
            }
        }
        return try XCTUnwrap(ChatUIHost(Dialog(plan: plan, onRetry: onRetry)))
    }

    private func plan(failed: Int, cancelled: Int, unrecoverable: Int = 0) -> PromptRetry.Plan {
        var plan = PromptRetry.Plan()
        plan.items = (0..<failed).map { PromptRetry.Item(outcome: .failed, prompt: "f\($0)") }
            + (0..<cancelled).map { PromptRetry.Item(outcome: .cancelled, prompt: "c\($0)") }
        plan.unrecoverableFailures = unrecoverable
        return plan
    }

    func testDialogOffersFailedFirstAndCancelledAsWell() async throws {
        var chosen: PromptRetry.Selection?
        let host = try hostDialog(plan(failed: 2, cancelled: 3, unrecoverable: 4)) { chosen = $0 }
        self.host = host
        let shown = await spinUntil(timeout: 10) { host.presentedAlert != nil }
        XCTAssertTrue(shown, "the dialog should appear")

        let alert = try XCTUnwrap(host.presentedAlert)
        XCTAssertEqual(alert.actions.map(\.title), ["Retry 2 Failed", "Retry 5 Failed and Cancelled", "Retry 3 Cancelled", "Cancel"])
        XCTAssertEqual(alert.message?.contains("GPT-5.5"), true, "it names the model these will run on")
        XCTAssertEqual(alert.message?.contains("4 errors"), true, "it says what it can't retry")

        XCTAssertTrue(host.tapAlertAction(titled: "Retry 5 Failed and Cancelled"))
        XCTAssertEqual(chosen, .all)
    }

    func testNoticesExplainWhyNothingStarted() async throws {
        struct Noticed: View {
            @State var isPresented = false
            @State var notice: PromptRetry.Notice?
            let show: PromptRetry.Notice
            var body: some View {
                Color.clear
                    .modifier(PromptRetryDialogModifier(isPresented: $isPresented, notice: $notice, plan: nil, modelName: "x", onRetry: { _ in }))
                    .onAppear { notice = show }
            }
        }
        for (show, title) in [(PromptRetry.Notice.queueRunning, "A Queue Is Running"), (.nothingToRetry, "Nothing to Retry")] {
            let host = try XCTUnwrap(ChatUIHost(Noticed(show: show)))
            self.host = host
            let shown = await spinUntil(timeout: 10) { host.presentedAlert != nil }
            XCTAssertTrue(shown, "\(title) should appear")
            XCTAssertEqual(host.presentedAlert?.title, title)
            host.presentedAlert?.dismiss(animated: false)
            self.host = nil
        }
    }

    func testDialogOnlyOffersWhatThereIs() async throws {
        var chosen: PromptRetry.Selection?
        let failedOnly = try hostDialog(plan(failed: 1, cancelled: 0)) { chosen = $0 }
        host = failedOnly
        let failedShown = await spinUntil(timeout: 10) { failedOnly.presentedAlert != nil }
        XCTAssertTrue(failedShown)
        XCTAssertEqual(failedOnly.presentedAlert?.actions.map(\.title), ["Retry 1 Failed", "Cancel"])
        XCTAssertEqual(failedOnly.presentedAlert?.message?.contains("errors"), false)
        XCTAssertTrue(failedOnly.tapAlertAction(titled: "Retry 1 Failed"))
        XCTAssertEqual(chosen, .failed)
        host = nil

        let cancelledOnly = try hostDialog(plan(failed: 0, cancelled: 2)) { chosen = $0 }
        host = cancelledOnly
        let cancelledShown = await spinUntil(timeout: 10) { cancelledOnly.presentedAlert != nil }
        XCTAssertTrue(cancelledShown)
        XCTAssertEqual(cancelledOnly.presentedAlert?.actions.map(\.title), ["Retry 2 Cancelled", "Cancel"])
        XCTAssertTrue(cancelledOnly.tapAlertAction(titled: "Retry 2 Cancelled"))
        XCTAssertEqual(chosen, .cancelled)
    }
}
#endif
