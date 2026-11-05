//
//  PromptWindowsTests.swift
//  AriTests
//
//  The downloaded Core ML Stable Diffusion models take a fixed 77-position text
//  input, so a long prompt is split into 75-token windows, the U-Net is run once
//  per window, and the guided predictions are averaged. These pin the two pure
//  pieces of that: how a prompt is split, and how the predictions are averaged.
//

import XCTest
import CoreML
@testable import StableDiffusionKit

final class PromptWindowsTests: XCTestCase {

    func testAPromptThatFitsIsOneUnchangedWindow() {
        let ids = Array(1...75)
        XCTAssertEqual(PromptWindows.split(ids, boundaries: [10]), [ids])
        XCTAssertEqual(PromptWindows.split([], boundaries: []), [[]], "an empty prompt is one empty window")
    }

    func testALongPromptIsSplitIntoSeventyFiveTokenWindows() {
        let ids = Array(1...160)
        let windows = PromptWindows.split(ids, boundaries: [])
        XCTAssertEqual(windows.map(\.count), [75, 75, 10])
        XCTAssertEqual(windows.flatMap { $0 }, ids, "nothing is dropped or reordered")
    }

    func testAWindowEndsAfterPunctuationInItsLastTwentyTokens() {
        var ids = Array(1...100)
        ids[70] = 999   // a comma, 5 from the end of the first window
        let windows = PromptWindows.split(ids, boundaries: [999])
        XCTAssertEqual(windows[0].count, 71)
        XCTAssertEqual(windows[0].last, 999)
        XCTAssertEqual(windows.flatMap { $0 }, ids)
    }

    func testPunctuationTooFarBackIsIgnored() {
        var ids = Array(1...100)
        ids[10] = 999
        XCTAssertEqual(PromptWindows.split(ids, boundaries: [999])[0].count, 75)
    }

    func testEveryTokenBeingPunctuationNeverStallsTheSplit() {
        let windows = PromptWindows.split(Array(repeating: 5, count: 300), boundaries: [5])
        XCTAssertTrue(windows.allSatisfy { !$0.isEmpty })
        XCTAssertLessThanOrEqual(windows.count, PromptWindows.maximumWindows)
    }

    func testTheNumberOfWindowsIsCapped() {
        // Each window costs a whole U-Net pass per step, so there is a ceiling.
        let windows = PromptWindows.split(Array(repeating: 1, count: 5_000), boundaries: [])
        XCTAssertEqual(windows.count, PromptWindows.maximumWindows)
        XCTAssertEqual(PromptWindows.maximumWindows, 4)
    }

    // MARK: - Averaging

    private func array(_ values: [Float]) -> MLShapedArray<Float32> {
        MLShapedArray<Float32>(scalars: values, shape: [1, values.count])
    }

    func testPredictionsAreAveragedElementByElement() {
        let averaged = PromptWindows.average([
            [array([1, 2, 3, 4])],
            [array([3, 4, 5, 6])],
        ])
        XCTAssertEqual(averaged.count, 1)
        XCTAssertEqual(averaged[0].scalars, [2, 3, 4, 5])
        XCTAssertEqual(averaged[0].shape, [1, 4])
    }

    func testThreeWindowsAverageToTheirMean() {
        let averaged = PromptWindows.average([
            [array([0, 0])], [array([3, 6])], [array([6, 6])],
        ])
        XCTAssertEqual(averaged[0].scalars, [3, 4])
    }

    func testEachImageInABatchIsAveragedSeparately() {
        let averaged = PromptWindows.average([
            [array([0, 0]), array([10, 10])],
            [array([2, 4]), array([20, 30])],
        ])
        XCTAssertEqual(averaged.count, 2)
        XCTAssertEqual(averaged[0].scalars, [1, 2])
        XCTAssertEqual(averaged[1].scalars, [15, 20])
    }

    func testASinglePredictionIsReturnedUntouched() {
        let one = [array([1, 2, 3])]
        XCTAssertEqual(PromptWindows.average([one])[0].scalars, [1, 2, 3])
        XCTAssertTrue(PromptWindows.average([]).isEmpty)
    }
}
