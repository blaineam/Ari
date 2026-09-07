//
//  LocalRunSchedulerTests.swift
//  AriTests
//
//  The rotation has to be provably fair: one prompt per conversation per cycle,
//  newcomers served within a cycle, and an ETA that counts other conversations'
//  turns rather than just its own remaining runs.
//

import XCTest
@testable import Ari

@MainActor
final class LocalRunSchedulerTests: XCTestCase {

    private var scheduler: LocalRunScheduler { LocalRunScheduler.shared }

    private let alpha = UUID()
    private let beta = UUID()
    private let gamma = UUID()

    // The scheduler is a singleton, so without a full reset one test's learned
    // run duration skews the next one's ETA.
    override func setUp() async throws {
        scheduler.resetForTesting()
    }

    override func tearDown() async throws {
        scheduler.resetForTesting()
    }

    func testCloudProvidersAreNotSerialized() async {
        XCTAssertFalse(LocalRunScheduler.isSerialized(.openai))
        XCTAssertFalse(LocalRunScheduler.isSerialized(.anthropic))
        XCTAssertTrue(LocalRunScheduler.isSerialized(.ollama))
        XCTAssertTrue(LocalRunScheduler.isSerialized(.drawThings))
        XCTAssertTrue(LocalRunScheduler.isSerialized(.local))

        // A cloud acquire must not block even with nobody releasing.
        await scheduler.acquire(provider: .openai, conversationID: alpha)
        await scheduler.acquire(provider: .openai, conversationID: beta)
    }

    func testFirstCallerRunsImmediately() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        XCTAssertTrue(scheduler.status(provider: .ollama, conversationID: alpha).isRunning)
        scheduler.release(provider: .ollama, conversationID: alpha)
    }

    /// The core of the request: two conversations each queueing several prompts
    /// must alternate, not drain one queue and then the other.
    func testTurnsAlternateBetweenConversations() async {
        var order: [String] = []

        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        order.append("a")

        // Both queue up more work while alpha holds the slot.
        let betaRuns = Task { @MainActor in
            for _ in 0..<3 {
                await self.scheduler.acquire(provider: .ollama, conversationID: self.beta)
                order.append("b")
                self.scheduler.release(provider: .ollama, conversationID: self.beta)
            }
        }
        let alphaRuns = Task { @MainActor in
            for _ in 0..<2 {
                await self.scheduler.acquire(provider: .ollama, conversationID: self.alpha)
                order.append("a")
                self.scheduler.release(provider: .ollama, conversationID: self.alpha)
            }
        }

        // Let both tasks park in the waiting list before the first release.
        try? await Task.sleep(nanoseconds: 50_000_000)
        scheduler.release(provider: .ollama, conversationID: alpha)

        _ = await betaRuns.value
        _ = await alphaRuns.value

        XCTAssertEqual(order.count, 6)
        // No conversation may take two turns back to back while the other waits.
        let contested = order.prefix(4)
        for (index, tag) in contested.enumerated() where index > 0 {
            if index < 4 {
                XCTAssertNotEqual(tag, Array(contested)[index - 1],
                                  "a conversation ran twice in a row: \(order)")
            }
        }
    }

    /// A conversation that shows up late still gets served within one cycle.
    func testNewConversationJoinsTheRotationWithinACycle() async {
        await scheduler.acquire(provider: .drawThings, conversationID: alpha)

        let betaTask = Task { @MainActor in
            await self.scheduler.acquire(provider: .drawThings, conversationID: self.beta)
            self.scheduler.release(provider: .drawThings, conversationID: self.beta)
            return "beta ran"
        }
        try? await Task.sleep(nanoseconds: 30_000_000)

        // gamma arrives after beta is already queued.
        let gammaTask = Task { @MainActor in
            await self.scheduler.acquire(provider: .drawThings, conversationID: self.gamma)
            self.scheduler.release(provider: .drawThings, conversationID: self.gamma)
            return "gamma ran"
        }
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertGreaterThan(scheduler.status(provider: .drawThings, conversationID: gamma).positionInLine, 0)

        scheduler.release(provider: .drawThings, conversationID: alpha)
        let results = await [betaTask.value, gammaTask.value]
        XCTAssertEqual(results.sorted(), ["beta ran", "gamma ran"])
    }

    func testPositionReportsPlaceInLine() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)

        let waiters = Task { @MainActor in
            async let first: Void = self.scheduler.acquire(provider: .ollama, conversationID: self.beta)
            async let second: Void = self.scheduler.acquire(provider: .ollama, conversationID: self.gamma)
            _ = await (first, second)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(scheduler.status(provider: .ollama, conversationID: alpha).isRunning)
        XCTAssertGreaterThan(scheduler.status(provider: .ollama, conversationID: beta).positionInLine, 0)
        XCTAssertGreaterThan(scheduler.status(provider: .ollama, conversationID: gamma).positionInLine, 0)
        XCTAssertGreaterThanOrEqual(scheduler.status(provider: .ollama, conversationID: beta).contenders, 3)

        scheduler.release(provider: .ollama, conversationID: alpha)
        try? await Task.sleep(nanoseconds: 30_000_000)
        // Drain so the task can finish.
        scheduler.release(provider: .ollama, conversationID: beta)
        try? await Task.sleep(nanoseconds: 30_000_000)
        scheduler.release(provider: .ollama, conversationID: gamma)
        _ = await waiters.value
    }

    // MARK: ETA

    func testETAIsNilBeforeAnyRunHasFinished() {
        scheduler.declareRemaining(provider: .ollama, conversationID: alpha, count: 4)
        XCTAssertNil(scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha),
                     "no timing data yet means no number, not a guess")
    }

    func testETACountsOnlyOwnRunsWhenAlone() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        scheduler.declareRemaining(provider: .ollama, conversationID: alpha, count: 4)
        scheduler.release(provider: .ollama, conversationID: alpha, duration: 10)

        // One run recorded at 10s, three left.
        let eta = scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha)
        XCTAssertEqual(try XCTUnwrap(eta), 30, accuracy: 0.001)
    }

    /// The point of the whole exercise: sharing a backend roughly doubles your
    /// wall-clock, and the ETA has to say so.
    func testETAAccountsForOtherConversationsTurns() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        scheduler.declareRemaining(provider: .ollama, conversationID: alpha, count: 4)
        scheduler.declareRemaining(provider: .ollama, conversationID: beta, count: 10)
        scheduler.release(provider: .ollama, conversationID: alpha, duration: 10)

        let alone = 3 * 10.0
        let shared = try? XCTUnwrap(scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha))
        XCTAssertGreaterThan(shared ?? 0, alone,
                             "sharing the backend must lengthen the estimate")
        // 3 of ours left, with beta interleaving a turn between each.
        XCTAssertEqual(shared ?? 0, 60, accuracy: 10)
    }

    func testETAIgnoresConversationsWithNothingQueued() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        scheduler.declareRemaining(provider: .ollama, conversationID: alpha, count: 3)
        scheduler.declareRemaining(provider: .ollama, conversationID: beta, count: 0)
        scheduler.release(provider: .ollama, conversationID: alpha, duration: 10)

        XCTAssertEqual(try XCTUnwrap(scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha)),
                       20, accuracy: 0.001)
    }

    func testForgettingAConversationRemovesItFromEveryoneElsesEstimate() async {
        await scheduler.acquire(provider: .ollama, conversationID: alpha)
        scheduler.declareRemaining(provider: .ollama, conversationID: alpha, count: 3)
        scheduler.declareRemaining(provider: .ollama, conversationID: beta, count: 10)
        scheduler.release(provider: .ollama, conversationID: alpha, duration: 10)

        let shared = scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha) ?? 0
        scheduler.forget(conversationID: beta)
        let alone = scheduler.estimatedCompletion(provider: .ollama, conversationID: alpha) ?? 0

        XCTAssertLessThan(alone, shared)
        XCTAssertEqual(alone, 20, accuracy: 0.001)
    }

    // MARK: - Real batch-loop shapes

    /// Drives the scheduler the way ChatView's template and repeat loops
    /// actually drive it: acquire, run, release, then a GAP before asking
    /// again. The gap is the whole problem — `runBatchPrompt` has to get back
    /// through executeQuery before it can call `acquire`, and a loop with a
    /// shorter turnaround will win every race for a slot that is momentarily
    /// free unless the scheduler makes it yield.
    ///
    /// This is the case the field reports keep describing: one conversation
    /// drains its entire batch while the others never get a turn.
    private func runBatchLoop(
        _ conversationID: UUID,
        tag: String,
        iterations: Int,
        runFor: UInt64,
        gapBeforeNextAcquire: UInt64,
        recordingInto order: Recorder,
        provider: ModelProvider = .local
    ) -> Task<Void, Never> {
        Task { @MainActor in
            for _ in 0..<iterations {
                await self.scheduler.acquire(provider: provider, conversationID: conversationID)
                order.append(tag)
                try? await Task.sleep(nanoseconds: runFor)
                self.scheduler.release(provider: provider, conversationID: conversationID)
                try? await Task.sleep(nanoseconds: gapBeforeNextAcquire)
            }
        }
    }

    /// Collects the order turns were granted in. A class so both loop tasks
    /// append to the same list without tripping exclusivity.
    @MainActor final class Recorder {
        private(set) var turns: [String] = []
        func append(_ tag: String) { turns.append(tag) }
    }

    func testAQuickLoopDoesNotStarveASlowerOne() async {
        let order = Recorder()

        // Both declare their batch up front, exactly as executeTemplatePermutations
        // and repeatPrompt do.
        scheduler.declareRemaining(provider: .local, conversationID: alpha, count: 6)
        scheduler.declareRemaining(provider: .local, conversationID: beta, count: 6)

        // alpha turns around in 5ms; beta needs 60ms. Without a yield rule
        // alpha simply always gets there first.
        let a = runBatchLoop(alpha, tag: "a", iterations: 6,
                             runFor: 20_000_000, gapBeforeNextAcquire: 5_000_000,
                             recordingInto: order)
        let b = runBatchLoop(beta, tag: "b", iterations: 6,
                             runFor: 20_000_000, gapBeforeNextAcquire: 60_000_000,
                             recordingInto: order)
        _ = await a.value
        _ = await b.value

        let turns = order.turns
        XCTAssertEqual(turns.count, 12, "every declared run should have happened: \(turns)")

        // Fairness is about the CONTESTED window — while both still had work.
        // beta should have had roughly half of the first eight turns, never
        // fewer than three.
        let contested = Array(turns.prefix(8))
        let betaTurns = contested.filter { $0 == "b" }.count
        XCTAssertGreaterThanOrEqual(
            betaTurns, 3,
            "beta was starved while it had work queued — turns: \(turns)"
        )
    }

    /// The tail case: a conversation whose declared count has been spent, but
    /// which is still submitting (a lazy template, or a batch that retried),
    /// must not be dropped from everyone else's idea of "has pending work".
    func testUnboundedWorkKeepsItsPlaceInTheRotation() async {
        let order = Recorder()

        scheduler.declareRemaining(provider: .local, conversationID: alpha, count: 6)
        // beta is a lazy template: it cannot know its total up front.
        scheduler.declarePending(provider: .local, conversationID: beta, active: true)

        let a = runBatchLoop(alpha, tag: "a", iterations: 6,
                             runFor: 20_000_000, gapBeforeNextAcquire: 5_000_000,
                             recordingInto: order)
        let b = runBatchLoop(beta, tag: "b", iterations: 6,
                             runFor: 20_000_000, gapBeforeNextAcquire: 60_000_000,
                             recordingInto: order)
        _ = await a.value
        _ = await b.value
        scheduler.declarePending(provider: .local, conversationID: beta, active: false)

        let turns = order.turns
        let contested = Array(turns.prefix(8))
        let betaTurns = contested.filter { $0 == "b" }.count
        XCTAssertGreaterThanOrEqual(
            betaTurns, 3,
            "an unbounded batch was starved — turns: \(turns)"
        )
    }
}
