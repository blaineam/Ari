//
//  GenerationProgressTests.swift
//  AriTests
//
//  The live preview, step count and ETA shown while a picture is made on the
//  device (or on the Mac, for the device that dispatched it): the latent's
//  colour projection, the time estimate, and the throttle on what is sent to
//  another device.
//

import XCTest
import CheckpointKit
@testable import Ari

final class GenerationProgressTests: XCTestCase {

    // MARK: Latent preview

    func testAZeroLatentProjectsToTheBias() {
        let latent = [Float](repeating: 0, count: 2 * 2 * 4)
        let xl = LatentPreview.rgb(latent: latent, width: 2, height: 2, family: .sdxl)
        XCTAssertEqual(xl.count, 12)
        // (bias + 1) × 127.5, rounded.
        XCTAssertEqual(Array(xl.prefix(3)), [141, 125, 127])
        let sd = LatentPreview.rgb(latent: latent, width: 2, height: 2, family: .sd15)
        XCTAssertEqual(Array(sd.prefix(3)), [128, 128, 128])
    }

    func testBothLatentLayoutsGiveTheSamePicture() {
        // 3×2 latent with distinct values in each channel.
        let width = 3, height = 2, pixels = 6
        var nhwc = [Float](repeating: 0, count: pixels * 4)
        var nchw = [Float](repeating: 0, count: pixels * 4)
        for p in 0..<pixels {
            for c in 0..<4 {
                let v = Float(p) * 0.1 - Float(c) * 0.3
                nhwc[p * 4 + c] = v
                nchw[c * pixels + p] = v
            }
        }
        XCTAssertEqual(
            LatentPreview.rgb(latent: nhwc, width: width, height: height, family: .sdxl, channelsLast: true),
            LatentPreview.rgb(latent: nchw, width: width, height: height, family: .sdxl, channelsLast: false)
        )
    }

    func testTheProjectionFollowsTheFactorsAndClamps() {
        // Channel 0 alone, strongly positive: SDXL's first row is all
        // positive, so every colour saturates.
        let bright = LatentPreview.rgb(latent: [10, 0, 0, 0], width: 1, height: 1, family: .sdxl)
        XCTAssertEqual(bright, [255, 255, 255])
        let dark = LatentPreview.rgb(latent: [-10, 0, 0, 0], width: 1, height: 1, family: .sdxl)
        XCTAssertEqual(dark, [0, 0, 0])
        // Too short an input yields nothing rather than reading past the end.
        XCTAssertEqual(LatentPreview.rgb(latent: [1, 2, 3], width: 1, height: 1, family: .sd15), [])
    }

    func testAPreviewImageIsMadeFromTheProjection() throws {
        let rgb = LatentPreview.rgb(latent: [Float](repeating: 0.2, count: 8 * 8 * 4), width: 8, height: 8, family: .sdxl)
        let image = try XCTUnwrap(LocalDiffusion.previewImage(rgb: rgb, width: 8, height: 8))
        XCTAssertEqual(image.width, 8)
        XCTAssertNotNil(LocalDiffusion.pngData(image))
        XCTAssertNil(LocalDiffusion.previewImage(rgb: [1, 2], width: 8, height: 8))
    }

    // MARK: ETA

    func testTheFirstStepIsLeftOutAndTheDecodeIsAdded() {
        var estimator = StepTimeEstimator(totalSteps: 10, decodeEstimate: 4)
        XCTAssertNil(estimator.remaining, "no estimate before a step finishes")
        estimator.record(stepDuration: 9)  // text encoding, warm-up
        XCTAssertEqual(estimator.remaining ?? 0, 9 * 9 + 4, accuracy: 1e-9, "only the first step to go on: use it")
        estimator.record(stepDuration: 2)
        estimator.record(stepDuration: 2)
        XCTAssertEqual(estimator.averageStepDuration ?? 0, 2, accuracy: 1e-9, "the slow first step isn't averaged in")
        XCTAssertEqual(estimator.remaining ?? 0, 7 * 2 + 4, accuracy: 1e-9)
        XCTAssertEqual(estimator.fraction, 0.3, accuracy: 1e-9)
    }

    func testTheAverageFollowsRecentSteps() {
        var estimator = StepTimeEstimator(totalSteps: 30, decodeEstimate: 0, window: 3)
        estimator.record(stepDuration: 5)
        for _ in 0..<5 { estimator.record(stepDuration: 1) }
        for _ in 0..<3 { estimator.record(stepDuration: 3) }
        XCTAssertEqual(estimator.averageStepDuration ?? 0, 3, accuracy: 1e-9)
        XCTAssertEqual(estimator.remaining ?? 0, Double(30 - 9) * 3, accuracy: 1e-9)
    }

    func testTheTrackerTimesStepsAndCountsTheDecodeDown() {
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        let tracker = ProgressTracker(totalSteps: 4, decodeEstimate: 3, clock: { now })
        _ = tracker.step(fraction: 0)
        now += 6; _ = tracker.step(fraction: 0.25)    // first step, slow
        now += 2; _ = tracker.step(fraction: 0.5)
        now += 2
        let three = tracker.step(fraction: 0.75)
        XCTAssertEqual(three.step, 3)
        XCTAssertEqual(three.estimatedTimeRemaining ?? 0, 1 * 2 + 3, accuracy: 1e-9)
        XCTAssertFalse(three.isDecoding)

        now += 2
        let done = tracker.step(fraction: 1)
        XCTAssertTrue(done.isDecoding)
        XCTAssertEqual(done.estimatedTimeRemaining ?? 0, 3, accuracy: 1e-9)
        now += 1
        let later = tracker.preview(Data([1]))
        XCTAssertEqual(later.estimatedTimeRemaining ?? 0, 2, accuracy: 1e-9, "the decode counts down")
        XCTAssertEqual(later.previewPNG, Data([1]))
        XCTAssertEqual(tracker.decodeSecondsSinceLastStep() ?? 0, 1, accuracy: 1e-9)
    }

    func testTheOnDeviceStatusLineSaysStepsAndTimeLeft() {
        var progress = DrawThingsProgress()
        progress.isOnDevice = true
        progress.stage = .sampling
        progress.step = 12
        progress.totalSteps = 25
        progress.estimatedTimeRemaining = 30
        let line = LiveGenerationPreview.onDeviceLine(progress)
        XCTAssertTrue(line.contains("12"), line)
        XCTAssertTrue(line.contains("25"), line)
        progress.stage = .decoding
        XCTAssertNotEqual(LiveGenerationPreview.onDeviceLine(progress), line)
    }

    // MARK: Throttle

    func testProgressToAnotherDeviceIsThrottledButTheFinishAlwaysGoes() {
        var throttle = ProgressThrottle(interval: 1)
        var sent: [Double] = []
        // A step every 0.3 s for 3 s, then the finish 0.1 s after the last.
        for tick in stride(from: 0.0, through: 3.0, by: 0.3) where throttle.shouldEmit(at: tick) {
            sent.append(tick)
        }
        XCTAssertEqual(sent.count, 3, "\(sent)")
        for (a, b) in zip(sent, sent.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b - a, 1 - 1e-9)
        }
        XCTAssertTrue(throttle.shouldEmit(at: 3.1, force: true), "a finish is never dropped")
        throttle.reset()
        XCTAssertTrue(throttle.shouldEmit(at: 3.15))
    }
}
