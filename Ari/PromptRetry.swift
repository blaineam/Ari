//
//  PromptRetry.swift
//  Ari
//
//  "Retry Failed Prompts…" in the conversation's cog menu.
//
//  A long batch can lose hundreds of prompts to one cause: a temp directory that
//  stopped being writable, an expired key, a backend that went away. The prompts
//  are all still in the conversation, but the only way back was Retry on each
//  message, one at a time. This works out which prompts did not produce anything
//  so they can run again as one queue, with the model selected NOW.
//
//  There are two kinds, and they are offered separately. FAILED means the run
//  reported an error, and retrying it is what the user is asking for. CANCELLED
//  means somebody stopped it, or the batch it belonged to, so running it again
//  is a choice: those prompts are offered, never assumed.
//
//    - failed:    the reply is an error ("❌ …", a configuration or memory
//                 warning, a failed video job)
//    - cancelled: the reply says it was cancelled, or is empty, or there is no
//                 reply at all; or the prompt never started because its batch
//                 was stopped (see `BatchCheckpointStore.recordStop`) or its
//                 dispatched copy was cancelled in the queue
//
//  The retried prompt's old messages are removed only once its new run has
//  actually gone ahead, so a prompt can't be lost, and asking again later offers
//  only what is still unfinished.
//

import SwiftUI

enum PromptRetry {

    enum Outcome: String, Codable {
        case failed
        case cancelled
    }

    enum Selection {
        case failed
        case cancelled
        case all
    }

    /// Why tapping the menu item can't lead to a queue.
    enum Notice: Identifiable {
        case queueRunning
        case nothingToRetry
        var id: Self { self }
    }

    /// One prompt to run again.
    struct Item: Codable, Equatable, Identifiable {
        var id = UUID()
        var outcome: Outcome
        var prompt: String
        var negativePrompt: String?
        /// Make a picture whatever the selected model would otherwise do with
        /// the text: the prompt failed while making one.
        var forceImage = false
        /// The messages this retry replaces. nil for a prompt that never reached
        /// the conversation, so there is nothing to remove afterwards.
        var userMessageID: UUID?
        var replyMessageIDs: [UUID] = []
        /// The dispatched copy to forget once this prompt is queued again.
        var dispatchPromptID: UUID?
    }

    struct Plan: Equatable {
        var items: [Item] = []
        /// Errors with no prompt left to run: the conversation doesn't record
        /// what was sent. Said out loud rather than quietly left out of the count.
        var unrecoverableFailures = 0

        var failedCount: Int { items.filter { $0.outcome == .failed }.count }
        var cancelledCount: Int { items.filter { $0.outcome == .cancelled }.count }

        func items(for selection: Selection) -> [Item] {
            switch selection {
            case .failed: return items.filter { $0.outcome == .failed }
            case .cancelled: return items.filter { $0.outcome == .cancelled }
            case .all: return items
            }
        }
    }

    // MARK: Reading a reply

    /// Why this reply means its prompt should be offered again; nil when the
    /// reply is a real answer, or a job still running.
    static func outcome(ofReply message: Message) -> Outcome? {
        guard !message.isCurrentUser else { return nil }
        if message.imageFilename != nil || message.remoteImageURL != nil || message.videoFilename != nil {
            return nil
        }
        switch message.videoGenerationStatus {
        case .queued, .inProgress, .completed: return nil
        case .failed, .none: break
        }

        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return message.videoGenerationStatus == .failed ? .failed : .cancelled
        }
        if text.hasPrefix("❌"), text.count <= maximumErrorLength {
            return isCancellation(text) ? .cancelled : .failed
        }
        if text.hasPrefix("⚠️"), text.count <= maximumErrorLength, isFailureWarning(text, message: message) {
            return .failed
        }
        return message.videoGenerationStatus == .failed ? .failed : nil
    }

    /// Ari's own errors are short. A long reply that happens to open with the
    /// same symbol is a model's answer, and a retry would throw it away.
    private static let maximumErrorLength = 2_000

    private static func isCancellation(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("cancelled")
            || lowered.contains("canceled")
            || lowered.contains("cancellationerror")
            || text.contains(String(localized: "Generation was cancelled."))
    }

    /// A model can open a reply with a warning sign too, so only Ari's own
    /// warnings count: those carry no model, apart from the out-of-memory one
    /// that comes through the normal reply path. A code session's iteration
    /// limit is the loop stopping as designed, not a prompt that failed.
    private static func isFailureWarning(_ text: String, message: Message) -> Bool {
        if text.hasPrefix("⚠️ **Not enough memory") { return true }
        if text.hasPrefix("⚠️ **Agentic loop stopped") { return false }
        return message.generatedByModel == nil
    }

    /// Both replies a picture run leaves when it can't produce one. Keeping this
    /// on the item means a picture that fails twice is still a picture next time.
    private static func isPictureFailure(_ message: Message) -> Bool {
        message.content.hasPrefix("❌ Failed to generate image")
            || (message.content.hasPrefix("⚠️ Please configure") && message.content.hasSuffix("for image generation"))
    }

    private static func isRetryablePrompt(_ message: Message) -> Bool {
        guard message.isCurrentUser else { return false }
        // A template's source only ever produces its expansions; sending the raw
        // "{a,b}" text again as a prompt is not a retry of anything.
        if PromptTemplateParser.isTemplatedPrompt(message.content) { return false }
        return !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Planning

    /// - Parameters:
    ///   - messages: the conversation.
    ///   - stoppedBatches: batches that were stopped or interrupted before
    ///     finishing, whose remaining prompts never reached the conversation.
    ///   - dispatchPrompts: this conversation's dispatched prompts, any status.
    ///   - isAwaitingReply: a run is in progress here, so the newest prompt may
    ///     simply not have its reply yet.
    static func plan(
        messages: [Message],
        stoppedBatches: [PendingBatch] = [],
        dispatchPrompts: [QueuedPrompt] = [],
        isAwaitingReply: Bool = false
    ) -> Plan {
        var plan = Plan()
        var currentPrompt: Message?
        var replies: [Message] = []

        func closeGroup() {
            defer { replies = [] }
            let outcomes = replies.compactMap(outcome(ofReply:))
            let failures = outcomes.filter { $0 == .failed }.count
            guard let prompt = currentPrompt, isRetryablePrompt(prompt) else {
                plan.unrecoverableFailures += failures
                return
            }
            // Some reply in this turn got through, so the prompt did its job.
            // Any error beside it has no prompt of its own to run again.
            guard outcomes.count == replies.count else {
                plan.unrecoverableFailures += failures
                return
            }
            plan.items.append(Item(
                outcome: failures > 0 ? .failed : .cancelled,
                prompt: prompt.content,
                negativePrompt: prompt.negativePrompt,
                forceImage: replies.contains(where: isPictureFailure),
                userMessageID: prompt.id,
                replyMessageIDs: replies.map(\.id)
            ))
        }

        for message in messages {
            if message.isCurrentUser {
                if currentPrompt != nil || !replies.isEmpty { closeGroup() }
                currentPrompt = message
            } else {
                replies.append(message)
            }
        }
        if currentPrompt != nil || !replies.isEmpty { closeGroup() }

        dropPromptsStillRunning(dispatchPrompts, messages: messages, isAwaitingReply: isAwaitingReply, from: &plan)

        // The prompt running when a batch stopped is already in the conversation
        // with no reply, and is still "next" in the checkpoint. Count it once.
        let inConversation = Set(plan.items.map(\.prompt))
        for batch in stoppedBatches {
            var remaining = batch.remainingRetryItems()
            if let first = remaining.first, inConversation.contains(first.prompt) {
                remaining.removeFirst()
            }
            plan.items.append(contentsOf: remaining)
        }

        appendDispatched(dispatchPrompts, messages: messages, to: &plan)
        return plan
    }

    /// A prompt that hasn't had its reply yet looks exactly like a cancelled one,
    /// whether it is running here or waiting in the dispatch queue.
    private static func dropPromptsStillRunning(_ prompts: [QueuedPrompt], messages: [Message], isAwaitingReply: Bool, from plan: inout Plan) {
        if isAwaitingReply, let newest = messages.last(where: \.isCurrentUser) {
            plan.items.removeAll { $0.userMessageID == newest.id && $0.outcome == .cancelled }
        }
        var live: [String: Int] = [:]
        for prompt in prompts where prompt.status == .queued || prompt.status == .assigned || prompt.status == .processing {
            live[prompt.prompt, default: 0] += 1
        }
        plan.items.removeAll { item in
            guard item.outcome == .cancelled, let count = live[item.prompt], count > 0 else { return false }
            live[item.prompt] = count - 1
            return true
        }
    }

    /// A dispatched prompt that failed or was cancelled in the queue may have
    /// left nothing in the conversation at all, so the queue is the only record.
    private static func appendDispatched(_ prompts: [QueuedPrompt], messages: [Message], to plan: inout Plan) {
        let taggedIDs = Set(messages.compactMap(\.dispatchPromptID))
        var alreadyPlanned: [String: Int] = [:]
        for item in plan.items { alreadyPlanned[item.prompt, default: 0] += 1 }

        var recoveredFailures = 0
        for prompt in prompts {
            guard prompt.status == .failed || prompt.status == .cancelled,
                  !prompt.isEncrypted,
                  prompt.codeSessionControl == nil,
                  !taggedIDs.contains(prompt.id),
                  !prompt.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            // The first prompt of a dispatched batch is posted to the conversation
            // untagged, so it can be a message already planned above.
            if let count = alreadyPlanned[prompt.prompt], count > 0 {
                alreadyPlanned[prompt.prompt] = count - 1
                continue
            }
            let isFailure = prompt.status == .failed
            if isFailure { recoveredFailures += 1 }
            plan.items.append(Item(
                outcome: isFailure ? .failed : .cancelled,
                prompt: prompt.prompt,
                negativePrompt: prompt.drawThingsSettings?.negativePrompt,
                dispatchPromptID: prompt.id
            ))
        }
        // These are what the orphaned "❌ reason" messages were reporting.
        plan.unrecoverableFailures = max(0, plan.unrecoverableFailures - recoveredFailures)
    }

    // MARK: After a retry has gone ahead

    /// The conversation without the messages this retry replaced.
    static func messages(_ messages: [Message], removing item: Item) -> [Message] {
        var ids = Set(item.replyMessageIDs)
        if let userMessageID = item.userMessageID { ids.insert(userMessageID) }
        guard !ids.isEmpty else { return messages }
        return messages.filter { !ids.contains($0.id) }
    }
}

// MARK: - Running one

extension PromptRetry {

    /// What a prompt had attached, ready to send again.
    struct Attachments {
        var images: [Data] = []
        var documents: [(name: String, content: String)] = []
    }

    /// nil means something attached has gone, so running the prompt now would
    /// quietly be a different prompt. It is left where it is instead.
    @MainActor
    static func attachments(of item: Item, in conversation: Conversation) -> Attachments? {
        guard let id = item.userMessageID,
              let message = conversation.messages.first(where: { $0.id == id }) else { return Attachments() }

        var attachments = Attachments()
        for filename in message.userImageFilenames ?? message.userImageFilename.map({ [$0] }) ?? [] {
            guard let image = try? ImageEncryptionHelper.shared.loadUserImage(filename: filename, isPrivate: conversation.isPrivate),
                  let data = image.compressedForAPI() else { return nil }
            attachments.images.append(data)
        }
        for filename in message.attachedDocumentFilenames ?? [] {
            guard let content = try? ImageEncryptionHelper.shared.loadAttachedDocument(filename: filename, isPrivate: conversation.isPrivate) else { return nil }
            attachments.documents.append((name: filename, content: content))
        }
        return attachments
    }

    /// The queue files for a retry on another device, as one batch. `sent` is
    /// what made it in: a prompt whose attachments have gone stays as it is.
    @MainActor
    static func dispatchBatch(
        _ items: [Item],
        conversation: Conversation,
        deviceID: String?,
        provider: String,
        model: String,
        pictureModelID: String?
    ) -> (prompts: [QueuedPrompt], sent: [Item]) {
        let batchID = UUID()
        var prompts: [QueuedPrompt] = []
        var sent: [Item] = []
        for item in items {
            guard let attachments = attachments(of: item, in: conversation) else { continue }
            var prompt = QueuedPrompt(prompt: item.prompt)
            prompt.targetDeviceID = deviceID
            prompt.executionType = .single
            prompt.conversationID = conversation.id
            prompt.isPrivateConversation = conversation.isPrivate
            prompt.selectedProvider = provider
            prompt.selectedModel = model
            prompt.pictureModelID = pictureModelID
            prompt.batchID = batchID
            prompt.batchIndex = prompts.count + 1
            prompt.imageData = attachments.images.isEmpty ? nil : attachments.images
            if let negative = NegativePromptPolicy.normalized(item.negativePrompt) {
                var settings = QueuedPrompt.DrawThingsSettings()
                settings.negativePrompt = negative
                prompt.drawThingsSettings = settings
            }
            prompt.codeSessionIsActive = conversation.codeSessionIsActive
            if conversation.codeSessionIsActive, !conversation.codeSessionWorkspacePaths.isEmpty {
                prompt.codeSessionWorkspacePaths = conversation.codeSessionWorkspacePaths
            }
            prompts.append(prompt)
            sent.append(item)
        }
        for index in prompts.indices { prompts[index].batchTotal = prompts.count }
        return (prompts, sent)
    }
}

// MARK: - What a checkpoint still has to run

extension PendingBatch {

    /// The prompts this batch never got to. All of them count as cancelled: they
    /// did not fail, something stopped them first.
    ///
    /// A retry queue's items with messages are left out, because those messages
    /// are still in the conversation and are found there.
    func remainingRetryItems() -> [PromptRetry.Item] {
        let done = max(0, completed)
        func item(_ prompt: String, forceImage: Bool = false) -> PromptRetry.Item {
            PromptRetry.Item(outcome: .cancelled, prompt: prompt, negativePrompt: negativePrompt, forceImage: forceImage)
        }
        switch kind {
        case .templateList:
            return prompts.dropFirst(done).map { item($0) }
        case .templateLazy:
            guard let template, !template.isEmpty else { return [] }
            return PromptTemplateParser.permutationSequence(template)
                .dropFirst(done)
                .prefix(PromptTemplateParser.maxPermutations)
                .map { item($0) }
        case .repeatPrompt:
            guard let repeatMessage, !repeatMessage.isEmpty, total > done else { return [] }
            return (0..<(total - done)).map { _ in item(repeatMessage, forceImage: repeatAsImageGeneration) }
        case .promptRetry:
            return (retryItems ?? []).dropFirst(done)
                .filter { $0.userMessageID == nil }
                .map { retry in
                    var remaining = retry
                    remaining.outcome = .cancelled
                    return remaining
                }
        }
    }
}

// MARK: - The dialog

/// What the cog menu's item opens. Failed prompts are the first and obvious
/// choice; cancelled ones are offered beside them because somebody stopped those
/// on purpose.
struct PromptRetryDialogModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var notice: PromptRetry.Notice?
    let plan: PromptRetry.Plan?
    let modelName: String
    let onRetry: (PromptRetry.Selection) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Retry Prompts?", isPresented: $isPresented, titleVisibility: .visible, presenting: plan) { plan in
            if plan.failedCount > 0 {
                Button("Retry \(plan.failedCount) Failed") { onRetry(.failed) }
            }
            if plan.failedCount > 0, plan.cancelledCount > 0 {
                Button("Retry \(plan.items.count) Failed and Cancelled") { onRetry(.all) }
            }
            if plan.cancelledCount > 0 {
                Button("Retry \(plan.cancelledCount) Cancelled") { onRetry(.cancelled) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(message(for: plan))
        }
        .alert(item: $notice) { notice in
            switch notice {
            case .queueRunning:
                return Alert(
                    title: Text("A Queue Is Running"),
                    message: Text("This conversation is already running a batch. Retry when it finishes, or stop it first.")
                )
            case .nothingToRetry:
                return Alert(
                    title: Text("Nothing to Retry"),
                    message: Text("No failed or cancelled prompts were found in this conversation.")
                )
            }
        }
    }

    private func message(for plan: PromptRetry.Plan) -> String {
        var text = String(localized: "They run one at a time in their own queue, using \(modelName).")
        if plan.unrecoverableFailures > 0 {
            text += "\n\n" + String(localized: "\(plan.unrecoverableFailures) errors can't be retried because their prompts weren't saved.")
        }
        return text
    }
}
