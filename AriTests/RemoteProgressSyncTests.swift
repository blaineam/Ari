//
//  RemoteProgressSyncTests.swift
//  AriTests
//
//  The live channels from an executing device back to the one that dispatched
//  the prompt: assistant text (AssistantStreamSync), image-generation progress
//  (ImageProgressSync), code-session metrics (RemoteCodeSessionMonitor), and
//  the scheduler watchdog that frees a slot nobody released.
//
//  Clocks are stepped by hand and deliveries are captured, so throttles and
//  sequence ordering are asserted without waiting on real time.
//

import XCTest
@testable import Ari

// MARK: - Assistant text

@MainActor
final class AssistantStreamPublishTests: XCTestCase {

    private var sync: AssistantStreamSync!
    private var sent: [AssistantDeltaPayload] = []
    private var now = Date(timeIntervalSince1970: 2_000_000_000)
    private var lan = false

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        sync = AssistantStreamSync()
        sent = []
        sync.clock = { [unowned self] in self.now }
        sync.lanConnected = { [unowned self] in self.lan }
        sync.localDeviceID = { "executor-device" }
        sync.deliver = { [unowned self] data, _ in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let payload = try? decoder.decode(AssistantDeltaPayload.self, from: data) {
                self.sent.append(payload)
            }
        }
    }

    private func reply(_ text: String, id: UUID = UUID()) -> Message {
        var message = Message(content: text, isCurrentUser: false)
        message.id = id
        return message
    }

    func testNothingIsPublishedForAConversationThatIsNotStreaming() {
        sync.publish(conversationID: UUID(), message: reply("hello"), isFinal: true)
        XCTAssertTrue(sent.isEmpty, "ordinary local chat must never emit a record")
        XCTAssertFalse(sync.isStreaming)
    }

    func testTheUsersOwnMessageIsNeverPublished() {
        let conversation = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: false)
        sync.publish(conversationID: conversation, message: Message(content: "mine", isCurrentUser: true), isFinal: true)
        XCTAssertTrue(sent.isEmpty)
    }

    func testDeltasAreThrottledButTheFinalOneAlwaysShips() {
        let conversation = UUID()
        let id = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: false)
        XCTAssertTrue(sync.isStreaming)

        sync.publish(conversationID: conversation, message: reply("Hel", id: id), isFinal: false)
        now += 0.1
        sync.publish(conversationID: conversation, message: reply("Hello", id: id), isFinal: false)
        now += 0.1
        sync.publish(conversationID: conversation, message: reply("Hello, w", id: id), isFinal: false)
        XCTAssertEqual(sent.map(\.text), ["Hel"], "inside the CloudKit interval only the first goes out")

        now += 0.5
        sync.publish(conversationID: conversation, message: reply("Hello, wor", id: id), isFinal: false)
        sync.publish(conversationID: conversation, message: reply("Hello, world", id: id), isFinal: true)

        XCTAssertEqual(sent.map(\.text), ["Hel", "Hello, wor", "Hello, world"])
        XCTAssertEqual(sent.map(\.seq), [1, 2, 3], "seq is monotonic per message")
        XCTAssertEqual(sent.map(\.isFinal), [false, false, true])
        XCTAssertTrue(sent.allSatisfy { $0.executorDeviceID == "executor-device" && $0.baseOffset == 0 })
        XCTAssertTrue(sent.allSatisfy { $0.conversationID == conversation && $0.messageID == id })
    }

    func testALANPeerGetsTheFasterCadence() {
        let conversation = UUID()
        let id = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: false)

        sync.publish(conversationID: conversation, message: reply("a", id: id), isFinal: false)
        now += 0.35
        sync.publish(conversationID: conversation, message: reply("ab", id: id), isFinal: false)
        XCTAssertEqual(sent.count, 1, "0.35s is inside the CloudKit cadence")

        lan = true
        now += 0.35
        sync.publish(conversationID: conversation, message: reply("abc", id: id), isFinal: false)
        XCTAssertEqual(sent.count, 2, "and outside the LAN one")
    }

    func testAMessageOverTheBudgetShipsItsTailWithAnOffset() {
        let conversation = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: false)
        let budget = (CloudKitSignalService.maxPayloadSize * 2) / 3
        let long = String(repeating: "x", count: budget) + "TAIL"

        sync.publish(conversationID: conversation, message: reply(long), isFinal: true)

        let payload = try? XCTUnwrap(sent.first)
        XCTAssertEqual(payload?.baseOffset, 4)
        XCTAssertEqual(payload?.text.count, budget)
        XCTAssertEqual(payload?.text.hasSuffix("TAIL"), true)
    }

    func testPrivateTextIsEncryptedBeforeItLeaves() throws {
        let conversation = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: true)

        sync.publish(conversationID: conversation, message: reply("my private answer"), isFinal: true)

        let payload = try XCTUnwrap(sent.first)
        XCTAssertTrue(payload.isEncrypted)
        XCTAssertTrue(payload.isPrivate)
        XCTAssertFalse(payload.text.contains("private answer"))
        let plain = try EncryptionManager.shared.decryptToString(XCTUnwrap(Data(base64Encoded: payload.text)))
        XCTAssertEqual(plain, "my private answer")
    }

    func testEndingAStreamStopsPublishing() {
        let conversation = UUID()
        sync.beginStreaming(conversationID: conversation, isPrivate: false)
        sync.endStreaming(conversationID: conversation)
        sync.endStreaming(conversationID: conversation)   // idempotent
        sync.publish(conversationID: conversation, message: reply("late"), isFinal: true)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(sync.isStreaming)
    }
}

/// The dispatching side: deltas landing in `ChatModel`.
@MainActor
final class AssistantStreamApplyTests: XCTestCase {

    private var sync: AssistantStreamSync!
    private var model: ChatModel { ChatModel.shared }
    private var conversation: Conversation!
    private var savedCurrent: Conversation?

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        sync = AssistantStreamSync()
        sync.localDeviceID = { "dispatcher-device" }
        savedCurrent = model.current
        var convo = Conversation()
        convo.title = "StreamApply-\(UUID().uuidString.prefix(6))"
        convo.messages = [Message(content: "question", isCurrentUser: true)]
        conversation = convo
        model.conversations.append(convo)
        model.current = convo
    }

    override func tearDown() async throws {
        model.conversations.removeAll { $0.id == conversation.id }
        model.privateConversations.removeAll { $0.id == conversation.id }
        if let savedCurrent { model.current = savedCurrent }
        try await super.tearDown()
    }

    private func stored() -> Conversation? {
        model.conversations.first { $0.id == conversation.id }
            ?? model.privateConversations.first { $0.id == conversation.id }
    }

    private func delta(_ text: String, message: UUID, seq: Int, final: Bool = false,
                       baseOffset: Int = 0, executor: String = "executor-device",
                       encrypted: Bool = false, conversation: UUID? = nil) throws -> Data {
        let payload = AssistantDeltaPayload(
            conversationID: conversation ?? self.conversation.id, messageID: message, seq: seq,
            text: text, baseOffset: baseOffset, isFinal: final,
            isEncrypted: encrypted, isPrivate: encrypted,
            generatedByProvider: ModelProvider.ollama.rawValue, generatedByModel: "llama-test",
            executorDeviceID: executor, updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    func testAFinalDeltaForANewMessageAppendsAnAssistantReply() throws {
        let id = UUID()
        sync.applyRemote(try delta("The answer.", message: id, seq: 1, final: true))

        let reply = try XCTUnwrap(stored()?.messages.first { $0.id == id })
        XCTAssertEqual(reply.content, "The answer.")
        XCTAssertFalse(reply.isCurrentUser)
        XCTAssertEqual(reply.generatedByModel, "llama-test")
        XCTAssertEqual(reply.generatedByProvider, .ollama)
        XCTAssertEqual(stored()?.hasUnreadMessages, true)
        XCTAssertEqual(model.current?.messages.count, 2, "the open conversation sees it at once")
    }

    func testNonFinalDeltasGoToLiveTextOnlyAndStaleOnesAreDropped() throws {
        let id = UUID()
        sync.applyRemote(try delta("Partial", message: id, seq: 1, final: true))
        // A new stream on the same message id: seq continues past what was committed.
        sync.applyRemote(try delta("Partial and more", message: id, seq: 2))
        XCTAssertEqual(sync.liveText(for: id), "Partial and more")
        XCTAssertEqual(stored()?.messages.first { $0.id == id }?.content, "Partial",
                       "a non-final delta must not rewrite the stored conversation")

        sync.applyRemote(try delta("Part", message: id, seq: 1))
        XCTAssertEqual(sync.liveText(for: id), "Partial and more", "an older seq never rolls text back")

        sync.applyRemote(try delta("Partial and more, finished.", message: id, seq: 3, final: true))
        XCTAssertNil(sync.liveText(for: id), "the final delta clears the live store")
        XCTAssertEqual(stored()?.messages.first { $0.id == id }?.content, "Partial and more, finished.")
    }

    func testATailDeltaIsSplicedOntoTheTextAlreadyHere() throws {
        let id = UUID()
        sync.applyRemote(try delta("0123456789", message: id, seq: 1, final: true))
        sync.applyRemote(try delta("ABC", message: id, seq: 2, final: true, baseOffset: 5))
        XCTAssertEqual(stored()?.messages.first { $0.id == id }?.content, "01234ABC")
    }

    func testATailDeltaThatCannotBeReconciledIsIgnored() throws {
        let id = UUID()
        sync.applyRemote(try delta("tail only", message: id, seq: 1, final: true, baseOffset: 500))
        XCTAssertNil(stored()?.messages.first { $0.id == id }, "never show a message with its head cut off")
    }

    func testADeltaAddressedToTheUsersBubbleBecomesASeparateAssistantMessage() throws {
        let userMessageID = try XCTUnwrap(conversation.messages.first?.id)
        sync.applyRemote(try delta("generated text", message: userMessageID, seq: 1, final: true))

        let messages = try XCTUnwrap(stored()?.messages)
        XCTAssertEqual(messages.first?.content, "question", "the user's own words are never overwritten")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.last?.content, "generated text")
        XCTAssertEqual(messages.last?.isCurrentUser, false)
    }

    func testOwnDeltasUnknownConversationsAndGarbageAreIgnored() throws {
        sync.applyRemote(try delta("echo", message: UUID(), seq: 1, final: true, executor: "dispatcher-device"))
        sync.applyRemote(try delta("elsewhere", message: UUID(), seq: 1, final: true, conversation: UUID()))
        sync.applyRemote(Data("not json".utf8))
        sync.applyRemote(nil)
        XCTAssertEqual(stored()?.messages.count, 1)
    }

    func testAnEncryptedDeltaIsDecryptedForAPrivateConversation() throws {
        model.conversations.removeAll { $0.id == conversation.id }
        var priv = conversation!
        priv.isPrivate = true
        model.privateConversations.append(priv)

        let cipher = try EncryptionManager.shared.encrypt("whispered").base64EncodedString()
        let id = UUID()
        sync.applyRemote(try delta(cipher, message: id, seq: 1, final: true, encrypted: true))
        XCTAssertEqual(stored()?.messages.first { $0.id == id }?.content, "whispered")

        sync.applyRemote(try delta("not-base64-cipher", message: UUID(), seq: 1, final: true, encrypted: true))
        XCTAssertEqual(stored()?.messages.count, 2, "an undecryptable delta changes nothing")
    }
}

// MARK: - Image progress

@MainActor
final class ImageProgressSyncTests: XCTestCase {

    private var sync: ImageProgressSync { ImageProgressSync.shared }
    private var delivered: [ImageProgressPayload] = []
    private var now = Date(timeIntervalSince1970: 2_100_000_000)
    private var savedClock: (() -> Date)!
    private var savedDeliver: (@MainActor (Data, UUID) -> Void)!

    override func setUp() async throws {
        try await super.setUp()
        savedClock = sync.clock
        // The app module is Swift 5 mode, so its function value is not
        // Sendable from here; a main-actor closure around it is.
        let original = sync.deliver
        savedDeliver = { data, conversationID in original(data, conversationID) }
        delivered = []
        sync.clock = { [unowned self] in self.now }
        sync.deliver = { [unowned self] data, _ in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let payload = try? decoder.decode(ImageProgressPayload.self, from: data) {
                self.delivered.append(payload)
            }
        }
    }

    override func tearDown() async throws {
        sync.watch([])
        sync.clock = savedClock
        sync.deliver = savedDeliver
        try await super.tearDown()
    }

    private func payload(_ conversation: UUID, step: Int, at date: Date, finished: Bool = false) -> ImageProgressPayload {
        ImageProgressPayload(conversationID: conversation, stage: finished ? "finished" : "sampling",
                             step: step, totalSteps: 20, fractionCompleted: Double(step) / 20,
                             estimatedTimeRemaining: 10, previewJPEG: nil, updatedAt: date, isFinished: finished)
    }

    private func syncFile(_ conversation: UUID) -> URL {
        Storage.getCloudURL().appendingPathComponent("ConversationSync", isDirectory: true)
            .appendingPathComponent(ImageProgressPayload.fileName(for: conversation))
    }

    func testPublishIsThrottledToOncePerSecondExceptTheFinish() throws {
        let conversation = UUID()
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.totalSteps = 20

        for step in 1...5 {
            progress.step = step
            sync.publish(progress, conversationID: conversation, isPrivate: false)
            now += 0.3
        }
        XCTAssertEqual(delivered.map(\.step), [1, 5], "one frame per second of steps")

        progress.stage = .finished
        progress.step = 6
        sync.publish(progress, conversationID: conversation, isPrivate: false)
        XCTAssertEqual(delivered.last?.isFinished, true, "the finish always ships")
        // The wire format is ISO-8601 whole seconds.
        XCTAssertEqual(try XCTUnwrap(delivered.last?.updatedAt).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 1)
    }

    func testPublishWritesTheFallbackFileAndFinishRemovesIt() async {
        let conversation = UUID()
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.step = 3
        progress.totalSteps = 9
        sync.publish(progress, conversationID: conversation, isPrivate: false)

        let file = syncFile(conversation)
        await waitUntil { FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        sync.finish(conversationID: conversation)
        XCTAssertEqual(delivered.last?.isFinished, true)
        await waitUntil { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAPrivateFallbackFileIsEncrypted() async throws {
        TestEncryptionKey.ensure()
        let conversation = UUID()
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.step = 1
        sync.publish(progress, conversationID: conversation, isPrivate: true)

        let file = syncFile(conversation)
        await waitUntil { FileManager.default.fileExists(atPath: file.path) }
        let raw = try Data(contentsOf: file)
        XCTAssertNil(raw.range(of: Data(conversation.uuidString.utf8)), "a private frame must not sit in plaintext")
        XCTAssertNotNil(try? EncryptionManager.shared.decrypt(raw))
        try? FileManager.default.removeItem(at: file)
    }

    func testOlderFramesAndFramesAfterTheFinishAreRejected() {
        let conversation = UUID()
        let t0 = Date()
        sync.apply(payload(conversation, step: 5, at: t0))
        XCTAssertEqual(sync.remote[conversation]?.step, 5)

        sync.apply(payload(conversation, step: 4, at: t0.addingTimeInterval(-1)))
        XCTAssertEqual(sync.remote[conversation]?.step, 5, "an older frame from another transport is a duplicate")

        sync.apply(payload(conversation, step: 0, at: t0.addingTimeInterval(1), finished: true))
        XCTAssertNil(sync.remote[conversation], "finished clears the preview")

        sync.apply(payload(conversation, step: 6, at: t0.addingTimeInterval(0.5)))
        XCTAssertNil(sync.remote[conversation], "a straggler from before the finish stays out")

        sync.apply(payload(conversation, step: 1, at: t0.addingTimeInterval(5)))
        XCTAssertEqual(sync.remote[conversation]?.step, 1, "the next run's frames are accepted")
    }

    func testClearKeepsADeadRunsFrameFromComingBack() {
        let conversation = UUID()
        let before = Date().addingTimeInterval(-2)
        sync.apply(payload(conversation, step: 3, at: before))
        sync.clear(conversationID: conversation)
        XCTAssertNil(sync.remote[conversation])
        sync.apply(payload(conversation, step: 4, at: before.addingTimeInterval(1)))
        XCTAssertNil(sync.remote[conversation])
    }

    func testApplyRemoteDecodesAndIgnoresGarbage() throws {
        let conversation = UUID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        sync.applyRemote(try encoder.encode(payload(conversation, step: 7, at: Date())))
        XCTAssertEqual(sync.remote[conversation]?.step, 7)
        sync.applyRemote(Data("nope".utf8))
        sync.applyRemote(nil)
        XCTAssertEqual(sync.remote[conversation]?.step, 7)
    }

    func testWatchingPicksUpTheFallbackFile() async throws {
        let conversation = UUID()
        let file = syncFile(conversation)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(payload(conversation, step: 11, at: Date())).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        sync.watch([conversation])
        await waitUntil { self.sync.remote[conversation] != nil }
        XCTAssertEqual(sync.remote[conversation]?.step, 11)

        sync.watch([])
        XCTAssertTrue(sync.remote.isEmpty, "unwatching everything clears remote progress")
    }

    func testImpliedStepDurationComesFromTheETA() {
        var p = payload(UUID(), step: 5, at: Date())
        p.totalSteps = 20
        p.estimatedTimeRemaining = 32
        XCTAssertEqual(p.impliedStepDuration ?? 0, 2, accuracy: 0.0001)   // 16 steps left
        p.estimatedTimeRemaining = nil
        XCTAssertNil(p.impliedStepDuration)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { await Task.yield() }
    }
}

// MARK: - Draw Things progress store

@MainActor
final class DrawThingsProgressStoreTests: XCTestCase {
    func testUpdateClearAndTimestamps() {
        let store = DrawThingsProgressStore.shared
        let conversation = UUID()
        var progress = DrawThingsProgress()
        progress.step = 2

        store.update(progress, for: conversation)
        XCTAssertEqual(store.progress(for: conversation)?.step, 2)
        XCTAssertNotNil(store.lastUpdate(for: conversation))

        store.update(nil, for: conversation)
        XCTAssertNil(store.progress(for: conversation))
        XCTAssertNil(store.lastUpdate(for: conversation))

        store.update(progress, for: conversation)
        store.clear(for: conversation)
        XCTAssertNil(store.progress(for: conversation))
        XCTAssertNil(store.lastUpdate(for: conversation))
        store.clear(for: conversation)   // clearing nothing is fine
    }
}

// MARK: - Scheduler watchdog

@MainActor
final class LocalRunSchedulerWatchdogTests: XCTestCase {

    override func setUp() async throws { LocalRunScheduler.shared.resetForTesting() }
    override func tearDown() async throws { LocalRunScheduler.shared.resetForTesting() }

    func testAStuckSlotIsForceReleasedToTheNextWaiter() async {
        let scheduler = LocalRunScheduler.shared
        let holder = UUID(), waiter = UUID()
        await scheduler.acquire(provider: .drawThings, conversationID: holder)

        let waiting = Task { @MainActor () -> Bool in
            await scheduler.acquire(provider: .drawThings, conversationID: waiter)
            return true
        }
        let deadline = Date().addingTimeInterval(10)
        while scheduler.status(provider: .drawThings, conversationID: waiter).positionInLine == 0, Date() < deadline {
            await Task.yield()
        }
        XCTAssertEqual(scheduler.status(provider: .drawThings, conversationID: waiter).positionInLine, 1)

        scheduler.sweepStuckSlots(now: Date().addingTimeInterval(60))
        XCTAssertTrue(scheduler.status(provider: .drawThings, conversationID: holder).isRunning,
                      "a slot held for a minute is not stuck")
        XCTAssertFalse(scheduler.status(provider: .drawThings, conversationID: waiter).isRunning)

        scheduler.sweepStuckSlots(now: Date().addingTimeInterval(601))
        let granted = await waiting.value
        XCTAssertTrue(granted, "past the ceiling the slot goes to whoever was waiting")
        XCTAssertTrue(scheduler.status(provider: .drawThings, conversationID: waiter).isRunning)
        scheduler.release(provider: .drawThings, conversationID: waiter)
    }
}

// MARK: - Code session metrics

@MainActor
final class RemoteCodeSessionMonitorTests: XCTestCase {

    private var monitor: RemoteCodeSessionMonitor!
    private var conversation: UUID!

    override func setUp() async throws {
        try await super.setUp()
        monitor = RemoteCodeSessionMonitor()
        conversation = UUID()
    }

    override func tearDown() async throws {
        monitor.stopMonitoring()
        try? FileManager.default.removeItem(at: syncFile())
        try await super.tearDown()
    }

    private func syncFile() -> URL {
        Storage.getCloudURL().appendingPathComponent("ConversationSync", isDirectory: true)
            .appendingPathComponent("CodeSessionSync_\(conversation.uuidString).json")
    }

    private func payload(tokens: Int, cost: Double, tools: Int, updated: Date = Date(),
                         tool: String? = nil, summary: String? = nil,
                         activity: [CodeSessionSyncPayload.ToolActivityItem]? = nil) -> CodeSessionSyncPayload {
        CodeSessionSyncPayload(
            conversationID: conversation, executorDeviceID: "mac", isActive: true, sessionMode: "plan",
            currentIterationCount: 3, maxIterations: 25, currentToolName: tool, currentToolSummary: summary,
            totalTokens: tokens, totalCost: cost, promptTokens: tokens / 2, completionTokens: tokens / 2,
            toolCallCount: tools, filesModifiedCount: 1, commandsRunCount: 2, workspacePaths: ["/w"],
            recentToolResults: activity, updatedAt: updated)
    }

    private func encoded(_ p: CodeSessionSyncPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(p)
    }

    func testSignalsAreIgnoredUntilAConversationIsMonitored() throws {
        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 10, cost: 0, tools: 0)))
        XCTAssertNil(monitor.activeSession)
    }

    func testMetricsAccumulateAcrossUpdatesAndAcrossALoopRestart() throws {
        monitor.startMonitoring(conversationID: conversation)
        let activity = [CodeSessionSyncPayload.ToolActivityItem(tool: "read_file", paramSummary: "a.swift", success: true, isRunning: false)]

        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 1200, cost: 0.01, tools: 2, tool: "edit_file", activity: activity)))
        XCTAssertEqual(monitor.accumulatedTokens, 1200)
        XCTAssertEqual(monitor.tokenDisplay, "1.2k tok")
        XCTAssertEqual(monitor.costDisplay, "$0.010")
        XCTAssertEqual(monitor.iterationDisplay, "3/25")
        XCTAssertEqual(monitor.currentToolDisplay, "edit_file")
        XCTAssertTrue(monitor.isSessionActive)
        XCTAssertEqual(monitor.sessionMode, "plan")
        XCTAssertEqual(monitor.lastKnownToolActivity, activity)

        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 1500, cost: 0.02, tools: 3, summary: "Editing a.swift", activity: [])))
        XCTAssertEqual(monitor.accumulatedTokens, 1500, "only the delta is added")
        XCTAssertEqual(monitor.accumulatedToolCalls, 3)
        XCTAssertEqual(monitor.currentToolDisplay, "Editing a.swift")
        XCTAssertEqual(monitor.lastKnownToolActivity, activity, "an empty activity list never blanks the last known one")

        // A new agentic loop starts counting from zero again.
        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 200, cost: 0.001, tools: 1)))
        XCTAssertEqual(monitor.accumulatedTokens, 1700)
        XCTAssertEqual(monitor.accumulatedToolCalls, 4)
        XCTAssertEqual(monitor.tokenDisplay, "1.7k tok")
    }

    func testAStalePayloadEndsTheSessionButKeepsItsNumbers() throws {
        monitor.startMonitoring(conversationID: conversation)
        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 50, cost: 0, tools: 0)))
        XCTAssertTrue(monitor.isSessionActive)
        XCTAssertEqual(monitor.tokenDisplay, "50 tok")
        XCTAssertEqual(monitor.costDisplay, "", "no cost, nothing shown")

        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 60, cost: 0, tools: 0, updated: Date().addingTimeInterval(-60))))
        XCTAssertNil(monitor.activeSession)
        XCTAssertEqual(monitor.lastCompletedSession?.totalTokens, 50)
        XCTAssertEqual(monitor.iterationDisplay, "3/25", "the last completed session still reports its progress")
        XCTAssertEqual(monitor.currentToolDisplay, "")
        XCTAssertEqual(monitor.sessionMode, "code")
    }

    func testPollingReadsTheSyncFile() async throws {
        let file = syncFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded(payload(tokens: 999, cost: 0.5, tools: 4)).write(to: file)

        monitor.startMonitoring(conversationID: conversation)
        await monitor.pollSyncFile()

        XCTAssertEqual(monitor.activeSession?.totalTokens, 999)
        XCTAssertEqual(monitor.tokenDisplay, "999 tok")
    }

    func testASignalWithoutAPayloadFallsBackToTheFile() async throws {
        let file = syncFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded(payload(tokens: 321, cost: 0, tools: 0)).write(to: file)
        monitor.startMonitoring(conversationID: conversation)

        monitor.handleCodeSessionSignal(payloadData: nil)
        let deadline = Date().addingTimeInterval(10)
        while monitor.activeSession == nil, Date() < deadline { await Task.yield() }

        XCTAssertEqual(monitor.activeSession?.totalTokens, 321)
    }

    func testAMissingFileEndsAStaleSessionAndAnUnreadableOneIsIgnored() async throws {
        monitor.startMonitoring(conversationID: conversation)
        // Let the immediate poll from startMonitoring run against the absent file.
        await monitor.pollSyncFile()
        XCTAssertNil(monitor.activeSession)

        let file = syncFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        await monitor.pollSyncFile()
        XCTAssertNil(monitor.activeSession)

        // Recent session, then the file disappears: kept until it goes stale.
        try encoded(payload(tokens: 10, cost: 0, tools: 0)).write(to: file)
        await monitor.pollSyncFile()
        XCTAssertNotNil(monitor.activeSession)
        try FileManager.default.removeItem(at: file)
        await monitor.pollSyncFile()
        XCTAssertNotNil(monitor.activeSession, "a file not synced yet is not the end of a session")
    }

    func testStartMonitoringTheSameConversationTwiceKeepsItsTotals() throws {
        monitor.startMonitoring(conversationID: conversation)
        monitor.handleCodeSessionSignal(payloadData: try encoded(payload(tokens: 70, cost: 0, tools: 0)))
        monitor.startMonitoring(conversationID: conversation)
        XCTAssertEqual(monitor.accumulatedTokens, 70)

        monitor.startMonitoring(conversationID: UUID())
        XCTAssertEqual(monitor.accumulatedTokens, 0, "a different conversation starts from zero")
        XCTAssertNil(monitor.activeSession)
    }
}
