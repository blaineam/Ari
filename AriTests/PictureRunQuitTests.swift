//
//  PictureRunQuitTests.swift
//  AriTests
//
//  Quitting during an on-device picture run crashed the app: the picture model
//  runs MLX on a background thread, nothing told the quit path it was there, and
//  `exit()` tore Metal down under it. The quit path decides from this tracker.
//

import XCTest
@testable import Ari

final class PictureRunQuitTests: XCTestCase {

    func testARunningPictureIsVisibleToTheQuitPath() {
        let tracker = ActiveBotTracker.shared
        XCTAssertFalse(tracker.isDiffusionRunning)

        tracker.diffusionStarted()
        XCTAssertTrue(tracker.isDiffusionRunning)

        tracker.diffusionFinished()
        XCTAssertFalse(tracker.isDiffusionRunning)
    }

    func testOverlappingRunsAreCountedNotFlagged() {
        let tracker = ActiveBotTracker.shared
        tracker.diffusionStarted()
        tracker.diffusionStarted()
        tracker.diffusionFinished()
        XCTAssertTrue(tracker.isDiffusionRunning, "one run is still going")
        tracker.diffusionFinished()
        XCTAssertFalse(tracker.isDiffusionRunning)
    }

    func testAPictureRunLeavesAStickyMarkSoTheQuitSkipsMetalTeardown() {
        let tracker = ActiveBotTracker.shared
        tracker.diffusionStarted()
        tracker.diffusionFinished()
        XCTAssertTrue(tracker.hasEverRunDiffusion)
    }

    func testFinishingMoreThanStartedNeverGoesNegative() {
        let tracker = ActiveBotTracker.shared
        tracker.diffusionFinished()
        tracker.diffusionFinished()
        tracker.diffusionStarted()
        XCTAssertTrue(tracker.isDiffusionRunning)
        tracker.diffusionFinished()
        XCTAssertFalse(tracker.isDiffusionRunning)
    }
}
