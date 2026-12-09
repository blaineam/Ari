//
//  DispatchQueueStoreTests.swift
//  AriTests
//
//  The remote-dispatch queue on disk: one JSON file per prompt in the shared
//  (iCloud) container. Exercised here against a temp directory through
//  `queueContainerOverride`, never the real container. Covers the behaviours
//  that have each broken remote dispatch in production: private prompts at
//  rest, delete-by-absence, duplicate ids, the ISO-8601 decoder, and one bad
//  file blinding the reader.
//

import XCTest
@testable import Ari

@MainActor
final class DispatchQueueStoreTests: XCTestCase {

    private var container: URL!
    private var processor: DispatchQueueProcessor { DispatchQueueProcessor.shared }
    private var savedQueue: [QueuedPrompt] = []

    /// A device id that is never this device, so a monitoring tick in the test
    /// host can never claim a prompt written by these tests.
    private let elsewhere = "test-device-that-is-not-this-one"

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        processor.stopMonitoring()
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("DispatchQueueStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        savedQueue = processor.queueItems
        processor.queueItems = []
        processor.queueContainerOverride = container
    }

    override func tearDown() async throws {
        processor.queueContainerOverride = nil
        processor.queueItems = savedQueue
        try? FileManager.default.removeItem(at: container)
        try await super.tearDown()
    }

    private var queueDir: URL { container.appendingPathComponent("DispatchQueue", isDirectory: true) }

    private func fileURL(_ id: UUID) -> URL { queueDir.appendingPathComponent("\(id.uuidString).json") }

    private func prompt(_ text: String, status: QueuedPrompt.PromptStatus = .queued, privateConv: Bool = false) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: text)
        p.status = status
        p.targetDeviceID = elsewhere
        p.conversationID = UUID()
        p.isPrivateConversation = privateConv
        return p
    }

    // MARK: - Per-prompt files

    func testSavePromptWritesOneISO8601FileThatLoadsBack() throws {
        let p = prompt("hello queue")
        processor.savePrompt(p)

        let data = try Data(contentsOf: fileURL(p.id))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let created = try XCTUnwrap(raw["createdAt"] as? String, "dates must be ISO-8601 strings, which peers decode")
        XCTAssertNotNil(ISO8601DateFormatter().date(from: created))

        let loaded = processor.loadQueue()
        XCTAssertEqual(loaded.map(\.id), [p.id])
        XCTAssertEqual(loaded.first?.prompt, "hello queue")
        XCTAssertEqual(loaded.first?.targetDeviceID, elsewhere)
    }

    func testReadQueueFilesUsesISO8601AndSkipsUnreadableFiles() throws {
        let good = prompt("survivor")
        processor.savePrompt(good)
        // A mid-sync partial write and an empty placeholder must not hide the good file.
        try Data("{\"id\": \"trunc".utf8).write(to: queueDir.appendingPathComponent("\(UUID().uuidString).json"))
        try Data().write(to: queueDir.appendingPathComponent("\(UUID().uuidString).json"))
        try Data("ignored".utf8).write(to: queueDir.appendingPathComponent("notes.txt"))

        let read = try XCTUnwrap(DispatchQueueProcessor.readQueueFiles(in: queueDir))
        XCTAssertEqual(read.map(\.id), [good.id],
                       "a bare JSONDecoder here made every prompt fail to decode and remote dispatch go silent")
    }

    func testReadQueueFilesReturnsNilForMissingDirectory() {
        XCTAssertNil(DispatchQueueProcessor.readQueueFiles(in: container.appendingPathComponent("absent")))
    }

    // MARK: - Private prompts at rest

    func testPrivatePromptIsEncryptedOnDiskAndDecryptedOnLoad() throws {
        var p = prompt("my private question about the diagnosis", privateConv: true)
        p.result = "a private answer"
        processor.savePrompt(p)

        let onDisk = try String(contentsOf: fileURL(p.id), encoding: .utf8)
        XCTAssertFalse(onDisk.contains("diagnosis"), "private prompt text leaked to iCloud in plaintext")
        XCTAssertFalse(onDisk.contains("a private answer"), "private result leaked in plaintext")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let stored = try decoder.decode(QueuedPrompt.self, from: Data(onDisk.utf8))
        XCTAssertTrue(stored.isEncrypted)

        let loaded = try XCTUnwrap(processor.loadQueue().first { $0.id == p.id })
        XCTAssertFalse(loaded.isEncrypted)
        XCTAssertEqual(loaded.prompt, "my private question about the diagnosis")
        XCTAssertEqual(loaded.result, "a private answer")
    }

    func testPrivatePromptIsNeverWrittenInPlaintextWhenTheKeyIsUnavailable() throws {
        // Make the passphrase present-but-unreadable: EncryptionManager then
        // refuses to mint a key (correctly) and throws keyUnavailable.
        let keyName = KeychainManager.encryptionPassphraseKey
        let original = KeychainManager.shared.getData(forKey: keyName)
        defer {
            if let original { KeychainManager.shared.setData(original, forKey: keyName) }
            else { KeychainManager.shared.delete(forKey: keyName) }
            PassphraseManager.shared.clearCaches()
        }
        KeychainManager.shared.setData(Data("%%% not base64 %%%".utf8), forKey: keyName)
        PassphraseManager.shared.clearCaches()
        XCTAssertThrowsError(try EncryptionManager.shared.encrypt("probe"))

        let p = prompt("the secret I typed in a private chat", privateConv: true)
        processor.savePrompt(p)

        if let onDisk = try? String(contentsOf: fileURL(p.id), encoding: .utf8) {
            XCTAssertFalse(onDisk.contains("the secret I typed"),
                           "a private prompt reached the shared iCloud folder in plaintext (marked isEncrypted)")
        }
    }

    func testPromptEncryptedUnderAnUnknownKeyStaysEncryptedInsteadOfLeakingCiphertext() throws {
        var foreign = prompt("ignored")
        foreign.isPrivateConversation = true
        foreign.isEncrypted = true
        foreign.prompt = Data(repeating: 7, count: 64).base64EncodedString()   // not decryptable here
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        try encoder.encode(foreign).write(to: fileURL(foreign.id))

        let loaded = try XCTUnwrap(processor.loadQueue().first { $0.id == foreign.id })
        XCTAssertTrue(loaded.isEncrypted,
                      "a prompt that fails to decrypt must stay marked encrypted so it is never run as plaintext")
    }

    func testPublicPromptIsStoredInPlaintext() throws {
        let p = prompt("nothing secret here")
        processor.savePrompt(p)
        XCTAssertTrue(try String(contentsOf: fileURL(p.id), encoding: .utf8).contains("nothing secret here"))
    }

    // MARK: - saveQueue delete-by-absence

    func testSaveQueueNeverDeletesUnfinishedPromptsMissingFromTheQueue() {
        let queued = prompt("still waiting")
        let processing = prompt("running elsewhere", status: .processing)
        let completed = prompt("done", status: .completed)
        let cancelled = prompt("stopped", status: .cancelled)
        processor.saveQueue([queued, processing, completed, cancelled])
        for p in [queued, processing, completed, cancelled] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(p.id).path))
        }

        // A caller passes a filtered subset — absence is not proof of intent.
        processor.saveQueue([])

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(queued.id).path), "queued work destroyed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(processing.id).path), "in-flight work destroyed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(completed.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(cancelled.id).path))
    }

    func testSaveQueueNeverDeletesAPromptAnotherDeviceAddedWithoutUsHoldingIt() throws {
        let ours = prompt("ours", status: .completed)
        processor.saveQueue([ours])

        // Another device writes its own prompt file; we never loaded it.
        let theirs = prompt("theirs")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(theirs).write(to: fileURL(theirs.id))

        processor.saveQueue([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(theirs.id).path),
                      "saveQueue may only delete ids it knowingly dropped, never scan-and-delete")
        XCTAssertEqual(processor.loadQueue().map(\.id), [theirs.id])
    }

    func testSaveQueueCollapsesDuplicateIDsLastWriterWins() {
        var first = prompt("v1")
        var second = first
        second.prompt = "v2"
        second.progress = 0.5
        first.progress = 0.1
        processor.saveQueue([first, second])   // used to trap in Dictionary(uniqueKeysWithValues:)

        XCTAssertEqual(processor.queueItems.count, 1)
        XCTAssertEqual(processor.loadQueue().first?.prompt, "v2")
    }

    func testDeduplicatedPreservesFirstPositionWithLatestValue() {
        let a = prompt("a"); var b = prompt("b"); let c = prompt("c")
        var bLater = b; bLater.prompt = "b-later"
        b.prompt = "b-first"
        let result = DispatchQueueProcessor.deduplicated([a, b, c, bLater])
        XCTAssertEqual(result.map(\.prompt), ["a", "b-later", "c"])
    }

    func testQueuesMatchIgnoresProgressJitterButNotStatusOrFlags() {
        let a = prompt("a")
        var jitter = a; jitter.progress = 0.42
        XCTAssertTrue(DispatchQueueProcessor.queuesMatch([a], [jitter]))
        var cancelled = a; cancelled.cancelRequested = true
        XCTAssertFalse(DispatchQueueProcessor.queuesMatch([a], [cancelled]))
        var running = a; running.status = .processing
        XCTAssertFalse(DispatchQueueProcessor.queuesMatch([a], [running]))
        XCTAssertFalse(DispatchQueueProcessor.queuesMatch([a], []))
    }

    // MARK: - Dispatcher-owned flags survive executor writes

    func testCancelRequestSurvivesAnExecutorWriteThatDoesNotCarryIt() throws {
        var p = prompt("long job", status: .processing)
        p.cancelRequested = true
        processor.savePrompt(p)            // dispatcher asks to cancel

        var executorCopy = p
        executorCopy.cancelRequested = false   // stale copy from before the cancel
        executorCopy.progress = 0.9
        processor.savePrompt(executorCopy)

        let loaded = try XCTUnwrap(processor.loadQueue().first { $0.id == p.id })
        XCTAssertTrue(loaded.cancelRequested, "an executor status write cleared the dispatcher's cancel")
        XCTAssertEqual(loaded.progress, 0.9, accuracy: 0.0001)
    }

    func testResumeIsNotUndoneByAStalePauseInMemory() throws {
        var p = prompt("pausable")
        p.pauseRequested = true
        p.pauseChangedAt = Date(timeIntervalSince1970: 1_000)
        processor.savePrompt(p)

        var resumed = p
        resumed.pauseRequested = false
        resumed.pauseChangedAt = Date(timeIntervalSince1970: 2_000)
        processor.savePrompt(resumed)

        XCTAssertEqual(processor.loadQueue().first { $0.id == p.id }?.pauseRequested, false,
                       "the play button's write was overwritten by the older pause")
    }

    // MARK: - Staleness

    func testStaleInFlightDetection() {
        var p = prompt("x", status: .processing)
        let start = Date(timeIntervalSince1970: 10_000)
        p.startedAt = start
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: start.addingTimeInterval(60)))
        XCTAssertTrue(DispatchQueueProcessor.isStaleInFlight(
            p, now: start.addingTimeInterval(DispatchQueueProcessor.inFlightPromptTimeout + 1)))
        p.status = .queued
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(
            p, now: start.addingTimeInterval(DispatchQueueProcessor.inFlightPromptTimeout * 10)),
            "only in-flight prompts can be stale")
    }

    /// Round 12: a batch that runs longer than the timeout keeps writing its prompt; the reaper measures from the last write and never reaps a paused one.
    func testALongRunningBatchThatKeepsWritingIsNotStale() {
        var p = prompt("x", status: .processing)
        let start = Date(timeIntervalSince1970: 10_000)
        p.startedAt = start
        let late = start.addingTimeInterval(DispatchQueueProcessor.inFlightPromptTimeout * 3)
        XCTAssertTrue(DispatchQueueProcessor.isStaleInFlight(p, now: late), "precondition: without activity it is stale")
        p.lastActivityAt = late.addingTimeInterval(-30)
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: late))
        p.lastActivityAt = nil
        p.pauseRequested = true
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: late), "a paused template waits on purpose")
    }
}

// MARK: - Legacy command, retry reader, device identity

final class DispatchSupportTests: XCTestCase {

    func testRemoteDispatchCommandDecodesLegacyPayloadAndConverts() throws {
        let json = """
        {"id":"7B4C1C2E-6E7A-4C61-9D8E-2F1A3B4C5D6E","prompt":"summarize README",
         "targetDeviceID":"mac-studio","status":"pending","createdAt":700000000}
        """
        let cmd = try JSONDecoder().decode(RemoteDispatchCommand.self, from: Data(json.utf8))
        XCTAssertEqual(cmd.id.uuidString, "7B4C1C2E-6E7A-4C61-9D8E-2F1A3B4C5D6E")
        XCTAssertEqual(cmd.prompt, "summarize README")

        let conv = UUID()
        let qp = cmd.toQueuedPrompt(conversationID: conv)
        XCTAssertEqual(qp.prompt, "summarize README")
        XCTAssertEqual(qp.targetDeviceID, "mac-studio")
        XCTAssertEqual(qp.conversationID, conv)
        XCTAssertEqual(qp.createdAt, Date(timeIntervalSinceReferenceDate: 700_000_000))
        XCTAssertEqual(qp.status, .queued)
        XCTAssertNotEqual(qp.id, cmd.id, "a converted command is a new queue entry")
    }

    func testRemoteDispatchCommandRoundTrips() throws {
        let cmd = RemoteDispatchCommand(prompt: "p", targetDeviceID: nil)
        let back = try JSONDecoder().decode(RemoteDispatchCommand.self, from: JSONEncoder().encode(cmd))
        XCTAssertEqual(back.id, cmd.id)
        XCTAssertNil(back.targetDeviceID)
        XCTAssertEqual(back.status, "pending")
    }

    func testICloudRetryReadsLocalFileImmediately() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retry-\(UUID().uuidString)")
        try Data("payload".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = await iCloudRetry.readWithRetry(url: url, maxAttempts: 1)
        XCTAssertEqual(data, Data("payload".utf8))
    }

    func testICloudRetryTreatsEmptyAndMissingFilesAsUnavailable() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("retry-empty-\(UUID().uuidString)")
        try Data().write(to: empty)
        defer { try? FileManager.default.removeItem(at: empty) }
        let emptyResult = await iCloudRetry.readWithRetry(url: empty, maxAttempts: 1)
        XCTAssertNil(emptyResult, "an empty (still-syncing) file is not data")
        let missingResult = await iCloudRetry.readWithRetry(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString)"),
            maxAttempts: 1)
        XCTAssertNil(missingResult)
    }

    func testDeviceIDIsStableAndPersisted() {
        let first = DeviceIdentification.deviceID
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(DeviceIdentification.deviceID, first)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "AriDeviceID"), first)
    }

    func testCurrentDeviceInfoCarriesIdentityAndCapabilities() {
        let info = DeviceIdentification.currentDeviceInfo(hasLocalModel: true, localModelName: "gemma",
                                                          canExecuteCode: true,
                                                          availableCloudProviders: ["OpenAI"])
        XCTAssertEqual(info.id, DeviceIdentification.deviceID)
        XCTAssertEqual(info.platform, DeviceIdentification.platform)
        XCTAssertTrue(info.capabilities.hasLocalModel)
        XCTAssertEqual(info.capabilities.localModelName, "gemma")
        XCTAssertTrue(info.capabilities.canExecuteCode)
        XCTAssertEqual(info.capabilities.availableCloudProviders, ["OpenAI"])
        #if os(macOS)
        XCTAssertEqual(DeviceIdentification.platform, .macOS)
        #elseif os(iOS)
        XCTAssertEqual(DeviceIdentification.platform, .iOS)
        #endif
    }
}

// MARK: - Dispatch gate

@MainActor
final class DispatchGateTests: XCTestCase {

    private var savedMode: DispatchPriorityMode!
    private var savedLoading: Set<UUID> = []

    override func setUp() async throws {
        try await super.setUp()
        savedMode = DispatchGate.shared.mode
        savedLoading = DispatchGate.shared.loadingConversations
        DispatchGate.shared.loadingConversations = []
    }

    override func tearDown() async throws {
        DispatchGate.shared.mode = savedMode
        DispatchGate.shared.loadingConversations = savedLoading
        try await super.tearDown()
    }

    func testModePersistsToDefaults() {
        DispatchGate.shared.mode = .always
        XCTAssertEqual(UserDefaults.standard.string(forKey: DispatchGate.modeDefaultsKey), "always")
        DispatchGate.shared.mode = .machineIdle
        XCTAssertEqual(UserDefaults.standard.string(forKey: DispatchGate.modeDefaultsKey), "machineIdle")
    }

    func testAlwaysModeRunsDispatchEvenWhileTheLocalUserIsPrompting() {
        DispatchGate.shared.mode = .always
        DispatchGate.shared.loadingConversations = [UUID()]
        XCTAssertTrue(DispatchGate.shared.localUserBusy)
        XCTAssertTrue(DispatchGate.shared.allowsDispatchWork())
    }

    func testUserIdleModeHoldsDispatchWhileLocalUserIsPrompting() {
        DispatchGate.shared.mode = .userIdle
        XCTAssertTrue(DispatchGate.shared.allowsDispatchWork(), "idle machine serves the queue")
        DispatchGate.shared.loadingConversations = [UUID()]
        XCTAssertFalse(DispatchGate.shared.allowsDispatchWork(), "the person at the keyboard goes first")
        DispatchGate.shared.loadingConversations = []
        XCTAssertTrue(DispatchGate.shared.allowsDispatchWork())
    }

    func testMachineIdleModeAlsoHoldsForLocalPrompting() {
        DispatchGate.shared.mode = .machineIdle
        DispatchGate.shared.loadingConversations = [UUID()]
        XCTAssertFalse(DispatchGate.shared.allowsDispatchWork())
        #if !os(macOS)
        DispatchGate.shared.loadingConversations = []
        XCTAssertTrue(DispatchGate.shared.allowsDispatchWork(), "no input-idle signal off the Mac: behaves like userIdle")
        #endif
    }

    func testEveryModeHasLocalizedLabelAndHelp() {
        for mode in DispatchPriorityMode.allCases {
            XCTAssertFalse(mode.label.isEmpty)
            XCTAssertFalse(mode.help.isEmpty)
        }
        XCTAssertTrue(DispatchPriorityMode.machineIdle.help.contains("\(Int(DispatchGate.machineIdleThreshold / 60))"))
    }
}
