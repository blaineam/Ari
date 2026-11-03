//
//  ConversationJumpUITests.swift
//  AriUITests
//
//  ari.nav.conversation-jumping — PROOF that an open conversation does NOT
//  auto-switch / jump to a different (or new) one a few seconds after it is
//  opened. The reported bug: "I open a conversation, it shows for a few
//  seconds, then closes to a DIFFERENT new conversation every time." The root
//  cause was a background async load / iCloud-resolve reload completing AFTER
//  the user had opened a conversation and clobbering `current`.
//
//  This drives the REAL app on the simulator. The `-AriNavJumpTest` launch
//  argument seeds a few real conversations into the per-file store and re-fires
//  the iCloud-resolved reload at +3s / +7s / +11s — i.e. exactly the async
//  timing that used to jump the user. The test opens a SPECIFIC conversation,
//  WAITS ~15s (long enough for every simulated reload + any merge to fire), and
//  asserts the app is STILL on the SAME conversation.
//

import XCTest

final class ConversationJumpUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchNavJumpApp(extraArgs: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // The first-launch "Add On-Device Vision" sheet (5.8.0) covers the
        // drawer and header; these tests are not about it.
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES"]
        // The seeder only clears its own conversations when told the container is
        // disposable; simulator paths are .../CoreSimulator/..., which its "/Simulator/"
        // check never matches, so every launch piled four more "NavTest" rows on.
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launchArguments += ["-AriNavJumpTest"] + extraArgs
        app.launch()
        return app
    }

    /// Reads the live current-conversation marker the header publishes
    /// ("<id>|<title>"). Returns nil if it hasn't materialized yet.
    private func currentMarker(_ app: XCUIApplication) -> String? {
        let el = app.descendants(matching: .any)["chat.header.currentConversation"]
        guard el.waitForExistence(timeout: 10) else { return nil }
        // The marker's a11y LABEL carries id|title.
        let label = el.label
        return label.isEmpty ? nil : label
    }

    /// Opens the drawer and taps the conversation row with the given title.
    @MainActor
    private func openConversation(_ app: XCUIApplication, title: String) {
        let drawerButton = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 20), "Drawer button should exist")
        drawerButton.tap()

        // Retry the drawer tap once if the row doesn't appear: a preceding async
        // conversation reload (or a prior blind tap) can still be settling
        // SwiftUI when this fires, so the first drawer tap occasionally no-ops
        // (the reported flake in multi-suite serial runs). Mirror the openCogMenu
        // retry so the open is deterministic.
        let row = app.buttons["chat.drawer.row.\(title)"]
        if !row.waitForExistence(timeout: 10) {
            drawerButton.tap()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Drawer row '\(title)' should exist")
        row.tap()
    }

    // MARK: - THE PROOF: open → wait 15s → still the SAME conversation.

    @MainActor
    func testOpenConversationStaysPutAfterAsyncReloads() throws {
        let app = launchNavJumpApp()

        // Open a specific seeded conversation.
        let target = "NavTest Conversation 3"
        openConversation(app, title: target)

        // Capture the current conversation immediately after opening.
        guard let opened = currentMarker(app) else {
            return XCTFail("Could not read current-conversation marker after opening")
        }
        XCTAssertTrue(opened.contains(target),
                      "Marker should reflect the opened conversation. Got: \(opened)")
        attach(app.screenshot(), name: "01-opened-\(target)")

        // WAIT through the simulated late iCloud reloads (+3s/+7s/+11s) plus
        // slack. This is the whole point: the bug was a TIMING clobber.
        Thread.sleep(forTimeInterval: 15)

        // ASSERT: still on the SAME conversation — no jump to a different/new one.
        guard let afterWait = currentMarker(app) else {
            return XCTFail("Current-conversation marker vanished after wait")
        }
        attach(app.screenshot(), name: "02-after-15s")

        XCTAssertEqual(afterWait, opened,
                       "Conversation JUMPED during the wait. Opened: \(opened)  After 15s: \(afterWait)")
        XCTAssertTrue(afterWait.contains(target),
                      "After 15s the app must still show '\(target)'. Got: \(afterWait)")

        // Also assert the conversation's own content is still on screen.
        XCTAssertTrue(app.staticTexts["This is NavTest message number 3."].exists,
                      "The opened conversation's message must still be visible after the wait")
    }

    /// Opening a SECOND conversation also stays put (covers the case where the
    /// user re-selects after the first load already completed).
    @MainActor
    func testSecondConversationAlsoStaysPut() throws {
        let app = launchNavJumpApp()

        openConversation(app, title: "NavTest Conversation 1")
        _ = currentMarker(app)

        let target = "NavTest Conversation 2"
        openConversation(app, title: target)
        guard let opened = currentMarker(app) else {
            return XCTFail("Could not read marker after opening second conversation")
        }
        XCTAssertTrue(opened.contains(target), "Marker should reflect '\(target)'. Got: \(opened)")

        Thread.sleep(forTimeInterval: 12)

        guard let afterWait = currentMarker(app) else {
            return XCTFail("Marker vanished after wait (second conversation)")
        }
        attach(app.screenshot(), name: "03-second-after-12s")
        XCTAssertEqual(afterWait, opened,
                       "Second conversation JUMPED. Opened: \(opened)  After wait: \(afterWait)")
    }

    // MARK: - Sensitive cover: top nav buttons stay tappable, convo doesn't jump.

    @MainActor
    func testSensitiveCoverKeepsNavTappableAndDoesNotJump() throws {
        let app = launchNavJumpApp(extraArgs: [
            "-AriForceSensitiveConvo",   // force the full-conversation cover
            "-AriSensitiveDebugFlagAll"  // flag-all analyzer + verified-adult stub
        ])

        // Open a real conversation so the cover sits over a known conversation.
        let target = "NavTest Conversation 4"
        openConversation(app, title: target)
        guard let opened = currentMarker(app) else {
            return XCTFail("Could not read marker before cover assertions")
        }

        // The full-screen sensitive cover renders.
        let cover = app.staticTexts["Sensitive Content"]
        XCTAssertTrue(cover.waitForExistence(timeout: 20),
                      "Full-screen sensitive conversation cover should be shown")
        attach(app.screenshot(), name: "04-cover-shown")

        // The TOP new-conversation, menu, and drawer buttons must stay present
        // ON TOP of the blur. This test asserts EXISTENCE + no-jump only — REAL
        // tap-through proof (tapping each and asserting an actual state change)
        // lives in SensitiveCoverNavigationUITests. isHittable is intentionally
        // NOT used here: build 567 faked the proof with isHittable, which only
        // checks the a11y frame is exposed, not that a tap reaches the button.
        let newConvo = app.buttons["chat.header.newConversationButton"]
        XCTAssertTrue(newConvo.waitForExistence(timeout: 5), "New-conversation button should exist")

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Menu button should exist")

        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "Drawer button should exist")

        // The cover must STAY (no auto-dismiss / no jump) while the user does
        // nothing — wait through the simulated reloads.
        Thread.sleep(forTimeInterval: 12)
        XCTAssertTrue(app.staticTexts["Sensitive Content"].exists,
                      "Sensitive cover must STAY until the user reveals or navigates")

        // And the conversation must NOT have jumped underneath the cover.
        guard let afterWait = currentMarker(app) else {
            return XCTFail("Marker vanished under the sensitive cover")
        }
        attach(app.screenshot(), name: "05-cover-after-12s")
        XCTAssertEqual(afterWait, opened,
                       "Conversation jumped while the sensitive cover was shown. Opened: \(opened)  After: \(afterWait)")
        XCTAssertTrue(afterWait.contains(target),
                      "Should still be on '\(target)' under the cover. Got: \(afterWait)")
    }

    // MARK: - Negative control: prove the test machinery DETECTS a jump.

    /// Launches with `-AriNavJumpForceClobber`, which deliberately reintroduces
    /// the OLD bug (the late reload clobbers `current` to a different
    /// conversation). This MUST be observed as a jump — proving the
    /// open→wait→assert tests above are real guards, not false passes. If this
    /// ever stops detecting the clobber, the marker/assertion is broken.
    @MainActor
    func testNegativeControlClobberIsDetected() throws {
        let app = launchNavJumpApp(extraArgs: ["-AriNavJumpForceClobber"])

        let target = "NavTest Conversation 3"
        openConversation(app, title: target)
        guard let opened = currentMarker(app) else {
            return XCTFail("Could not read marker after opening (negative control)")
        }
        XCTAssertTrue(opened.contains(target), "Should start on '\(target)'. Got: \(opened)")

        // Wait through the forced clobbers (now scheduled at +12/16/20s so the
        // open above cannot race the first one).
        Thread.sleep(forTimeInterval: 22)

        guard let afterWait = currentMarker(app) else {
            return XCTFail("Marker vanished in negative control")
        }
        attach(app.screenshot(), name: "06-negative-control-clobbered")
        // The forced clobber MUST have moved us off the opened conversation.
        XCTAssertNotEqual(afterWait, opened,
                          "Negative control: the forced clobber should have JUMPED the conversation, but the marker stayed \(opened). The test cannot detect jumps — fix the marker/assertion.")
    }

    private func attach(_ screenshot: XCUIScreenshot, name: String) {
        let a = XCTAttachment(screenshot: screenshot)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
