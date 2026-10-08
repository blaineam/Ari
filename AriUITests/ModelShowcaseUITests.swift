//
//  ModelShowcaseUITests.swift
//  AriUITests
//
//  "What each tool does" locked up the whole app on iPhone. The cause was the
//  video pipeline's frame loop running on the main actor (covered directly by
//  AriTests/VideoPipelineResponsivenessTests, which can run that loop in the
//  simulator). This drives the real sheet: it opens, it scrolls to its last
//  card, and Done closes it and hands the app back. The scroll check caught a
//  second cause: each before/after picture took every drag, and the pictures
//  fill most of an iPhone's sheet, so swipes never scrolled it.
//

import XCTest

final class ModelShowcaseUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheShowcaseOpensStaysResponsiveAndCloses() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-HasOfferedGemmaDownload", "YES",
            "-AriScreenshotMode",
            "-AriScreenshotScene", "showcase",
        ]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let title = app.staticTexts["What each tool does"]
        XCTAssertTrue(title.waitForExistence(timeout: 30), "the showcase sheet never appeared")

        // The cards render and the list scrolls: work the sheet starts on its
        // own must not hold the main thread.
        let firstCard = app.staticTexts["Remove something"]
        XCTAssertTrue(firstCard.waitForExistence(timeout: 10))
        let lastCard = app.staticTexts["Clean up old film"]
        var swipes = 0
        while !lastCard.exists && swipes < 10 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(lastCard.waitForExistence(timeout: 5),
                      "the last card never scrolled into view — something on the cards is taking the swipe")
        for _ in 0..<swipes { app.swipeDown() }

        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertTrue(done.isHittable, "Done isn't hittable — the sheet is wedged")
        done.tap()

        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: title)
        waitForExpectations(timeout: 10)
    }
}
