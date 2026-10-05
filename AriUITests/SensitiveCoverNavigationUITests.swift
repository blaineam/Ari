//
//  SensitiveCoverNavigationUITests.swift
//  AriUITests
//
//  ari.guards.convo-cover-navigation + sca.reveal-reguard-on-return (build 569)
//
//  REAL proof — NOT isHittable. The build-567 "fix" claimed the header nav
//  buttons were live over the full-screen sensitive cover using an `isHittable`
//  XCUITest. `isHittable` only checks the accessibility frame is exposed; it
//  does NOT prove a real tap reaches the button instead of the cover. On the
//  user's device the cover STILL trapped them. These tests TAP the buttons and
//  assert an ACTUAL STATE CHANGE (a new conversation opens / the drawer
//  switcher opens), and separately prove a reveal is EPHEMERAL (re-blurs after
//  backgrounding and after navigating away + back).
//
//  Harness: `-AriNavJumpTest` seeds real conversations and publishes the live
//  `chat.header.currentConversation` marker ("<id>|<title>") so a conversation
//  CHANGE is observable. `-AriForceSensitiveConvo` forces the full-conversation
//  cover; `-AriSensitiveDebugFlagAll` activates the guard with a verified-adult
//  stub; `-SensitiveContentAgeStatus adultVerified` makes the reveal affordance
//  appear so the re-guard tests can actually reveal first.
//

import XCTest

final class SensitiveCoverNavigationUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchCovered(adultVerified: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        // The first-launch "Add On-Device Vision" sheet (5.8.0) covers the
        // drawer and header; these tests are not about it.
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES"]
        // The seeder only clears its own conversations when told the container is
        // disposable; simulator paths are .../CoreSimulator/..., which its "/Simulator/"
        // check never matches, so every launch piled four more "NavTest" rows on.
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launchArguments += [
            "-AriNavJumpTest",            // seed conversations + live current marker
            "-AriForceSensitiveConvo",    // force the full-conversation cover
            "-AriSensitiveDebugFlagAll"   // guard active + verified-adult stub verifier
        ]
        if adultVerified {
            // Make the persisted age status verified-adult so the cover offers
            // "Reveal All" (the reveal affordance the re-guard tests need).
            app.launchArguments += ["-SensitiveContentAgeStatus", "adultVerified"]
        }
        app.launch()
        return app
    }

    /// Live current-conversation marker the header publishes ("<id>|<title>").
    private func currentMarker(_ app: XCUIApplication, timeout: TimeInterval = 15) -> String? {
        let el = app.descendants(matching: .any)["chat.header.currentConversation"]
        guard el.waitForExistence(timeout: timeout) else { return nil }
        let label = el.label
        return label.isEmpty ? nil : label
    }

    /// Open a seeded conversation by title via the drawer.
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

    /// Wait for the full-screen cover and confirm the marker that it is up.
    @MainActor
    private func assertCoverShown(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["Sensitive Content"].waitForExistence(timeout: 20),
                      "Full-screen sensitive conversation cover should be shown")
        XCTAssertTrue(app.descendants(matching: .any)["chat.sensitiveCover"].waitForExistence(timeout: 5),
                      "The chat.sensitiveCover marker must confirm a REAL cover is presenting")
    }

    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let a = XCTAttachment(screenshot: shot)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    // MARK: - BUG 1: real taps reach the header buttons over the cover.

    /// TAP `chat.header.newConversationButton` over the cover and assert a NEW
    /// conversation is actually opened (the current-conversation marker CHANGES
    /// to a different id). This is a real state change — not isHittable.
    @MainActor
    func testNewConversationButtonTapsThroughCoverAndCreatesConversation() throws {
        let app = launchCovered()

        let target = "NavTest Conversation 3"
        openConversation(app, title: target)
        guard let before = currentMarker(app) else {
            return XCTFail("Could not read current-conversation marker before tapping new")
        }
        XCTAssertTrue(before.contains(target), "Should start on '\(target)'. Got: \(before)")

        assertCoverShown(app)
        attach(app.screenshot(), "01-cover-shown-before-new")

        // TAP the new-conversation Menu button (it sits OVER the cover). A real
        // tap must reach it — if the cover ate the tap the menu never opens.
        let newConvo = app.buttons["chat.header.newConversationButton"]
        XCTAssertTrue(newConvo.waitForExistence(timeout: 5), "New-conversation button should exist")

        // Open the menu (retry once: the very first tap can land during the
        // cover's fade animation). The menu opening at all proves the tap reached
        // the button, not the cover.
        let newItem = app.buttons["New Conversation"]
        newConvo.tap()
        if !newItem.waitForExistence(timeout: 5) {
            newConvo.tap()
        }
        XCTAssertTrue(newItem.waitForExistence(timeout: 6),
                      "Tapping the new-conversation button over the cover must open its menu (the tap reached the button, not the cover)")

        // Pick "New Conversation" from the menu — creates a brand-new conversation.
        newItem.tap()

        // ASSERT a REAL state change: the current conversation is now a DIFFERENT
        // (new, empty) conversation — the marker id changed off the target.
        var changed = false
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if let now = currentMarker(app, timeout: 2), now != before { changed = true; break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        attach(app.screenshot(), "02-after-new-conversation")
        XCTAssertTrue(changed,
                      "Tapping the new-conversation button over the cover must OPEN A NEW conversation (the marker must change). It did not — the cover ate the tap.")
        guard let after = currentMarker(app) else {
            return XCTFail("Marker vanished after creating a new conversation")
        }
        XCTAssertFalse(after.contains(target),
                       "After New Conversation the app must no longer be on '\(target)'. Got: \(after)")
    }

    /// TAP `chat.header.menuButton` (the conversation menu) over the cover and
    /// assert the menu actually OPENS (a real menu item appears) — proving the
    /// tap reached the button, not the cover.
    @MainActor
    func testMenuButtonTapsThroughCoverAndOpensMenu() throws {
        let app = launchCovered()
        openConversation(app, title: "NavTest Conversation 4")
        _ = currentMarker(app)
        assertCoverShown(app)

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Menu button should exist")
        menu.tap()

        // The conversation menu must actually open over the cover. Its first two
        // items toggle Text-to-Speech and Auto-Scroll; either appearing proves
        // the menu opened (the tap reached the button, not the blur).
        let ttsItem = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Text-to-Speech")).firstMatch
        let scrollItem = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Auto-Scroll")).firstMatch
        let menuOpened = ttsItem.waitForExistence(timeout: 6) || scrollItem.waitForExistence(timeout: 3)
        attach(app.screenshot(), "03-menu-opened-over-cover")
        XCTAssertTrue(menuOpened,
                      "Tapping the menu button over the cover must OPEN the menu — it did not, so the cover ate the tap.")
    }

    /// TAP the drawer button over the cover and assert the conversation switcher
    /// actually OPENS (the "Previous Chats" header + a real conversation row),
    /// then SWITCH to a different conversation — a real navigation away.
    @MainActor
    func testDrawerButtonTapsThroughCoverAndSwitcherOpens() throws {
        let app = launchCovered()
        openConversation(app, title: "NavTest Conversation 3")
        guard let before = currentMarker(app) else {
            return XCTFail("Could not read marker before drawer tap")
        }
        assertCoverShown(app)

        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "Drawer button should exist")
        drawer.tap()

        // The switcher must actually OPEN over the cover (real state change).
        XCTAssertTrue(app.staticTexts["chat.drawer.title"].waitForExistence(timeout: 5)
                        || app.descendants(matching: .any)["chat.drawer.title"].waitForExistence(timeout: 2),
                      "Tapping the drawer button over the cover must open the conversation switcher")
        attach(app.screenshot(), "04-switcher-open-over-cover")

        // And the user can navigate to a DIFFERENT conversation from it.
        let otherTitle = "NavTest Conversation 1"
        let row = app.buttons["chat.drawer.row.\(otherTitle)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "A different conversation row should be selectable")
        row.tap()

        var switched = false
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let now = currentMarker(app, timeout: 2), now != before { switched = true; break }
        }
        XCTAssertTrue(switched,
                      "Selecting a different conversation from the switcher (opened over the cover) must change the current conversation.")
    }

    // MARK: - BUG 2: a reveal is EPHEMERAL (re-guard on return).

    /// Reveal the cover, BACKGROUND the app (home press) and re-activate it, and
    /// assert the content is BLURRED again — the reveal does NOT survive
    /// backgrounding.
    @MainActor
    func testRevealReGuardsAfterBackgroundForeground() throws {
        let app = launchCovered(adultVerified: true)
        openConversation(app, title: "NavTest Conversation 3")
        _ = currentMarker(app)
        assertCoverShown(app)

        // Reveal (verified adult → "Reveal All").
        let revealAll = app.buttons["Reveal All"]
        XCTAssertTrue(revealAll.waitForExistence(timeout: 10),
                      "Verified adult must get a Reveal All button on the cover")
        revealAll.tap()
        // Retry the Reveal All tap once if the cover hasn't begun dismissing: the
        // tap can land during the cover's fade animation and no-op (the reported
        // flake in multi-suite serial runs). Mirror the drawer/cog retry so the
        // reveal is deterministic.
        if !waitForGone(app.staticTexts["Sensitive Content"], timeout: 4), revealAll.exists {
            revealAll.tap()
        }

        // After revealing, the cover is gone.
        XCTAssertTrue(waitForGone(app.staticTexts["Sensitive Content"], timeout: 8),
                      "After Reveal All the cover must be dismissed")
        XCTAssertFalse(app.descendants(matching: .any)["chat.sensitiveCover"].exists,
                       "After reveal the cover marker must be gone")
        attach(app.screenshot(), "05-revealed")

        // BACKGROUND the app, then re-activate it.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()

        // RE-GUARD: the content must be BLURRED again (reveal cleared on return).
        XCTAssertTrue(app.staticTexts["Sensitive Content"].waitForExistence(timeout: 15),
                      "After backgrounding and returning, the sensitive content must RE-BLUR (reveal is ephemeral).")
        XCTAssertTrue(app.descendants(matching: .any)["chat.sensitiveCover"].waitForExistence(timeout: 5),
                      "The cover marker must be back after background→foreground.")
        attach(app.screenshot(), "06-reguarded-after-foreground")
    }

    /// Reveal the cover, NAVIGATE to another conversation and back, and assert
    /// the content is BLURRED again — the reveal does NOT survive navigation.
    @MainActor
    func testRevealReGuardsAfterNavigatingAwayAndBack() throws {
        let app = launchCovered(adultVerified: true)
        let target = "NavTest Conversation 3"
        openConversation(app, title: target)
        _ = currentMarker(app)
        assertCoverShown(app)

        let revealAll = app.buttons["Reveal All"]
        XCTAssertTrue(revealAll.waitForExistence(timeout: 10), "Reveal All button should exist")
        revealAll.tap()
        // Retry the Reveal All tap once if the cover hasn't begun dismissing: the
        // tap can land during the cover's fade animation and no-op (the reported
        // flake in multi-suite serial runs). Mirror the drawer/cog retry so the
        // reveal is deterministic.
        if !waitForGone(app.staticTexts["Sensitive Content"], timeout: 4), revealAll.exists {
            revealAll.tap()
        }
        XCTAssertTrue(waitForGone(app.staticTexts["Sensitive Content"], timeout: 8),
                      "After Reveal All the cover must be dismissed")

        // Navigate AWAY to a different conversation…
        openConversation(app, title: "NavTest Conversation 1")
        Thread.sleep(forTimeInterval: 1)
        // …and BACK to the originally-revealed conversation.
        openConversation(app, title: target)

        // RE-GUARD: returning to the conversation must show the blur again.
        XCTAssertTrue(app.staticTexts["Sensitive Content"].waitForExistence(timeout: 15),
                      "After navigating away and back, the previously-revealed conversation must RE-BLUR (reveal is ephemeral).")
        XCTAssertTrue(app.descendants(matching: .any)["chat.sensitiveCover"].waitForExistence(timeout: 5),
                      "The cover marker must be back after navigating away and returning.")
        attach(app.screenshot(), "07-reguarded-after-navigation")
    }

    // MARK: - helpers

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !element.exists
    }
}
