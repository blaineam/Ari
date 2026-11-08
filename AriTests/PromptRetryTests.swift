//
//  PromptRetryTests.swift
//  AriTests
//
//  "Retry Failed Prompts…" must find exactly what didn't produce anything, keep
//  failed and cancelled apart because only one of them is retried by default,
//  and never treat a real answer as something to throw away and run again.
//

import XCTest
@testable import Ari

final class PromptRetryTests: XCTestCase {

    private func user(_ text: String) -> Message { Message(content: text, isCurrentUser: true) }
    private func reply(_ text: String) -> Message { Message(content: text, isCurrentUser: false) }

    // MARK: Reading a reply

    func testTheTmpPermissionErrorCountsAsFailed() {
        let message = reply("❌ Failed to generate image.\n\nYou don’t have permission to save the file “ari_drawthings_image.png” in the folder “tmp”.")
        XCTAssertEqual(PromptRetry.outcome(ofReply: message), .failed)
    }

    func testOtherErrorsCountAsFailed() {
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("❌ An error occurred")), .failed)
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("❌ Video generation failed: timed out")), .failed)
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("⚠️ Please configure API key for OpenAI in Settings")), .failed)

        var outOfMemory = reply("⚠️ **Not enough memory to run Gemma.**")
        outOfMemory.generatedByModel = "gemma"
        XCTAssertEqual(PromptRetry.outcome(ofReply: outOfMemory), .failed)

        var failedJob = reply("The job ended.")
        failedJob.videoGenerationStatus = .failed
        XCTAssertEqual(PromptRetry.outcome(ofReply: failedJob), .failed)
    }

    func testCancellationsAreKeptApartFromFailures() {
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("❌ Failed to generate image.\n\nGeneration was cancelled.")), .cancelled)
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("❌ Video generation failed: The operation couldn’t be completed. (Swift.CancellationError error 1.)")), .cancelled)
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("")), .cancelled)
        XCTAssertEqual(PromptRetry.outcome(ofReply: reply("  \n")), .cancelled)
    }

    func testRealAnswersAreLeftAlone() {
        XCTAssertNil(PromptRetry.outcome(ofReply: reply("Here is your answer.")))
        XCTAssertNil(PromptRetry.outcome(ofReply: user("❌ a user can type this")))

        // A model can open with these symbols as well.
        var modelWarning = reply("⚠️ Be careful with bleach and ammonia.")
        modelWarning.generatedByModel = "gpt-5.5"
        XCTAssertNil(PromptRetry.outcome(ofReply: modelWarning))
        XCTAssertNil(PromptRetry.outcome(ofReply: reply("❌ " + String(repeating: "long answer ", count: 400))))

        var picture = reply("")
        picture.imageFilename = "a.png"
        XCTAssertNil(PromptRetry.outcome(ofReply: picture))

        var running = reply("")
        running.videoGenerationStatus = .inProgress
        XCTAssertNil(PromptRetry.outcome(ofReply: running))

        XCTAssertNil(PromptRetry.outcome(ofReply: reply("⚠️ **Agentic loop stopped**: reached the maximum")))
    }

    // MARK: Planning

    func testPlanSeparatesFailedFromCancelled() {
        let plan = PromptRetry.plan(messages: [
            defaultMessage,
            user("ok"), reply("fine"),
            user("broke"), reply("❌ Failed to generate image.\n\nno permission"),
            user("stopped"), reply("❌ Failed to generate image.\n\nGeneration was cancelled."),
            user("no reply at all"),
            user("last one"), reply("")
        ])

        XCTAssertEqual(plan.items(for: .failed).map(\.prompt), ["broke"])
        XCTAssertEqual(plan.items(for: .cancelled).map(\.prompt), ["stopped", "no reply at all", "last one"])
        XCTAssertEqual(plan.items(for: .all).count, 4)
        XCTAssertEqual(plan.unrecoverableFailures, 0)
    }

    func testItemCarriesWhatARetryNeeds() throws {
        var prompt = user("a castle")
        prompt.negativePrompt = "fog"
        let failure = reply("❌ Failed to generate image.\n\nno")

        let item = try XCTUnwrap(PromptRetry.plan(messages: [prompt, failure]).items.first)
        XCTAssertEqual(item.prompt, "a castle")
        XCTAssertEqual(item.negativePrompt, "fog")
        XCTAssertTrue(item.forceImage, "A failed picture stays a picture whichever model is selected")
        XCTAssertEqual(item.userMessageID, prompt.id)
        XCTAssertEqual(item.replyMessageIDs, [failure.id])

        let unconfigured = try XCTUnwrap(PromptRetry.plan(messages: [
            user("a castle"), reply("⚠️ Please configure Draw Things, OpenAI, or Grok for image generation")
        ]).items.first)
        XCTAssertTrue(unconfigured.forceImage, "A picture that fails twice is still a picture")

        let textFailure = try XCTUnwrap(PromptRetry.plan(messages: [user("hi"), reply("❌ An error occurred")]).items.first)
        XCTAssertFalse(textFailure.forceImage)
    }

    func testIdenticalPromptsAreRetriedSeparately() {
        // A repeat run is N copies of one string, and each failure is its own retry.
        let plan = PromptRetry.plan(messages: [
            user("same"), reply("❌ no"),
            user("same"), reply("❌ no"),
            user("same"), reply("fine")
        ])
        XCTAssertEqual(plan.items(for: .failed).count, 2)
    }

    func testTemplateSourceIsNeverSentAgain() {
        let template = "templated: a {red,blue} cat"
        XCTAssertTrue(PromptRetry.plan(messages: [user(template), user("a red cat"), reply("fine")]).items.isEmpty)

        let plan = PromptRetry.plan(messages: [user(template), user("a red cat"), reply("❌ no")])
        XCTAssertEqual(plan.items.map(\.prompt), ["a red cat"])
    }

    func testErrorWithoutItsPromptIsCountedRatherThanGuessed() {
        // An older dispatched failure: appended with no prompt beside it. The
        // message before it is a different prompt that succeeded.
        let plan = PromptRetry.plan(messages: [user("worked"), reply("fine"), reply("❌ The device stopped.")])
        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(plan.unrecoverableFailures, 1)
    }

    func testAPromptStillRunningIsNotMistakenForACancelledOne() {
        let messages = [user("broke"), reply("❌ no"), user("stopped earlier"), user("running now")]

        let running = PromptRetry.plan(messages: messages, isAwaitingReply: true)
        XCTAssertEqual(running.items.map(\.prompt), ["broke", "stopped earlier"],
                       "Failures stay available while a run is in progress")

        let idle = PromptRetry.plan(messages: messages)
        XCTAssertEqual(idle.items.map(\.prompt), ["broke", "stopped earlier", "running now"])

        // The newest prompt's error is an answer, so it stays retryable during another run.
        XCTAssertEqual(PromptRetry.plan(messages: [user("a"), reply("❌ no")], isAwaitingReply: true).items.count, 1)
    }

    func testAPromptWaitingInTheDispatchQueueIsNotOffered() {
        var waiting = QueuedPrompt(prompt: "still queued")
        waiting.status = .queued
        var running = QueuedPrompt(prompt: "being made")
        running.status = .processing

        let plan = PromptRetry.plan(
            messages: [user("still queued"), user("being made"), user("really stopped"), user("broke"), reply("❌ no")],
            dispatchPrompts: [waiting, running]
        )
        XCTAssertEqual(plan.items.map(\.prompt), ["really stopped", "broke"])
    }

    func testOneLivePromptOnlyAccountsForOneIdenticalMessage() {
        var waiting = QueuedPrompt(prompt: "same")
        waiting.status = .queued
        let plan = PromptRetry.plan(messages: [user("same"), user("same"), reply("fine"), user("same")], dispatchPrompts: [waiting])
        XCTAssertEqual(plan.items.count, 1, "Only one of the two unanswered copies is waiting")
    }

    func testRemovingLeavesEverythingElseInOrder() throws {
        let keptBefore = user("before")
        let keptReply = reply("fine")
        let failedPrompt = user("broke")
        let failure = reply("❌ no")
        let keptAfter = user("after")
        let messages = [keptBefore, keptReply, failedPrompt, failure, keptAfter]

        let item = try XCTUnwrap(PromptRetry.plan(messages: messages).items(for: .failed).first)
        XCTAssertEqual(PromptRetry.messages(messages, removing: item).map(\.id), [keptBefore.id, keptReply.id, keptAfter.id])

        let noMessages = PromptRetry.Item(outcome: .cancelled, prompt: "never ran")
        XCTAssertEqual(PromptRetry.messages(messages, removing: noMessages).count, messages.count)
    }

    // MARK: Prompts that never reached the conversation

    private func batch(_ kind: PendingBatch.Kind, completed: Int = 0, total: Int = 0) -> PendingBatch {
        PendingBatch(conversationID: UUID(), kind: kind, isPrivate: false, total: total, completed: completed)
    }

    func testStoppedBatchRemainderIsOfferedAsCancelled() {
        var list = batch(.templateList, completed: 1, total: 3)
        list.prompts = ["one", "two", "three"]
        list.negativePrompt = "fog"

        let plan = PromptRetry.plan(messages: [], stoppedBatches: [list])
        XCTAssertEqual(plan.items(for: .cancelled).map(\.prompt), ["two", "three"])
        XCTAssertEqual(plan.items.first?.negativePrompt, "fog")
        XCTAssertEqual(plan.failedCount, 0)
    }

    func testPromptRunningAtTheStopIsCountedOnce() {
        var list = batch(.templateList, completed: 1, total: 3)
        list.prompts = ["one", "two", "three"]
        // "two" was running when Stop was pressed, so it is already in the
        // conversation, with no reply, and is still next in the checkpoint.
        let plan = PromptRetry.plan(messages: [user("one"), reply("fine"), user("two")], stoppedBatches: [list])
        XCTAssertEqual(plan.items.map(\.prompt), ["two", "three"])
    }

    func testRepeatRemainderKeepsPictureChoice() {
        var repeated = batch(.repeatPrompt, completed: 2, total: 5)
        repeated.repeatMessage = "a cat"
        repeated.repeatAsImageGeneration = true

        let items = repeated.remainingRetryItems()
        XCTAssertEqual(items.map(\.prompt), ["a cat", "a cat", "a cat"])
        XCTAssertTrue(items.allSatisfy(\.forceImage))
    }

    func testLazyTemplateRemainderSkipsWhatRan() {
        var lazy = batch(.templateLazy, completed: 1)
        lazy.template = "a {red,blue,green} cat"
        XCTAssertEqual(lazy.remainingRetryItems().map(\.prompt), ["a blue cat", "a green cat"])
    }

    func testRetryQueueRemainderKeepsOnlyPromptsWithoutMessages() {
        var retry = batch(.promptRetry, completed: 1, total: 3)
        retry.retryItems = [
            PromptRetry.Item(outcome: .failed, prompt: "done"),
            PromptRetry.Item(outcome: .failed, prompt: "in the conversation", userMessageID: UUID()),
            PromptRetry.Item(outcome: .failed, prompt: "only here")
        ]
        let items = retry.remainingRetryItems()
        XCTAssertEqual(items.map(\.prompt), ["only here"])
        XCTAssertEqual(items.first?.outcome, .cancelled)
        XCTAssertTrue(retry.isResumable)
    }

    func testDispatchedPromptsWithNoMessageAreOffered() {
        var failed = QueuedPrompt(prompt: "failed remotely")
        failed.status = .failed
        var cancelled = QueuedPrompt(prompt: "cancelled in the queue")
        cancelled.status = .cancelled
        var finished = QueuedPrompt(prompt: "finished")
        finished.status = .completed
        var running = QueuedPrompt(prompt: "running")
        running.status = .processing
        var locked = QueuedPrompt(prompt: "ciphertext")
        locked.status = .cancelled
        locked.isEncrypted = true
        var control = QueuedPrompt(prompt: "control")
        control.status = .cancelled
        control.codeSessionControl = .init(action: .stop)

        let plan = PromptRetry.plan(
            messages: [user("worked"), reply("fine"), reply("❌ The device stopped.")],
            dispatchPrompts: [failed, cancelled, finished, running, locked, control]
        )
        XCTAssertEqual(plan.items(for: .failed).map(\.prompt), ["failed remotely"])
        XCTAssertEqual(plan.items(for: .failed).first?.dispatchPromptID, failed.id)
        XCTAssertEqual(plan.items(for: .cancelled).map(\.prompt), ["cancelled in the queue"])
        XCTAssertEqual(plan.unrecoverableFailures, 0, "The queue held the prompt that orphaned error was about")
    }

    func testDispatchedPromptAlreadyInTheConversationIsNotDoubled() {
        var tagged = QueuedPrompt(prompt: "tagged")
        tagged.status = .failed
        var prompt = user("tagged")
        prompt.dispatchPromptID = tagged.id
        var failure = reply("❌ no")
        failure.dispatchPromptID = tagged.id

        var untagged = QueuedPrompt(prompt: "first of a batch")
        untagged.status = .cancelled

        let plan = PromptRetry.plan(messages: [prompt, failure, user("first of a batch")], dispatchPrompts: [tagged, untagged])
        XCTAssertEqual(plan.items.map(\.prompt), ["tagged", "first of a batch"])
    }

    // MARK: Checkpoints

    private func makeStore() -> BatchCheckpointStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptRetryTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return BatchCheckpointStore(
            directory: directory,
            encrypt: { Data($0.reversed()) + Data("SEALED".utf8) },
            decrypt: { Data($0.dropLast(6).reversed()) }
        )
    }

    func testStoppingKeepsTheRemainderAndEndsTheBatch() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a", "b", "c"], total: 3, completed: 1))

        store.recordStop(conversationID: id)

        XCTAssertNil(store.load(conversationID: id), "A stopped batch must not offer to resume")
        XCTAssertEqual(store.stoppedBatches(conversationID: id).first?.remainingRetryItems().map(\.prompt), ["b", "c"])

        store.clearStopped(conversationID: id)
        XCTAssertTrue(store.stoppedBatches(conversationID: id).isEmpty)
    }

    func testSecondStopAddsToTheFirst() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a"], total: 1, completed: 0))
        store.recordStop(conversationID: id)
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["b"], total: 1, completed: 0))
        store.recordStop(conversationID: id)

        XCTAssertEqual(store.stoppedBatches(conversationID: id).flatMap { $0.remainingRetryItems() }.map(\.prompt), ["a", "b"])
    }

    func testStopAfterTheLastPromptLeavesNothingBehind() {
        let store = makeStore()
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a"], total: 1, completed: 1))
        store.recordStop(conversationID: id)
        XCTAssertTrue(store.stoppedBatches(conversationID: id).isEmpty)
    }

    func testFinishRoutesEachEnding() {
        let store = makeStore()
        let ranToEnd = UUID(), stopped = UUID(), interrupted = UUID()
        for id in [ranToEnd, stopped, interrupted] {
            store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: false, prompts: ["a", "b"], total: 2, completed: 1))
        }

        store.finish(conversationID: ranToEnd, ranToEnd: true, userStopped: false)
        store.finish(conversationID: stopped, ranToEnd: false, userStopped: true)
        store.finish(conversationID: interrupted, ranToEnd: false, userStopped: false)

        XCTAssertNil(store.load(conversationID: ranToEnd))
        XCTAssertTrue(store.stoppedBatches(conversationID: ranToEnd).isEmpty)
        XCTAssertNil(store.load(conversationID: stopped))
        XCTAssertEqual(store.stoppedBatches(conversationID: stopped).count, 1)
        XCTAssertNotNil(store.load(conversationID: interrupted), "Interrupted is resumed, not stopped")
        XCTAssertTrue(store.stoppedBatches(conversationID: interrupted).isEmpty)
    }

    func testPrivateRemainderIsSealedOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptRetryTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = BatchCheckpointStore(
            directory: directory,
            encrypt: { Data($0.reversed()) + Data("SEALED".utf8) },
            decrypt: { Data($0.dropLast(6).reversed()) }
        )
        let id = UUID()
        store.begin(PendingBatch(conversationID: id, kind: .templateList, isPrivate: true, prompts: ["secret prompt"], total: 1, completed: 0))
        store.recordStop(conversationID: id)

        let data = try Data(contentsOf: directory.appendingPathComponent("\(id.uuidString).stopped"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret prompt"))
        XCTAssertEqual(store.stoppedBatches(conversationID: id).first?.prompts, ["secret prompt"])
    }

    func testRetryQueueCheckpointRoundTripsAndOldCheckpointsStillDecode() throws {
        let store = makeStore()
        let id = UUID()
        let items = [PromptRetry.Item(outcome: .failed, prompt: "a", negativePrompt: "fog", forceImage: true, userMessageID: UUID(), replyMessageIDs: [UUID()])]
        store.begin(PendingBatch(conversationID: id, kind: .promptRetry, isPrivate: false, total: 1, completed: 0, retryItems: items))
        XCTAssertEqual(store.load(conversationID: id)?.retryItems, items)

        // Written by a build from before retry queues existed.
        let legacy = PendingBatch(conversationID: id, kind: .repeatPrompt, isPrivate: false, repeatMessage: "x", total: 2, completed: 0)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        json.removeValue(forKey: "retryItems")
        let decoded = try JSONDecoder().decode(PendingBatch.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.retryItems)
        XCTAssertEqual(decoded.repeatMessage, "x")
    }
}
