//
//  DispatchQueueProcessingTests.swift
//  AriTests
//
//  The remote-dispatch EXECUTOR: what `DispatchQueueProcessor` does with the
//  prompts it finds in the queue directory. Runs against a temp directory
//  through `queueContainerOverride`, with `onExecutePrompt` replaced by a
//  scripted probe, so no model and no iCloud container is ever involved.
//
//  Covers the behaviours reference_ari_dispatch_traps records as having broken
//  dispatch in production: one claim per conversation, the in-flight cap of
//  three, round-robin across conversations, stop / pause reconciliation,
//  stale peer snapshots, delete-only-what-you-dropped pruning, and the
//  authorization gate on where a prompt came from.
//
//  No sleeps: the executor parks on continuations the test releases, and the
//  test waits for state by yielding the main actor until a condition holds.
//

import XCTest
@testable import Ari

/// Stand-in for ChatView's execute callback. Records every call and either
/// answers at once (scripted results) or parks until the test releases it.
@MainActor
final class DispatchExecutorProbe {
    struct Call { let prompt: QueuedPrompt; let conversationID: UUID }

    private(set) var calls: [Call] = []
    /// Answers handed out in order; once exhausted every call answers
    /// "answer: <prompt text>".
    var scripted: [String?] = []
    /// When true, each call parks until `release` (or cancellation).
    var parks = false
    private var parked: [(id: UUID, continuation: CheckedContinuation<String?, Never>)] = []

    var parkedCount: Int { parked.count }

    func execute(_ prompt: QueuedPrompt, _ conversationID: UUID) async -> String? {
        calls.append(Call(prompt: prompt, conversationID: conversationID))
        let answer: String? = scripted.isEmpty ? "answer: \(prompt.prompt)" : scripted.removeFirst()
        guard parks else { return answer }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                parked.append((token, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(token, with: nil) }
        }
    }

    private func resume(_ token: UUID, with value: String?) {
        guard let index = parked.firstIndex(where: { $0.id == token }) else { return }
        parked.remove(at: index).continuation.resume(returning: value)
    }

    /// Release the oldest parked call.
    func releaseNext(_ value: String? = "released") {
        guard !parked.isEmpty else { return }
        parked.removeFirst().continuation.resume(returning: value)
    }

    func releaseAll(_ value: String? = "released") {
        while !parked.isEmpty { releaseNext(value) }
    }
}

@MainActor
final class DispatchQueueProcessingTests: XCTestCase {

    private var container: URL!
    private var processor: DispatchQueueProcessor { DispatchQueueProcessor.shared }
    private var probe: DispatchExecutorProbe!

    private var savedQueue: [QueuedPrompt] = []
    private var savedExecute: ((QueuedPrompt, UUID) async -> String?)?
    private var savedCompleted: ((QueuedPrompt) -> Void)?
    private var savedProcessing: (() -> Void)?
    private var savedMode: DispatchPriorityMode = .userIdle
    private var savedStoppedAt: Any?
    private var savedStoppedBatches: Any?
    private var savedKnownDevices: Any?
    private var savedRegistered: [DeviceInfo] = []

    private let me = DeviceIdentification.deviceID
    private let elsewhere = "test-device-that-is-not-this-one"

    override func setUp() async throws {
        try await super.setUp()
        // The app started the registry's 10-second refresh timers when the test
        // host launched; a tick landing mid-test replaces `registeredDevices`
        // with whatever is on disk and fails any test that seeded it.
        AriHelpersRegistry.shared.stop()
        TestEncryptionKey.ensure()
        processor.stopMonitoring()

        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("DispatchQueueProcessingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)

        savedQueue = processor.queueItems
        savedExecute = processor.onExecutePrompt
        savedCompleted = processor.onRemotePromptCompleted
        savedProcessing = processor.onRemotePromptProcessing
        savedMode = DispatchGate.shared.mode
        savedStoppedAt = UserDefaults.standard.object(forKey: DispatchQueueProcessor.stoppedConversationsKey)
        savedStoppedBatches = UserDefaults.standard.object(forKey: DispatchQueueProcessor.stoppedBatchesKey)
        savedKnownDevices = UserDefaults.standard.object(forKey: AriHelpersRegistry.knownDeviceIDsKey)
        savedRegistered = AriHelpersRegistry.shared.registeredDevices

        UserDefaults.standard.removeObject(forKey: DispatchQueueProcessor.stoppedConversationsKey)
        UserDefaults.standard.removeObject(forKey: DispatchQueueProcessor.stoppedBatchesKey)
        DispatchGate.shared.mode = .always
        DispatchGate.shared.loadingConversations = []

        processor.queueItems = []
        processor.queueContainerOverride = container
        probe = DispatchExecutorProbe()
        let probe = self.probe!
        processor.onExecutePrompt = { prompt, conversationID in
            await probe.execute(prompt, conversationID)
        }
        processor.onRemotePromptCompleted = nil
        processor.onRemotePromptProcessing = nil
    }

    override func tearDown() async throws {
        probe.parks = false
        probe.releaseAll(nil)
        await waitUntil { !self.processor.isProcessing }
        processor.stopMonitoring()

        processor.queueContainerOverride = nil
        processor.queueItems = savedQueue
        processor.onExecutePrompt = savedExecute
        processor.onRemotePromptCompleted = savedCompleted
        processor.onRemotePromptProcessing = savedProcessing
        DispatchGate.shared.loadingConversations = []
        DispatchGate.shared.mode = savedMode
        restore(savedStoppedAt, DispatchQueueProcessor.stoppedConversationsKey)
        restore(savedStoppedBatches, DispatchQueueProcessor.stoppedBatchesKey)
        restore(savedKnownDevices, AriHelpersRegistry.knownDeviceIDsKey)
        AriHelpersRegistry.shared.registeredDevices = savedRegistered
        try? FileManager.default.removeItem(at: container)
        try await super.tearDown()
    }

    private func restore(_ value: Any?, _ key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    /// Yield the main actor until `condition` holds. The detached batch runs
    /// and every write it makes are main-actor jobs, so yielding is what lets
    /// them happen; the deadline only bounds a failing test.
    private func waitUntil(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
        }
    }

    private var queueDir: URL { container.appendingPathComponent("DispatchQueue", isDirectory: true) }
    private func fileURL(_ id: UUID) -> URL { queueDir.appendingPathComponent("\(id.uuidString).json") }

    private func makePrompt(_ text: String,
                            conversation: UUID = UUID(),
                            type: QueuedPrompt.ExecutionType = .single,
                            batch: UUID? = nil,
                            index: Int? = nil,
                            status: QueuedPrompt.PromptStatus = .queued,
                            target: String? = nil,
                            source: String? = nil) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: text)
        p.conversationID = conversation
        p.executionType = type
        p.batchID = batch
        p.batchIndex = index
        p.status = status
        p.targetDeviceID = target ?? me
        p.sourceDeviceID = source ?? me
        return p
    }

    /// Write prompts the way a PEER does: straight to their files, without
    /// this device's in-memory queue knowing about them.
    private func seed(_ prompts: QueuedPrompt...) throws {
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for p in prompts {
            try encoder.encode(p.signedAsSender).write(to: fileURL(p.id))
        }
    }

    private func onDisk(_ id: UUID) -> QueuedPrompt? {
        guard let data = try? Data(contentsOf: fileURL(id)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(QueuedPrompt.self, from: data)
    }

    private func status(_ id: UUID) -> QueuedPrompt.PromptStatus? { onDisk(id)?.status }

    private func runToCompletion(_ ids: [UUID]) async {
        await processor.checkForWork()
        await waitUntil {
            ids.allSatisfy { id in
                let s = self.status(id)
                return s == .completed || s == .failed || s == .cancelled
            } && !self.processor.isProcessing
        }
    }

    // MARK: - Single prompts

    func testQueuedSinglePromptIsClaimedExecutedAndCompletedOnDisk() async throws {
        let conversation = UUID()
        let p = makePrompt("what is a lighthouse", conversation: conversation)
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(probe.calls.first?.prompt.prompt, "what is a lighthouse")
        XCTAssertEqual(probe.calls.first?.conversationID, conversation)
        let done = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.result, "answer: what is a lighthouse")
        XCTAssertEqual(done.assignedDeviceID, me)
        XCTAssertEqual(done.progress, 1.0)
        XCTAssertNotNil(done.startedAt)
        XCTAssertNotNil(done.completedAt)
        XCTAssertFalse(processor.processingConversations.contains(conversation),
                       "the conversation must be released once its prompt finishes")
    }

    func testExecutorReturningNothingFailsThePromptWithAReason() async throws {
        probe.scripted = [nil]
        let p = makePrompt("no answer coming")
        try seed(p)

        await runToCompletion([p.id])

        let done = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(done.status, .failed)
        XCTAssertEqual(done.error, "Execution completed without a response")
        XCTAssertNil(done.result)
    }

    func testWithoutAnExecutionHandlerThePromptFailsInsteadOfHanging() async throws {
        processor.onExecutePrompt = nil
        let p = makePrompt("nobody to run me")
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(status(p.id), .failed)
        XCTAssertEqual(onDisk(p.id)?.error, "No execution handler available")
    }

    func testAPromptAimedAtAnotherDeviceIsNeverClaimed() async throws {
        let p = makePrompt("for the mac", target: elsewhere)
        try seed(p)

        await processor.checkForWork()

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(p.id), .queued)
        XCTAssertEqual(processor.queueItems.map(\.id), [p.id], "it is still loaded for the UI")
    }

    func testPrivatePromptRunsAsPlaintextButItsResultIsEncryptedAtRest() async throws {
        var p = makePrompt("my private question")
        p.isPrivateConversation = true
        // savePrompt encrypts on the way to disk, as the dispatching device does.
        processor.savePrompt(p.signedAsSender)
        processor.queueItems = []
        XCTAssertFalse(try String(contentsOf: fileURL(p.id), encoding: .utf8).contains("private question"))

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.first?.prompt.prompt, "my private question",
                       "the model must see the decrypted text, never ciphertext")
        let raw = try String(contentsOf: fileURL(p.id), encoding: .utf8)
        XCTAssertFalse(raw.contains("my private question"))
        XCTAssertFalse(raw.contains("answer: my private question"), "the result leaked in plaintext")
        let loaded = try XCTUnwrap(processor.loadQueue().first { $0.id == p.id })
        XCTAssertEqual(loaded.status, .completed)
        XCTAssertEqual(loaded.result, "answer: my private question")
    }

    func testAPromptThisDeviceCannotDecryptFailsWithPassphraseAdvice() async throws {
        var foreign = makePrompt("ignored")
        foreign.isPrivateConversation = true
        foreign.isEncrypted = true
        foreign.prompt = Data(repeating: 9, count: 48).base64EncodedString()
        try seed(foreign)

        await runToCompletion([foreign.id])

        XCTAssertTrue(probe.calls.isEmpty, "ciphertext must never be fed to the model")
        let failed = try XCTUnwrap(onDisk(foreign.id))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.error?.contains("Couldn't decrypt this prompt") == true, failed.error ?? "nil")
    }

    // MARK: - Batch execution types

    func testTemplateSubstitutesEveryValueSetInOrder() async throws {
        var p = makePrompt("a {color} {animal}", type: .template)
        p.templateVariables = ["animal", "color"]
        p.templateValues = [["cat", "red"], ["dog", "blue"], ["owl"]]
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.map(\.prompt.prompt), ["a red cat", "a blue dog", "a {color} owl"],
                       "a short value set substitutes what it has and leaves the rest")
        XCTAssertEqual(probe.calls.map(\.prompt.currentIteration), [1, 2, 3])
        let done = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.repeatCount, 3)
        XCTAssertEqual(done.currentIteration, 3)
        XCTAssertEqual(done.prompt, "a {color} {animal}", "the stored prompt keeps its placeholders")
    }

    func testTemplateWithoutValuesFails() async throws {
        var p = makePrompt("{x}", type: .template)
        p.templateVariables = ["x"]
        p.templateValues = []
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(p.id), .failed)
        XCTAssertEqual(onDisk(p.id)?.error, "No template variables/values")
    }

    func testRetryStopsAtTheFirstAnswer() async throws {
        probe.scripted = [nil, nil, "third time lucky"]
        var p = makePrompt("try hard", type: .retry)
        p.repeatCount = 5
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.count, 3)
        let done = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.result, "third time lucky")
        XCTAssertEqual(done.currentIteration, 3)
    }

    func testRetryFailsOnceEveryAttemptIsSpent() async throws {
        probe.scripted = [nil, nil]
        var p = makePrompt("never works", type: .retry)
        p.repeatCount = 2
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.count, 2)
        XCTAssertEqual(status(p.id), .failed)
        XCTAssertEqual(onDisk(p.id)?.error, "All 2 retries exhausted")
    }

    func testRepeatRunsEveryIterationAndKeepsTheLastResult() async throws {
        probe.scripted = ["one", "two", "three"]
        var p = makePrompt("again", type: .repeat)
        p.repeatCount = 3
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.count, 3)
        XCTAssertEqual(probe.calls.map(\.prompt.currentIteration), [1, 2, 3])
        let done = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.result, "three")
        XCTAssertEqual(done.progress, 1.0)
    }

    func testCodeSessionControlCompletesWithoutReachingTheModel() async throws {
        DispatchQueueProcessor.sendCodeSessionControl(
            QueuedPrompt.CodeSessionControl(action: .setAutoFormat, boolValue: true),
            targetDeviceID: me)
        let sent = try XCTUnwrap(processor.queueItems.first { $0.codeSessionControl != nil })
        XCTAssertEqual(sent.sourceDeviceID, me, "enqueue stamps the sender")
        XCTAssertNotNil(onDisk(sent.id), "the control travels as an ordinary queue file")
        processor.queueItems = []

        await runToCompletion([sent.id])

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(sent.id), .completed)
    }

    // MARK: - Authorization of the sender

    func testPromptFromAnUnknownDeviceIsRejected() async throws {
        let p = makePrompt("let me in", source: "stranger-\(UUID().uuidString)")
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(p.id), .failed)
        XCTAssertEqual(onDisk(p.id)?.error, "Rejected: source device not authorized")
    }

    func testPromptWithAPathTraversalDeviceIDIsRejected() async throws {
        let p = makePrompt("escape", source: "../../AriHelpers/x")
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(onDisk(p.id)?.error, "Rejected: source device not authorized")
    }

    func testPromptWithNoSourceIsRejected() async throws {
        var p = makePrompt("anonymous")
        p.sourceDeviceID = nil
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(p.id), .failed)
    }

    func testADeviceThatEverRegisteredStaysTrustedAfterItsHeartbeatIsReaped() async throws {
        let phone = "phone-\(UUID().uuidString)"
        AriHelpersRegistry.rememberDevice(phone)
        let p = makePrompt("sent before the phone slept", source: phone)
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(status(p.id), .completed)
    }

    func testADeviceSeenOnlyThroughTheLiveRegistryIsTrustedAndRemembered() async throws {
        let mac = "mac-\(UUID().uuidString)"
        AriHelpersRegistry.shared.registeredDevices = [
            DeviceInfo(id: mac, name: "Mac", platform: .macOS, lastHeartbeat: Date(),
                       capabilities: DeviceInfo.DeviceCapabilities())
        ]
        let p = makePrompt("from the heartbeat fast path", source: mac)
        try seed(p)

        await runToCompletion([p.id])

        XCTAssertEqual(status(p.id), .completed)
        XCTAssertTrue(AriHelpersRegistry.knownDeviceIDs.contains(mac),
                      "registration is the durable fact — the device must be remembered")
    }

    // MARK: - Fairness: one claim per conversation, cap of three, round-robin

    func testOnePromptPerConversationAndNoMoreThanThreeInFlight() async throws {
        probe.parks = true
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let batchA = UUID()
        let a1 = makePrompt("a1", conversation: a, batch: batchA, index: 1)
        let a2 = makePrompt("a2", conversation: a, batch: batchA, index: 2)
        let b1 = makePrompt("b1", conversation: b, index: 1)
        let c1 = makePrompt("c1", conversation: c, index: 1)
        let d1 = makePrompt("d1", conversation: d, index: 1)
        try seed(a1, a2, b1, c1, d1)

        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 3 }

        XCTAssertEqual(probe.calls.count, 3, "the cap is three concurrent batches")
        XCTAssertEqual(Set(probe.calls.map(\.conversationID)).count, 3, "one claim per conversation")
        XCTAssertFalse(probe.calls.contains { $0.prompt.id == a2.id },
                       "a conversation's second prompt waits for its first")
        XCTAssertEqual(processor.processingConversations.count, 3)
        XCTAssertTrue(processor.isProcessing)

        // A tick while full claims nothing more.
        await processor.checkForWork()
        XCTAssertEqual(probe.calls.count, 3)

        // Drain: every prompt eventually runs, and a1 strictly before a2.
        let all = [a1, a2, b1, c1, d1].map(\.id)
        for _ in 0..<10 where !all.allSatisfy({ status($0) == .completed }) {
            probe.releaseAll()
            await waitUntil { self.probe.parkedCount == 0 && !self.processor.isProcessing }
            await processor.checkForWork()
            await waitUntil { self.probe.parkedCount > 0 || all.allSatisfy { self.status($0) == .completed } }
        }
        XCTAssertTrue(all.allSatisfy { status($0) == .completed })
        let order = probe.calls.map(\.prompt.id)
        XCTAssertEqual(Set(order), Set(all))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: a1.id)), try XCTUnwrap(order.firstIndex(of: a2.id)))
    }

    func testAConversationNotRecentlyServedGoesFirst() async throws {
        let a = UUID(), b = UUID()
        let warmup = makePrompt("a warmup", conversation: a)
        try seed(warmup)
        await runToCompletion([warmup.id])
        XCTAssertEqual(probe.calls.count, 1)

        // Without the rotation, a's lower batchIndex would win.
        let aNext = makePrompt("a next", conversation: a, index: 1)
        let bFirst = makePrompt("b first", conversation: b, index: 9)
        try seed(aNext, bFirst)
        await runToCompletion([aNext.id, bFirst.id])

        XCTAssertEqual(probe.calls.dropFirst().map(\.conversationID), [b, a],
                       "the conversation that has not had a turn is served before the one that just did")
    }

    // MARK: - Stop, pause and cancel

    func testStopCancelsTheConversationAndItsBatchMatesOnDisk() async throws {
        let x = UUID(), y = UUID()
        let batch = UUID()
        let mine = makePrompt("x1", conversation: x, batch: batch, index: 1, target: elsewhere)
        let mate = makePrompt("y1 same batch", conversation: y, batch: batch, index: 2, target: elsewhere)
        let bystander = makePrompt("unrelated", conversation: y, target: elsewhere)
        let finished = makePrompt("already done", conversation: x, status: .completed, target: elsewhere)
        try seed(mine, mate, bystander, finished)

        let cancelled = processor.cancelActivePrompts(conversationID: x)

        XCTAssertEqual(cancelled, 2)
        XCTAssertEqual(status(mine.id), .cancelled)
        XCTAssertEqual(status(mate.id), .cancelled, "batch mates in another conversation stop too")
        XCTAssertEqual(onDisk(mate.id)?.cancelRequested, true)
        XCTAssertEqual(status(bystander.id), .queued)
        XCTAssertEqual(status(finished.id), .completed)

        var laterInBatch = makePrompt("queued later in the stopped batch", conversation: y, batch: batch, index: 3)
        laterInBatch.createdAt = Date().addingTimeInterval(3600)
        XCTAssertTrue(processor.isSuppressedByStop(laterInBatch), "a stopped batch is never eligible again")
    }

    func testStopWithNothingLiveStillRecordsTheStop() throws {
        let x = UUID()
        XCTAssertEqual(processor.cancelActivePrompts(conversationID: x), 0)
        var earlier = makePrompt("queued before the stop", conversation: x)
        earlier.createdAt = Date().addingTimeInterval(-60)
        XCTAssertTrue(processor.isSuppressedByStop(earlier))
    }

    func testAPromptThatSurfacesAfterTheStopIsCancelledNotRun() async throws {
        let x = UUID()
        processor.cancelActivePrompts(conversationID: x)

        // iCloud materialises a prompt queued before the stop.
        var late = makePrompt("late arrival", conversation: x)
        late.createdAt = Date().addingTimeInterval(-120)
        try seed(late)

        await processor.checkForWork()
        await waitUntil { self.status(late.id) == .cancelled }

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(late.id), .cancelled)
        XCTAssertEqual(processor.queueItems.first { $0.id == late.id }?.status, .cancelled,
                       "memory reflects the cancel, or the next tick decides there is work again")

        // New work in the same conversation still runs.
        var fresh = QueuedPrompt(prompt: "new run after the stop")
        fresh.conversationID = x
        fresh.targetDeviceID = me
        processor.enqueue(fresh)
        processor.queueItems = []
        await runToCompletion([fresh.id])
        XCTAssertEqual(status(fresh.id), .completed)
    }

    func testClockSkewedNewPromptIsAdmittedWithoutReopeningTheStop() throws {
        let x = UUID()
        processor.cancelActivePrompts(conversationID: x)

        var skewed = QueuedPrompt(prompt: "created on a device whose clock runs slow")
        skewed.conversationID = x
        skewed.targetDeviceID = elsewhere
        skewed.createdAt = Date().addingTimeInterval(-600)
        processor.enqueue(skewed)

        XCTAssertFalse(processor.isSuppressedByStop(skewed), "the marker is lowered to admit it")
        var older = makePrompt("from before the stop", conversation: x)
        older.createdAt = Date().addingTimeInterval(-1200)
        XCTAssertTrue(processor.isSuppressedByStop(older), "but everything older stays stopped")
    }

    func testPauseHoldsAConversationAndResumeReleasesIt() async throws {
        let x = UUID()
        let p = makePrompt("wait for me", conversation: x)
        try seed(p)

        XCTAssertEqual(processor.togglePauseActivePrompts(conversationID: x, pause: true), 1)
        XCTAssertEqual(onDisk(p.id)?.pauseRequested, true)
        XCTAssertNotNil(onDisk(p.id)?.pauseChangedAt)

        await processor.checkForWork()
        XCTAssertTrue(probe.calls.isEmpty, "a paused prompt is never claimed")
        XCTAssertEqual(processor.pendingCount(for: x), 1)

        XCTAssertEqual(processor.togglePauseActivePrompts(conversationID: x, pause: false), 1)
        await runToCompletion([p.id])
        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(processor.pendingCount(for: x), 0)
        XCTAssertEqual(processor.getPrompts(for: x).map(\.status), [.completed])
    }

    func testTogglePauseOnAConversationWithNothingLiveDoesNothing() {
        XCTAssertEqual(processor.togglePauseActivePrompts(conversationID: UUID(), pause: true), 0)
    }

    func testABatchWithACancelledSiblingIsNotClaimedAndIsCancelledWhole() async throws {
        let batch = UUID()
        let dead = makePrompt("cancelled sibling", batch: batch, index: 1, status: .cancelled)
        let alive = makePrompt("still queued", batch: batch, index: 2)
        try seed(dead, alive)

        await processor.checkForWork()
        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertTrue(processor.isBatchCancelledOrPaused(alive))

        processor.cancelBatch(batch)
        XCTAssertEqual(status(alive.id), .cancelled)
        XCTAssertFalse(processor.isBatchCancelledOrPaused(makePrompt("no batch")))
    }

    func testACancelArrivingMidRunWinsOverTheResult() async throws {
        probe.parks = true
        let p = makePrompt("long generation")
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }
        XCTAssertEqual(status(p.id), .processing)

        processor.cancelPrompt(p.id)
        probe.releaseNext("arrived too late")
        await waitUntil { !self.processor.isProcessing }

        XCTAssertEqual(status(p.id), .cancelled)
        XCTAssertNil(onDisk(p.id)?.result)
    }

    func testPausingATemplateStopsItAtTheNextIterationBoundary() async throws {
        probe.parks = true
        var p = makePrompt("{n}", type: .template)
        p.templateVariables = ["n"]
        p.templateValues = [["1"], ["2"], ["3"]]
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }

        processor.togglePause(p.id, pause: true)
        probe.releaseNext()
        await waitUntil { !self.processor.isProcessing }

        XCTAssertEqual(probe.calls.count, 1, "no further permutation runs once paused")
        let held = try XCTUnwrap(onDisk(p.id))
        XCTAssertTrue(held.pauseRequested)
        XCTAssertEqual(held.status, .processing, "left resumable, not finished")
    }

    func testCancellingARepeatStopsTheRemainingIterations() async throws {
        probe.parks = true
        var p = makePrompt("again", type: .repeat, batch: UUID(), index: 1)
        p.repeatCount = 5
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }

        processor.cancelPrompts([p.id])
        probe.releaseNext()
        await waitUntil { !self.processor.isProcessing }

        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(status(p.id), .cancelled)
    }

    func testCancellingARetryStopsTheRemainingAttempts() async throws {
        probe.parks = true
        probe.scripted = [nil, nil, nil]
        var p = makePrompt("retry me", type: .retry)
        p.repeatCount = 3
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }

        processor.cancelPrompts([p.id])
        probe.releaseNext(nil)
        await waitUntil { !self.processor.isProcessing }

        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertEqual(status(p.id), .cancelled)
    }

    func testALocalPromptPreemptsADispatchedSingleWhichRequeues() async throws {
        probe.parks = true
        let p = makePrompt("dispatched single")
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }

        processor.preemptForLocalUser()
        await waitUntil { !self.processor.isProcessing }

        let requeued = try XCTUnwrap(onDisk(p.id))
        XCTAssertEqual(requeued.status, .queued, "preempted work goes back in line, not to failed")
        XCTAssertNil(requeued.assignedDeviceID)
        XCTAssertNil(requeued.startedAt)
        XCTAssertNil(requeued.completedAt)
    }

    func testPreemptionLeavesBatchesToYieldAtTheirBoundary() async throws {
        probe.parks = true
        var p = makePrompt("batch", type: .repeat)
        p.repeatCount = 2
        try seed(p)
        await processor.checkForWork()
        await waitUntil { self.probe.parkedCount == 1 }

        processor.preemptForLocalUser()
        XCTAssertEqual(probe.parkedCount, 1, "a batch iteration is never cancelled mid-stream")

        probe.parks = false
        probe.releaseAll()
        await waitUntil { self.status(p.id) == .completed }
        XCTAssertEqual(probe.calls.count, 2)
    }

    func testTheGateHoldsNewWorkWhileTheLocalUserIsPrompting() async throws {
        DispatchGate.shared.mode = .userIdle
        DispatchGate.shared.loadingConversations = [UUID()]
        let p = makePrompt("wait your turn")
        try seed(p)

        await processor.checkForWork()
        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertEqual(status(p.id), .queued)

        DispatchGate.shared.loadingConversations = []
        await runToCompletion([p.id])
        XCTAssertEqual(status(p.id), .completed)
    }

    // MARK: - Peer snapshots (signal payloads)

    private func payload(_ prompts: [QueuedPrompt]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(prompts)
    }

    func testAPeerSnapshotNeverResurrectsFinishedWorkOrErasesACancel() async throws {
        var finished = makePrompt("finished here", target: elsewhere)
        finished.status = .completed
        var stopped = makePrompt("stopped here", target: elsewhere)
        stopped.cancelRequested = true
        stopped.status = .cancelled
        processor.queueItems = [finished, stopped]

        var staleFinished = finished; staleFinished.status = .queued
        var staleStopped = stopped; staleStopped.cancelRequested = false; staleStopped.status = .queued
        let brandNew = makePrompt("new from the peer", target: elsewhere)
        var duplicateA = brandNew; duplicateA.progress = 0.1
        var duplicateB = brandNew; duplicateB.progress = 0.7

        await processor.handleSignalWithPayload(try payload([staleFinished, staleStopped, duplicateA, duplicateB]))

        let items = processor.queueItems
        XCTAssertEqual(items.first { $0.id == finished.id }?.status, .completed)
        XCTAssertEqual(items.first { $0.id == stopped.id }?.cancelRequested, true)
        XCTAssertEqual(items.first { $0.id == stopped.id }?.status, .cancelled)
        XCTAssertEqual(items.filter { $0.id == brandNew.id }.count, 1, "duplicates in one payload collapse")
        XCTAssertEqual(items.first { $0.id == brandNew.id }?.progress, 0.7, "last writer wins")
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testAPeerSnapshotMergesPauseByWhicheverEditIsNewer() async throws {
        let now = Date()
        var local = makePrompt("toggle", target: elsewhere)
        local.pauseRequested = true
        local.pauseChangedAt = now.addingTimeInterval(-30)
        processor.queueItems = [local]

        var resumedLater = local
        resumedLater.pauseRequested = false
        resumedLater.pauseChangedAt = now
        await processor.handleSignalWithPayload(try payload([resumedLater]))
        XCTAssertEqual(processor.queueItems.first?.pauseRequested, false, "a newer resume lands")

        var olderPause = local
        olderPause.pauseRequested = true
        olderPause.pauseChangedAt = now.addingTimeInterval(-60)
        await processor.handleSignalWithPayload(try payload([olderPause]))
        XCTAssertEqual(processor.queueItems.first?.pauseRequested, false, "an older pause does not undo it")
    }

    func testAPayloadThatStillSaysQueuedIsReconciledAgainstDisk() async throws {
        var done = makePrompt("already finished")
        done.status = .completed
        try seed(done)
        var stale = done
        stale.status = .queued

        await processor.handleSignalWithPayload(try payload([stale]))

        XCTAssertTrue(probe.calls.isEmpty, "the disk copy says completed — it must not run again")
        XCTAssertEqual(processor.queueItems.first { $0.id == done.id }?.status, .completed,
                       "memory is corrected so the same stale entry is not chosen every tick")
    }

    func testAPayloadNamingADeletedPromptDropsIt() async throws {
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        let ghost = makePrompt("deleted on the other device")

        await processor.handleSignalWithPayload(try payload([ghost]))

        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertFalse(processor.queueItems.contains { $0.id == ghost.id })
    }

    func testAPayloadThatSaysCancelledOnDiskIsSkipped() async throws {
        var cancelled = makePrompt("cancelled on disk")
        cancelled.cancelRequested = true
        cancelled.status = .cancelled
        try seed(cancelled)
        var stale = cancelled
        stale.cancelRequested = false
        stale.status = .queued

        await processor.handleSignalWithPayload(try payload([stale]))

        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testAnUndecodablePayloadFallsBackToReadingTheDirectory() async throws {
        let p = makePrompt("only on disk", target: elsewhere)
        try seed(p)

        await processor.handleSignalWithPayload(Data("not json".utf8))

        XCTAssertEqual(processor.queueItems.map(\.id), [p.id])
    }

    // MARK: - Results of prompts THIS device dispatched

    func testRemoteResultsAreHandedToTheUIOncePerBatchItem() async throws {
        let conversation = UUID()
        let batch = UUID()
        var first = makePrompt("same text", conversation: conversation, batch: batch, index: 1, target: elsewhere)
        first.assignedDeviceID = elsewhere
        first.status = .completed
        var second = first
        second.id = UUID()
        second.batchIndex = 2
        var running = makePrompt("running remotely", target: elsewhere)
        running.assignedDeviceID = elsewhere
        running.status = .processing
        try seed(first, second, running)

        var delivered: [UUID] = []
        var processingPings = 0
        processor.onRemotePromptCompleted = { delivered.append($0.id) }
        processor.onRemotePromptProcessing = { processingPings += 1 }

        await processor.checkForWork()
        await processor.handleSignalWithPayload(try payload([first, second]))

        XCTAssertEqual(Set(delivered), [first.id, second.id],
                       "identical text in a repeat must not collapse to one result")
        XCTAssertEqual(delivered.count, 2, "and each is delivered once")
        XCTAssertGreaterThanOrEqual(processingPings, 1)
    }

    // MARK: - Pruning

    func testPruneRemovesOnlyOldFinishedWorkAndFailsAbandonedRuns() async throws {
        let now = Date()
        func aged(_ text: String, _ status: QueuedPrompt.PromptStatus, created: TimeInterval, completed: TimeInterval? = nil) -> QueuedPrompt {
            var p = makePrompt(text, status: status, target: elsewhere)
            p.createdAt = now.addingTimeInterval(created)
            p.completedAt = completed.map { now.addingTimeInterval($0) }
            return p
        }
        let oldCompleted = aged("old completed", .completed, created: -7200, completed: -7200)
        let freshCompleted = aged("fresh completed", .completed, created: -600, completed: -600)
        let oldCancelled = aged("old cancelled", .cancelled, created: -900, completed: -600)
        let freshCancelled = aged("fresh cancelled", .cancelled, created: -60, completed: -60)
        let abandoned = aged("queued two days ago", .queued, created: -2 * 86_400)
        let waiting = aged("queued just now", .queued, created: -10)
        var stuck = aged("processing forever", .processing, created: -1800)
        stuck.startedAt = now.addingTimeInterval(-1500)
        try seed(oldCompleted, freshCompleted, oldCancelled, freshCancelled, abandoned, waiting, stuck)

        await processor.pruneTerminalPrompts()

        XCTAssertNil(onDisk(oldCompleted.id))
        XCTAssertNil(onDisk(oldCancelled.id))
        XCTAssertNil(onDisk(abandoned.id))
        XCTAssertNotNil(onDisk(freshCompleted.id))
        XCTAssertNotNil(onDisk(freshCancelled.id))
        XCTAssertEqual(status(waiting.id), .queued, "live queued work is never pruned")
        let reaped = try XCTUnwrap(onDisk(stuck.id), "a dead run is failed, not deleted")
        XCTAssertEqual(reaped.status, .failed)
        XCTAssertEqual(reaped.error, "The device running this stopped before finishing it.")
        XCTAssertFalse(processor.queueItems.contains { $0.id == oldCompleted.id })
    }

    func testPruneWithNothingRemovableLeavesEverything() async throws {
        let p = makePrompt("fine", target: elsewhere)
        try seed(p)
        await processor.pruneTerminalPrompts()
        XCTAssertNotNil(onDisk(p.id))
    }

    func testCleanupDropsHourOldFinishedPromptsItHolds() async throws {
        var old = makePrompt("old", status: .failed, target: elsewhere)
        old.completedAt = Date().addingTimeInterval(-4000)
        let live = makePrompt("live", target: elsewhere)
        try seed(old, live)
        await processor.checkForWork()   // now held in memory

        processor.cleanup()

        XCTAssertNil(onDisk(old.id))
        XCTAssertNotNil(onDisk(live.id))
    }

    // MARK: - Lifecycle

    func testStartAndStopMonitoringToggleRunningState() {
        processor.startMonitoring()
        XCTAssertTrue(processor.isRunning)
        processor.startMonitoring()   // idempotent
        XCTAssertTrue(processor.isRunning)
        processor.stopMonitoring()
        XCTAssertFalse(processor.isRunning)
        XCTAssertFalse(processor.isProcessing)
        XCTAssertNil(processor.currentPrompt)
    }
}
