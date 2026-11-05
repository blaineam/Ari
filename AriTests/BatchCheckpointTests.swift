//
//  BatchCheckpointTests.swift
//  AriTests
//
//  A template or repeat run that was interrupted by the app closing used to
//  vanish. These pin what is saved, how it is advanced, and — the part that
//  decides whether a user is helped or annoyed — when a checkpoint is KEPT
//  (interrupted) versus REMOVED (finished, or deliberately stopped).
//

import XCTest
@testable import Ari

final class BatchCheckpointTests: XCTestCase {

    private var directory: URL!
    private var store: BatchCheckpointStore!
    private let conversation = UUID()

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BatchCheckpointTests-\(UUID().uuidString)", isDirectory: true)
        // A stand-in cipher: reversible, and not JSON, so a sealed file is recognisable.
        store = BatchCheckpointStore(
            directory: directory,
            encrypt: { Data($0.reversed()) + Data("SEALED".utf8) },
            decrypt: { data in
                guard data.suffix(6) == Data("SEALED".utf8) else { throw CocoaError(.coderReadCorrupt) }
                return Data(data.dropLast(6).reversed())
            }
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func list(prompts: [String] = ["a", "b", "c", "d"], completed: Int = 0, isPrivate: Bool = false) -> PendingBatch {
        PendingBatch(conversationID: conversation, kind: .templateList, isPrivate: isPrivate,
                     prompts: prompts, total: prompts.count, completed: completed,
                     negativePrompt: "blurry", originalText: "templated: {a,b}")
    }

    // MARK: - Saving and loading

    func testEveryKindOfBatchSurvivesASaveAndLoad() {
        let kinds: [PendingBatch] = [
            list(),
            PendingBatch(conversationID: conversation, kind: .templateLazy, isPrivate: false,
                         template: "{a,b}{c,d}", total: 0, completed: 5),
            PendingBatch(conversationID: conversation, kind: .repeatPrompt, isPrivate: false,
                         repeatMessage: "a tiger", repeatAsImageGeneration: true, total: 50, completed: 12),
        ]
        for batch in kinds {
            store.begin(batch)
            let loaded = store.load(conversationID: conversation)
            XCTAssertEqual(loaded, batch, "\(batch.kind) must round-trip exactly")
        }
    }

    func testAConversationWithNoBatchLoadsNothing() {
        XCTAssertNil(store.load(conversationID: UUID()))
    }

    func testProgressAdvancesAsItemsFinish() {
        store.begin(list())
        store.markCompleted(conversationID: conversation, completed: 1)
        store.markCompleted(conversationID: conversation, completed: 2)
        XCTAssertEqual(store.load(conversationID: conversation)?.completed, 2)
    }

    func testProgressNeverGoesBackwards() {
        store.begin(list())
        store.markCompleted(conversationID: conversation, completed: 3)
        store.markCompleted(conversationID: conversation, completed: 1)
        XCTAssertEqual(store.load(conversationID: conversation)?.completed, 3,
                       "a late, stale update must not rewind the batch")
    }

    func testMarkingProgressWithNoBatchDoesNothing() {
        store.markCompleted(conversationID: conversation, completed: 4)
        XCTAssertNil(store.load(conversationID: conversation))
    }

    func testStartingAgainReplacesTheEarlierBatch() {
        store.begin(list(prompts: ["old"]))
        store.begin(list(prompts: ["new 1", "new 2"]))
        XCTAssertEqual(store.load(conversationID: conversation)?.prompts, ["new 1", "new 2"])
    }

    func testBatchesAreKeptPerConversation() {
        let other = UUID()
        store.begin(list())
        var theirs = list(prompts: ["x"])
        theirs.conversationID = other
        store.begin(theirs)
        store.clear(conversationID: conversation)
        XCTAssertNil(store.load(conversationID: conversation))
        XCTAssertEqual(store.load(conversationID: other)?.prompts, ["x"])
    }

    // MARK: - Keep or clear

    func testFinishingOrBeingStoppedEndsTheBatchButAnInterruptionKeepsIt() {
        // ran to the end
        XCTAssertFalse(BatchCheckpointPolicy.shouldKeep(ranToEnd: true, userStopped: false))
        XCTAssertFalse(BatchCheckpointPolicy.shouldKeep(ranToEnd: true, userStopped: true))
        // the user pressed Stop
        XCTAssertFalse(BatchCheckpointPolicy.shouldKeep(ranToEnd: false, userStopped: true))
        // the app closed / backgrounded / a prompt was refused
        XCTAssertTrue(BatchCheckpointPolicy.shouldKeep(ranToEnd: false, userStopped: false))
    }

    func testFinishRemovesTheCheckpointOnlyWhenTheBatchIsOver() {
        store.begin(list(completed: 2))
        store.finish(conversationID: conversation, ranToEnd: false, userStopped: false)
        XCTAssertNotNil(store.load(conversationID: conversation), "an interrupted run stays resumable")

        store.finish(conversationID: conversation, ranToEnd: false, userStopped: true)
        XCTAssertNil(store.load(conversationID: conversation), "a deliberate Stop ends it")

        store.begin(list(completed: 4))
        store.finish(conversationID: conversation, ranToEnd: true, userStopped: false)
        XCTAssertNil(store.load(conversationID: conversation), "a finished run leaves nothing behind")
    }

    // MARK: - What can be resumed

    func testOnlyABatchWithWorkLeftIsResumable() {
        XCTAssertTrue(list(completed: 3).isResumable)
        XCTAssertFalse(list(completed: 4).isResumable, "all four ran")
        XCTAssertTrue(PendingBatch(conversationID: conversation, kind: .repeatPrompt, isPrivate: false,
                                   repeatMessage: "hi", total: 10, completed: 9).isResumable)
        XCTAssertFalse(PendingBatch(conversationID: conversation, kind: .repeatPrompt, isPrivate: false,
                                    repeatMessage: "hi", total: 10, completed: 10).isResumable)
        XCTAssertFalse(PendingBatch(conversationID: conversation, kind: .repeatPrompt, isPrivate: false,
                                    repeatMessage: nil, total: 10, completed: 1).isResumable)
        XCTAssertTrue(PendingBatch(conversationID: conversation, kind: .templateLazy, isPrivate: false,
                                   template: "{a,b}", total: 0, completed: 7).isResumable)
        XCTAssertFalse(PendingBatch(conversationID: conversation, kind: .templateLazy, isPrivate: false,
                                    template: nil, total: 0, completed: 7).isResumable)
    }

    // MARK: - Private conversations

    private func fileBytes() throws -> Data {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try Data(contentsOf: try XCTUnwrap(files.first { $0.pathExtension == "batch" }))
    }

    func testAPrivateConversationsPromptsAreNotWrittenInTheClear() throws {
        store.begin(list(prompts: ["secret prompt one", "secret prompt two"], isPrivate: true))
        let raw = try fileBytes()
        XCTAssertNil(try? JSONSerialization.jsonObject(with: raw), "a sealed checkpoint is not readable JSON")
        XCTAssertNil(String(data: raw, encoding: .utf8)?.range(of: "secret prompt"))
        // …and still comes back.
        XCTAssertEqual(store.load(conversationID: conversation)?.prompts, ["secret prompt one", "secret prompt two"])
    }

    func testARegularConversationsCheckpointIsPlainJSON() throws {
        store.begin(list(prompts: ["visible"]))
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: try fileBytes()))
    }

    func testProgressOnAPrivateBatchStaysSealed() throws {
        store.begin(list(isPrivate: true))
        store.markCompleted(conversationID: conversation, completed: 2)
        XCTAssertNil(try? JSONSerialization.jsonObject(with: try fileBytes()))
        XCTAssertEqual(store.load(conversationID: conversation)?.completed, 2)
    }

    func testAnUnreadableFileIsIgnoredNotACrash() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a checkpoint".utf8).write(to: directory.appendingPathComponent("\(conversation.uuidString).batch"))
        XCTAssertNil(store.load(conversationID: conversation))
    }

    // MARK: - Stacked prompts

    func testStackedPromptsSurviveAndEmptyingTheStackRemovesTheFile() {
        let items = [BatchCheckpointStore.StackedPrompt(id: UUID(), text: "first"),
                     BatchCheckpointStore.StackedPrompt(id: UUID(), text: "second")]
        store.saveStacked(items, conversationID: conversation, isPrivate: false)
        XCTAssertEqual(store.loadStacked(conversationID: conversation), items)

        store.saveStacked([], conversationID: conversation, isPrivate: false)
        XCTAssertEqual(store.loadStacked(conversationID: conversation), [])
    }

    func testAPrivateConversationsStackedPromptsAreSealedToo() throws {
        let items = [BatchCheckpointStore.StackedPrompt(id: UUID(), text: "private words")]
        store.saveStacked(items, conversationID: conversation, isPrivate: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let raw = try Data(contentsOf: try XCTUnwrap(files.first { $0.pathExtension == "stacked" }))
        XCTAssertNil(String(data: raw, encoding: .utf8)?.range(of: "private words"))
        XCTAssertEqual(store.loadStacked(conversationID: conversation), items)
    }

    // MARK: - Housekeeping

    func testPruningRemovesBatchesOfDeletedConversations() {
        let gone = UUID()
        store.begin(list())
        var orphan = list(prompts: ["x"]); orphan.conversationID = gone
        store.begin(orphan)
        store.prune(keeping: [conversation])
        XCTAssertNotNil(store.load(conversationID: conversation))
        XCTAssertNil(store.load(conversationID: gone))
    }
}
