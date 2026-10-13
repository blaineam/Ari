//
//  DispatchQueueBannerLogicTests.swift
//  AriTests
//
//  The remote-dispatch banner above the composer: how far a batch has got
//  (read from the POSITION of the members this device can see, never from a
//  count), the one-line remote progress label, the floor that keeps the
//  completed count from moving backwards, and the banner as hosted in a
//  window against a seeded queue.
//

import XCTest
import SwiftUI
@testable import Ari

@MainActor
final class DispatchQueueBannerLogicTests: XCTestCase {

    private func member(_ index: Int?, _ status: QueuedPrompt.PromptStatus) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: "p\(index ?? 0)")
        p.status = status
        p.batchIndex = index
        return p
    }

    // MARK: progress(through:)

    func testNoVisibleMembersMeansNothingIsDone() {
        XCTAssertEqual(DispatchQueueBannerView.progress(through: []), 0)
    }

    func testQueuedMembersSayNothingAboutPosition() {
        let members = [member(5, .queued), member(6, .queued), member(7, .queued)]
        XCTAssertEqual(DispatchQueueBannerView.progress(through: members), 0,
                       "a queued member could be any of those still waiting")
    }

    func testAFinishedMemberFixesThePositionOfTheWholeBatch() {
        // Index 4 finished means four are done, whatever else is invisible.
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(4, .completed)]), 4)
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(4, .failed)]), 4)
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(4, .cancelled)]), 4)
    }

    func testAnInFlightMemberMeansTheOnesBeforeItAreDone() {
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(3, .processing)]), 2)
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(3, .assigned)]), 2)
    }

    func testTheFurthestVisibleMemberWins() {
        let members = [member(2, .completed), member(5, .processing), member(6, .queued), member(1, .completed)]
        XCTAssertEqual(DispatchQueueBannerView.progress(through: members), 4)
    }

    func testMembersWithoutABatchIndexAreIgnoredAndTheResultNeverGoesNegative() {
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(nil, .completed)]), 0)
        XCTAssertEqual(DispatchQueueBannerView.progress(through: [member(1, .processing)]), 0,
                       "the first member in flight means none are done, not -1")
    }

    // MARK: remoteProgressLabel

    private func payload(stage: String, step: Int = 0, total: Int = 0, eta: TimeInterval? = nil) -> ImageProgressPayload {
        ImageProgressPayload(conversationID: UUID(), stage: stage, step: step, totalSteps: total,
                             fractionCompleted: 0, estimatedTimeRemaining: eta, previewJPEG: nil,
                             updatedAt: Date(), isFinished: false)
    }

    private var banner: DispatchQueueBannerView {
        DispatchQueueBannerView(conversationID: nil, isRemoteCodeSessionBarVisible: false)
    }

    func testLabelNamesTheStageWithStepsAndEta() {
        let label = banner.remoteProgressLabel(payload(stage: "sampling", step: 6, total: 20, eta: 34))
        XCTAssertTrue(label.hasPrefix("Generating 6/20"), label)
        XCTAssertTrue(label.contains("left"), label)
    }

    func testLabelClampsTheStepToTheTotal() {
        XCTAssertEqual(banner.remoteProgressLabel(payload(stage: "sampling", step: 25, total: 20)),
                       "Generating 20/20")
    }

    func testLabelSkipsStepsWhenNoneAreReportedAndTinyEtas() {
        XCTAssertEqual(banner.remoteProgressLabel(payload(stage: "sampling", step: 0, total: 20, eta: 0.2)),
                       "Generating")
        XCTAssertEqual(banner.remoteProgressLabel(payload(stage: "decoding")), "Decoding")
    }

    func testAnUnknownStageIsCapitalisedRatherThanDropped() {
        XCTAssertEqual(banner.remoteProgressLabel(payload(stage: "warming")), "Warming")
    }

    // MARK: BatchProgressFloor

    func testTheFloorHoldsTheHighWaterMarkWithinOneSetOfBatches() {
        let floor = BatchProgressFloor.shared
        let conversation = UUID()
        let batches: Set<UUID> = [UUID(), UUID()]
        XCTAssertEqual(floor.raise(3, for: conversation, batches: batches), 3)
        XCTAssertEqual(floor.raise(2, for: conversation, batches: batches), 3, "never moves backwards")
        XCTAssertEqual(floor.raise(7, for: conversation, batches: batches), 7)
        XCTAssertEqual(floor.raise(5, for: conversation, batches: batches), 7)
    }

    func testANewSetOfBatchesStartsAFreshCount() {
        let floor = BatchProgressFloor.shared
        let conversation = UUID()
        let first: Set<UUID> = [UUID()]
        XCTAssertEqual(floor.raise(9, for: conversation, batches: first), 9)
        XCTAssertEqual(floor.raise(1, for: conversation, batches: [UUID()]), 1,
                       "starting new work must not inherit the previous run's mark")
    }

    func testFloorsAreScopedPerConversation() {
        let floor = BatchProgressFloor.shared
        let batches: Set<UUID> = [UUID()]
        let a = UUID(), b = UUID()
        XCTAssertEqual(floor.raise(8, for: a, batches: batches), 8)
        XCTAssertEqual(floor.raise(2, for: b, batches: batches), 2)
    }

    // MARK: Hosted banner

    private var processor: DispatchQueueProcessor { DispatchQueueProcessor.shared }
    private var savedQueue: [QueuedPrompt] = []

    override func setUp() async throws {
        try await super.setUp()
        savedQueue = processor.queueItems
    }

    override func tearDown() async throws {
        processor.queueItems = savedQueue
        try await super.tearDown()
    }

    private func queued(_ conversation: UUID, status: QueuedPrompt.PromptStatus = .queued,
                        batch: UUID? = nil, index: Int? = nil, total: Int? = nil) -> QueuedPrompt {
        var p = QueuedPrompt(prompt: "draw")
        p.status = status
        p.conversationID = conversation
        p.batchID = batch
        p.batchIndex = index
        p.batchTotal = total
        p.assignedDeviceID = status == .processing || status == .assigned ? "other-device" : nil
        return p
    }

    func testNothingRendersWithoutAConversation() async throws {
        processor.queueItems = [queued(UUID())]
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: nil, isRemoteCodeSessionBarVisible: false)))
        await host.settle()
        XCTAssertLessThan(host.fittingSize().height, 2, "no conversation means no banner")
    }

    func testNothingRendersWhileTheRemoteCodeSessionBarIsUp() async throws {
        let conversation = UUID()
        processor.queueItems = [queued(conversation)]
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: conversation, isRemoteCodeSessionBarVisible: true)))
        await host.settle()
        XCTAssertLessThan(host.fittingSize().height, 2)
    }

    func testQueuedPromptsDrawTheBannerForTheirConversationOnly() async throws {
        let mine = UUID()
        processor.queueItems = [queued(mine), queued(mine), queued(UUID())]
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: mine, isRemoteCodeSessionBarVisible: false)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 20, "two queued prompts draw the bar")

        let other = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: UUID(), isRemoteCodeSessionBarVisible: false)))
        await other.settle()
        XCTAssertLessThan(other.fittingSize().height, 2, "someone else's queue is not shown here")
    }

    func testACancelledPromptDoesNotKeepTheBannerAlive() async throws {
        let conversation = UUID()
        var p = queued(conversation)
        p.cancelRequested = true
        processor.queueItems = [p]
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: conversation, isRemoteCodeSessionBarVisible: false)))
        await host.settle()
        XCTAssertLessThan(host.fittingSize().height, 2)
    }

    func testABatchInFlightRendersItsProgress() async throws {
        let conversation = UUID()
        let batch = UUID()
        processor.queueItems = [
            queued(conversation, status: .completed, batch: batch, index: 1, total: 4),
            queued(conversation, status: .processing, batch: batch, index: 2, total: 4),
            queued(conversation, batch: batch, index: 3, total: 4),
            queued(conversation, batch: batch, index: 4, total: 4),
        ]
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: conversation, isRemoteCodeSessionBarVisible: false)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 20)
        if !host.accessibilityStrings().isEmpty {
            XCTAssertTrue(host.hasText("Remote: 1/4"), "\(host.accessibilityStrings())")
        }
    }

    func testAPausedBatchAndASingleProcessingPromptRender() async throws {
        let conversation = UUID()
        var paused = queued(conversation)
        paused.pauseRequested = true
        processor.queueItems = [paused]
        let pausedHost = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: conversation, isRemoteCodeSessionBarVisible: false)))
        await pausedHost.settle()
        XCTAssertGreaterThan(pausedHost.fittingSize().height, 20)

        let single = UUID()
        processor.queueItems = [queued(single, status: .processing)]
        let singleHost = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: single, isRemoteCodeSessionBarVisible: false)))
        await singleHost.settle()
        XCTAssertGreaterThan(singleHost.fittingSize().height, 20)
    }

    func testRemoteImageProgressAddsAStatusLineUnderTheCount() async throws {
        let conversation = UUID()
        processor.queueItems = [queued(conversation, status: .processing)]
        ImageProgressSync.shared.apply(ImageProgressPayload(
            conversationID: conversation, stage: "sampling", step: 6, totalSteps: 20,
            fractionCompleted: 0.3, estimatedTimeRemaining: 34, previewJPEG: nil,
            updatedAt: Date(), isFinished: false))
        defer { ImageProgressSync.shared.clear(conversationID: conversation) }
        let host = try XCTUnwrap(ChatUIHost(DispatchQueueBannerView(conversationID: conversation, isRemoteCodeSessionBarVisible: false)))
        await host.settle()
        if !host.accessibilityStrings().isEmpty {
            XCTAssertTrue(host.hasText("Generating 6/20"), "\(host.accessibilityStrings())")
        }
        XCTAssertGreaterThan(host.fittingSize().height, 30)
    }
}
