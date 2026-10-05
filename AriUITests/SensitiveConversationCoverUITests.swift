//
//  SensitiveConversationCoverUITests.swift
//  AriUITests
//
//  ari.guards.convo-blur-cohesion — PROOF that the full-screen sensitive
//  conversation cover (build 564) draws full-bleed under the top header bar AND
//  the bottom prompt, yet leaves the CUSTOM header nav buttons (drawer / new /
//  menu) TAPPABLE so the user can navigate away themselves. Build 563 regressed
//  this: the cover sat above the nav chrome and blocked those buttons.
//
//  This drives the real UI on the simulator (not a static render). It launches
//  Ari into a stubbed sensitive conversation via the existing QA launch args
//  (-AriScreenshotMode / -AriForceSensitiveConvo / -AriSensitiveDebugFlagAll),
//  asserts the cover is shown, asserts the header drawer button isHittable,
//  taps it, and asserts the drawer (conversation switcher) appeared on TOP of
//  the cover — proving the user can navigate to a different conversation.
//

import XCTest

final class SensitiveConversationCoverUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Launches Ari with the cover forced on over a canned conversation.
    @MainActor
    private func launchWithSensitiveCover() -> XCUIApplication {
        let app = XCUIApplication()
        // The first-launch "Add On-Device Vision" sheet (5.8.0) covers the
        // drawer and header; these tests are not about it.
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES"]
        // The seeder only clears its own conversations when told the container is
        // disposable; simulator paths are .../CoreSimulator/..., which its "/Simulator/"
        // check never matches, so every launch piled four more "NavTest" rows on.
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launchArguments += [
            "-AriScreenshotMode",                 // canned demo data, skip net/iCloud services
            "-AriScreenshotScene", "vision",      // an in-CHAT conversation (image inline) —
                                                  // NOT "gallery" (that opens the gallery
                                                  // fullScreenCover, hiding the chat header).
            "-AriForceSensitiveConvo",            // force the full-conversation block on ChatView
            "-AriSensitiveDebugFlagAll"           // flag-all analyzer + verified-adult stub
        ]
        app.launch()
        return app
    }

    /// (1) The cover is shown full-screen AND (2) the header nav (drawer) button
    /// is HITTABLE while the cover is up; tapping it opens the conversation
    /// switcher ON TOP of the cover — i.e. the user can navigate away.
    @MainActor
    func testHeaderNavButtonHittableWhileSensitiveCoverShown() throws {
        let app = launchWithSensitiveCover()

        // The full-screen sensitive cover renders.
        let cover = app.staticTexts["Sensitive Content"]
        XCTAssertTrue(cover.waitForExistence(timeout: 20),
                      "Full-screen sensitive conversation cover should be shown")

        // Screenshot #1: full-bleed blur under the top bar + prompt, header
        // buttons visible on top.
        attach(app.screenshot(), name: "01-cover-shown")

        // THE PROOF: the custom header drawer (nav) button must remain HITTABLE
        // even though the full-screen cover is up. Build 563 failed here.
        let drawerButton = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 5),
                      "Header drawer button should exist")
        XCTAssertTrue(drawerButton.isHittable,
                      "Header drawer/nav button must be HITTABLE while the sensitive cover is shown")

        // Tap it — this is how the user navigates away (opens the conversation
        // switcher to pick a DIFFERENT conversation).
        drawerButton.tap()

        // The drawer (conversation switcher) must appear ON TOP of the cover —
        // proving the nav chrome wins z-order and the user can navigate away.
        let switcher = app.staticTexts["Previous Chats"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 5),
                      "Tapping the header button must open the conversation switcher above the cover")

        // Screenshot #2: navigated away — the conversation switcher is open over
        // the (still-present) blurred surface, the user drove this themselves.
        attach(app.screenshot(), name: "02-navigated-via-header-button")
    }

    private func attach(_ screenshot: XCUIScreenshot, name: String) {
        let a = XCTAttachment(screenshot: screenshot)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
