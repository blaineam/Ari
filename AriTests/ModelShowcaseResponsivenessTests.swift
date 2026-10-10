//
//  ModelShowcaseResponsivenessTests.swift
//  AriTests
//
//  "What each tool does" still locked up the app on 7.1.0 (builds 725–731)
//  once its first demo had a result — after the video pipeline had already
//  been moved off the main thread (VideoPipelineResponsivenessTests). The
//  before/after picture's "After" label called SwiftUI's `View.tag(_:)`
//  instead of its own helper and nested itself forever; against that code
//  this test never finishes (the host dies with "exhausted data space"). It hosts the
//  real sheet in a window, has the showcase's own runner do its first two
//  demos (both use the inpainting model) the way it does when their cards come
//  on screen, and fails if the main thread itself ever spends more than
//  200 ms of CPU between two heartbeats — through the model load, the
//  predictions, writing the results and drawing them into the cards.
//
//  The 200 ms limit is on the main thread's own CPU time, not on wall-clock
//  gaps. A wall-clock gap also counts every moment the scheduler gave the
//  main thread's core to some other process, so on a loaded machine (the
//  2026-10-09 coverage run measured 0.84 s with a load average above 150) it
//  failed with nothing on the main thread at all. CPU time charged to the
//  main thread between two ticks is what work *on* the main thread costs,
//  whatever else the machine is doing. Wall-clock gaps are still checked, but
//  only against a hang (5 s), which no amount of scheduling delay reaches.
//
//  It needs the inpainting model. The first run downloads it (about 200 MB)
//  into the simulator's container, where later runs find it; without a
//  network the test is skipped rather than failed. MLX is not involved: the
//  inpainter is Core ML, which runs on the CPU in the simulator.
//

#if os(iOS)
import XCTest
import CoreML
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class ModelShowcaseResponsivenessTests: XCTestCase {

    /// Main-thread CPU time allowed between two heartbeats.
    private let longestAllowedStall: TimeInterval = 0.2
    /// Wall-clock gap that means the main thread hung, not that it waited
    /// its turn on a busy machine.
    private let longestAllowedHang: TimeInterval = 5
    private var firstTwo: [ShowcaseDemo] { Array(ShowcaseDemo.all.prefix(2)) }

    func testTheFirstTwoDemosRunWithoutStallingTheMainThread() async throws {
        let ids = firstTwo.map(\.id)
        XCTAssertEqual(ids, ["remove-object", "repair-damage"],
                       "the sheet's first two demos changed; check this test still covers the inpainter")

        let inpainter = MediaModelCatalog.inpainter
        if !MediaModelStore.shared.isInstalled(inpainter) {
            do {
                try await MediaModelStore.shared.install(inpainter)
            } catch {
                throw XCTSkip("couldn't download \(inpainter.displayName): \(error.localizedDescription)")
            }
        }

        let showcase = ModelShowcase.shared
        showcase.cancelAll()
        try await waitUntil(timeout: 120) { showcase.running == nil }

        // The sheet as people see it: hosted in a window and rendering.
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("the test host has no window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: ModelShowcaseView())
        window.makeKeyAndVisible()
        defer {
            showcase.cancelAll()
            window.isHidden = true
            window.rootViewController = nil
        }

        // Its cards may already have started their demos on appearing. Stop
        // them, forget every result, and let the first layout settle: hosting
        // the sheet is not what is being measured.
        try await Task.sleep(nanoseconds: 500_000_000)
        showcase.cancelAll()
        try await waitUntil(timeout: 120) { showcase.running == nil }
        showcase.reset()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let heartbeat = Heartbeat()
        heartbeat.start()
        let started = Date()

        // What the cards do when they come on screen.
        for demo in firstTwo { showcase.cardAppeared(demo) }
        XCTAssertEqual([showcase.running].compactMap { $0 } + showcase.queued, ids,
                       "both demos should be lined up, in order")

        var sawSecondWaiting = false
        try await waitUntil(timeout: 600) {
            if showcase.running == ids[0], showcase.queued == [ids[1]] { sawSecondWaiting = true }
            return ids.allSatisfy { showcase.outcomes[$0] != nil } && showcase.running == nil
        }
        // A moment more for the cards to load and draw their results.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let elapsed = Date().timeIntervalSince(started)
        heartbeat.stop()

        XCTAssertTrue(sawSecondWaiting, "the second demo should wait for the first, not run beside it")
        for id in ids {
            guard case .done = showcase.outcomes[id] else {
                return XCTFail("\(id) didn't finish: \(String(describing: showcase.outcomes[id]))")
            }
        }
        XCTAssertGreaterThan(heartbeat.ticks, 20, "the heartbeat barely ran")
        XCTAssertLessThan(
            heartbeat.longestBusy, longestAllowedStall,
            "the main thread spent \(heartbeat.longestBusy)s of CPU without yielding during a \(elapsed)s run of the first two demos"
        )
        XCTAssertLessThan(
            heartbeat.longestGap, longestAllowedHang,
            "the main thread didn't tick for \(heartbeat.longestGap)s (\(heartbeat.longestBusy)s of it its own CPU)"
        )
    }

    /// A card that scrolls away takes its automatic demo with it, and closing
    /// the sheet stops what it started.
    func testScrollingAwayAndClosingDropTheQueue() async throws {
        let showcase = ModelShowcase.shared
        showcase.cancelAll()
        XCTAssertTrue(showcase.queued.isEmpty)

        let first = firstTwo[0], second = firstTwo[1]
        showcase.cardAppeared(first)
        showcase.cardAppeared(second)
        // Nothing is downloaded on appearing: without the model, nothing queues.
        if !showcase.isReady(second) {
            XCTAssertFalse(showcase.queued.contains(second.id))
        }
        showcase.cardDisappeared(second)
        XCTAssertFalse(showcase.queued.contains(second.id), "a card that scrolled away left its demo queued")

        showcase.cancelAll()
        XCTAssertTrue(showcase.queued.isEmpty)
        try await waitUntil(timeout: 120) { showcase.running == nil }
        if case .failed = showcase.outcomes[first.id] {
            XCTFail("a cancelled demo must not be recorded as a failure")
        }
    }

    /// Download progress is coalesced: a 200 MB model reports thousands of
    /// times, and every report used to re-render the whole sheet.
    func testDownloadProgressIsCoalesced() {
        var throttle = DownloadProgressThrottle()
        var published = 0
        let start = Date()
        for step in 0...10_000 {
            if throttle.shouldPublish(Double(step) / 10_000, now: start.addingTimeInterval(Double(step) * 0.0001)) {
                published += 1
            }
        }
        XCTAssertLessThan(published, 120, "every tiny step reached the main thread")
        XCTAssertGreaterThan(published, 5, "progress stopped moving")
        XCTAssertTrue(throttle.shouldPublish(1, now: start.addingTimeInterval(1.0001)), "the final 100% must always land")
    }

    /// The stall measure itself: main-thread work shows up as CPU time
    /// between ticks; time the main thread merely spent waiting does not.
    func testTheHeartbeatChargesWorkOnTheMainThreadButNotIdleTicks() async {
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }
        await ticks(of: heartbeat, reach: 3)
        XCTAssertLessThan(heartbeat.longestBusy, 0.2, "an idle main thread is never charged a stall")

        // Spinning on the main thread: a real stall, charged in full.
        let before = heartbeat.ticks
        let start = Heartbeat.threadCPUTime()
        var spins = 0
        while Heartbeat.threadCPUTime() - start < 0.3 { spins += 1 }
        XCTAssertGreaterThan(spins, 0)
        await ticks(of: heartbeat, reach: before + 1)
        XCTAssertGreaterThanOrEqual(heartbeat.longestBusy, 0.29, "the spin is charged to the main thread")
        XCTAssertGreaterThanOrEqual(heartbeat.longestGap, heartbeat.longestBusy - 0.001,
                                    "a wall-clock gap is never shorter than the CPU spent in it")
    }

    /// Lets the main actor run until the heartbeat has ticked `count` times.
    private func ticks(of heartbeat: Heartbeat, reach count: Int) async {
        while heartbeat.ticks < count { await Task.yield() }
    }

    // MARK: Helpers

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out after \(timeout)s") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Ticks on the main actor and remembers, between two ticks, the longest
    /// wall-clock wait and the most CPU the main thread itself used.
    @MainActor
    final class Heartbeat {
        private(set) var ticks = 0
        private(set) var longestGap: TimeInterval = 0
        private(set) var longestBusy: TimeInterval = 0
        private var task: Task<Void, Never>?

        /// CPU time used so far by the calling thread — the main thread, when
        /// read from a tick.
        nonisolated static func threadCPUTime() -> TimeInterval {
            TimeInterval(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
        }

        func start() {
            var last = Date()
            var lastCPU = Self.threadCPUTime()
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    let now = Date()
                    let cpu = Self.threadCPUTime()
                    guard let self else { return }
                    self.ticks += 1
                    self.longestGap = max(self.longestGap, now.timeIntervalSince(last))
                    self.longestBusy = max(self.longestBusy, cpu - lastCPU)
                    last = now
                    lastCPU = cpu
                }
            }
        }

        func stop() { task?.cancel() }
    }
}
#endif
