//
//  PromptRetryUITests.swift
//  AriUITests
//
//  The cog menu's "Retry Failed Prompts…", driven for real. `-AriPromptRetryTest`
//  seeds NavTest Conversation 1 with two prompts that failed on the tmp permission
//  error, one that was cancelled and one that finished.
//
//  There is no generator in the Simulator, so a retried picture fails again. That
//  is useful here: the count must stay at exactly 2 rather than growing to 4, which
//  proves each retry replaced the prompt it came from. Selecting "failed" must also
//  leave the cancelled prompt untouched.
//

import XCTest

final class PromptRetryUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES", "-AriNavJumpTest", "-AriPromptRetryTest"]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()
        return app
    }

    @MainActor
    private func open(_ app: XCUIApplication, conversation title: String) {
        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 30), "Drawer button should exist")
        drawer.tap()
        let row = app.buttons["chat.drawer.row.\(title)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Drawer row '\(title)' should exist")
        row.tap()
    }

    /// The cog menu is taller than an iPhone screen, and only renders what is
    /// near the visible part, so an item has to be scrolled to before its
    /// absence means anything.
    @MainActor
    private func openMenuAndFindRetry(_ app: XCUIApplication) -> XCUIElement {
        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "Cog menu button should exist")
        let anchor = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Attach Document")).firstMatch
        menu.tap()
        if !anchor.waitForExistence(timeout: 5) { menu.tap() }
        XCTAssertTrue(anchor.waitForExistence(timeout: 6), "The cog menu should open")

        let item = app.buttons["chat.menu.retryFailedPrompts"]
        var drags = 0
        while !(item.exists && item.isHittable), drags < 8 {
            let from = anchor.isHittable
                ? anchor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                : app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.45))
            from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -240)))
            drags += 1
        }
        return item
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testRetryingFailedPromptsLeavesCancelledOnesAndAddsNothing() throws {
        let app = launch()
        open(app, conversation: "NavTest Conversation 1")
        XCTAssertTrue(app.staticTexts["Retry prompt alpha"].waitForExistence(timeout: 15), "The seeded prompts should load")

        let item = openMenuAndFindRetry(app)
        XCTAssertTrue(item.exists, "A conversation with failed prompts should offer the retry")
        attach(app, "1-cog-menu")
        item.tap()

        // The dialog offers failed by default and cancelled as well.
        XCTAssertTrue(app.buttons["Retry 2 Failed"].waitForExistence(timeout: 10), "Two prompts failed")
        XCTAssertTrue(app.buttons["Retry 3 Failed and Cancelled"].exists, "Cancelled prompts should be offered too")
        XCTAssertTrue(app.buttons["Retry 1 Cancelled"].exists, "Cancelled prompts should be offered on their own")
        attach(app, "2-dialog")
        app.buttons["Retry 2 Failed"].tap()

        // It runs as a queue of its own, with its own progress.
        let banner = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Retrying:")).firstMatch
        // A prompt with no generator fails in well under a poll interval, so the banner may be gone before it can be seen
        // (the cancelled-only test below says the same): it is waited out when it shows, and the result below is what decides.
        if banner.waitForExistence(timeout: 8) {
            attach(app, "3-running")
            let finished = NSPredicate(format: "exists == false")
            wait(for: [expectation(for: finished, evaluatedWith: banner)], timeout: 180)
        }
        attach(app, "4-finished")

        // The retried prompts failed again and replaced the originals, so the
        // count is unchanged, and the cancelled prompt was never touched.
        let itemAgain = openMenuAndFindRetry(app)
        XCTAssertTrue(itemAgain.exists, "What failed again should still be offered")
        itemAgain.tap()
        XCTAssertTrue(app.buttons["Retry 2 Failed"].waitForExistence(timeout: 10),
                      "Each retry must replace its prompt: finding 4 here means the old messages stayed")
        XCTAssertTrue(app.buttons["Retry 1 Cancelled"].exists, "Retrying failed prompts must leave cancelled ones alone")
        attach(app, "5-dialog-again")
    }

    @MainActor
    func testRetryingCancelledPromptsIsAvailableWithoutFailures() throws {
        let app = launch()
        open(app, conversation: "NavTest Conversation 1")
        XCTAssertTrue(app.staticTexts["Stopped prompt gamma"].waitForExistence(timeout: 15), "The seeded prompts should load")

        let item = openMenuAndFindRetry(app)
        item.tap()
        XCTAssertTrue(app.buttons["Retry 1 Cancelled"].waitForExistence(timeout: 10), "The cancelled prompt should be offered")
        app.buttons["Retry 1 Cancelled"].tap()

        // One prompt with no generator is over too quickly to catch its banner, so
        // this goes by the result. The cancelled reply is replaced by the new error.
        let cancelledReply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Generation was cancelled")).firstMatch
        wait(for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: cancelledReply)], timeout: 60)
        Thread.sleep(forTimeInterval: 2)

        // With no generator here the retried prompt fails, so all three now count
        // as failed: the two seeded failures were never touched, and nothing doubled.
        let itemAgain = openMenuAndFindRetry(app)
        itemAgain.tap()
        XCTAssertTrue(app.buttons["Retry 3 Failed"].waitForExistence(timeout: 10),
                      "The earlier failures must still be offered, and nothing doubled")
        XCTAssertFalse(app.buttons["Retry 1 Cancelled"].exists, "The cancelled prompt has been retried")
    }

    /// The item is always in the menu, so nobody has to wonder where it went. With
    /// nothing to do, tapping it says so.
    @MainActor
    func testConversationWithNothingToRetrySaysSo() throws {
        let app = launch()
        open(app, conversation: "NavTest Conversation 2")
        XCTAssertTrue(app.staticTexts["This is NavTest message number 2."].waitForExistence(timeout: 15), "Conversation 2 should load")

        let item = openMenuAndFindRetry(app)
        XCTAssertTrue(item.exists, "The item must be there even with nothing to retry")
        item.tap()
        XCTAssertTrue(app.alerts["Nothing to Retry"].waitForExistence(timeout: 10), "Tapping it should explain")
    }
}
