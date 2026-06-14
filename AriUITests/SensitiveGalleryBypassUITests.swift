//
//  SensitiveGalleryBypassUITests.swift
//  AriUITests
//
//  ari.guards.gallery-bypass-via-menu (build 570)
//
//  REAL proof — NOT isHittable. The reported bypass: when a conversation is
//  deemed sensitive and the full-screen cover is shown UNREVEALED, the cog/•••
//  menu still offered a "View Media Gallery" action, and opening it showed the
//  media WITHOUT the user ever revealing — defeating the guard.
//
//  TWO-LAYER FIX, both asserted by TAPPING the real UI and asserting state:
//   1. GATE THE MENU ACTION: while the conversation cover is up + unrevealed,
//      the "View Media Gallery" action (chat.menu.viewMediaGallery) is ABSENT
//      from the cog/••• menu. The rest of the menu — and crucially the menu
//      BUTTON itself staying tappable over the cover (build 569) — must NOT
//      regress: the menu still opens and still offers its other actions.
//   2. DEFENSE IN DEPTH: after revealing (verified-adult path), the gallery
//      action returns AND the gallery opens WITHOUT the bulk block; and if the
//      gallery is ever reached while unrevealed it shows the block marker
//      (chat.sensitiveCover), never raw media.
//
//  Harness: `-AriGalleryBypassTest` seeds real on-disk PNG media into the
//  NavTest conversations (so the gallery is non-empty and the menu action would
//  normally appear). `-AriForceSensitiveConvo` forces the full-conversation
//  cover; `-AriSensitiveDebugFlagAll` activates the guard with a verified-adult
//  stub analyzer; `-SensitiveContentAgeStatus adultVerified` makes the cover's
//  "Reveal All" affordance available so the reveal path can be exercised.
//

import XCTest

final class SensitiveGalleryBypassUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchCoveredWithMedia(adultVerified: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-AriNavJumpTest",            // seed conversations + live current marker
            "-AriGalleryBypassTest",      // give the seeded conversations real media
            "-AriForceSensitiveConvo",    // force the full-conversation cover
            "-AriSensitiveDebugFlagAll"   // guard active + verified-adult stub analyzer
        ]
        if adultVerified {
            app.launchArguments += ["-SensitiveContentAgeStatus", "adultVerified"]
        }
        app.launch()
        return app
    }

    @MainActor
    private func openConversation(_ app: XCUIApplication, title: String) {
        let drawerButton = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 20), "Drawer button should exist")
        drawerButton.tap()
        let row = app.buttons["chat.drawer.row.\(title)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Drawer row '\(title)' should exist")
        row.tap()
    }

    @MainActor
    private func assertCoverShown(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["Sensitive Content"].waitForExistence(timeout: 20),
                      "Full-screen sensitive conversation cover should be shown")
        XCTAssertTrue(app.descendants(matching: .any)["chat.sensitiveCover"].waitForExistence(timeout: 5),
                      "The chat.sensitiveCover marker must confirm a REAL cover is presenting")
    }

    /// Open the cog/••• menu (retry once for the cover's fade animation). Returns
    /// once a known menu item is visible, proving the menu actually opened.
    @MainActor
    @discardableResult
    private func openCogMenu(_ app: XCUIApplication) -> Bool {
        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8), "Cog/menu button should exist")
        // "Attach Document" is always present in the cog menu — a stable anchor
        // proving the menu opened (the tap reached the button, not the cover).
        let anchor = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Attach Document")).firstMatch
        menu.tap()
        if !anchor.waitForExistence(timeout: 5) { menu.tap() }
        return anchor.waitForExistence(timeout: 6)
    }

    @MainActor
    private func dismissMenu(_ app: XCUIApplication) {
        // Tap a harmless empty region to close the menu without triggering an action.
        app.tap()
        // Give SwiftUI a beat to dismiss.
        Thread.sleep(forTimeInterval: 0.4)
    }

    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let a = XCTAttachment(screenshot: shot)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !element.exists
    }

    // MARK: - LAYER 1: the gallery-open action is gated while covered, others stay.

    /// With the cover up + UNREVEALED: open the cog menu and assert the "View
    /// Media Gallery" action is ABSENT, while OTHER menu actions are present
    /// (no 569 regression — the menu button still opens a real menu).
    @MainActor
    func testGalleryActionAbsentFromMenuWhileCoveredButMenuStillWorks() throws {
        let app = launchCoveredWithMedia()
        openConversation(app, title: "NavTest Conversation 3")
        assertCoverShown(app)
        attach(app.screenshot(), "01-cover-shown")

        XCTAssertTrue(openCogMenu(app),
                      "Tapping the cog/menu button over the cover must OPEN the menu (build 569 reachable-button must not regress)")
        attach(app.screenshot(), "02-cog-menu-open-over-cover")

        // GATE: the gallery-open action must be GONE while the cover is unrevealed.
        let galleryAction = app.buttons["chat.menu.viewMediaGallery"]
        let galleryByLabel = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "View Media Gallery")).firstMatch
        XCTAssertFalse(galleryAction.waitForExistence(timeout: 3),
                       "The 'View Media Gallery' action must be UNAVAILABLE while the sensitive cover is unrevealed (gallery bypass closed)")
        XCTAssertFalse(galleryByLabel.exists,
                       "No 'View Media Gallery' labeled action may be present while covered")

        // NO REGRESSION: other menu actions are still present and usable.
        let attachDoc = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Attach Document")).firstMatch
        XCTAssertTrue(attachDoc.exists,
                      "Other cog-menu actions (e.g. Attach Document) must remain present — only the gallery action is gated")
        let shareConvo = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Share Conversation")).firstMatch
        XCTAssertTrue(shareConvo.exists,
                      "Share Conversation must remain present — only the gallery action is gated")
    }

    /// The OTHER header navigation (new-conversation menu + drawer switcher) must
    /// still work over the cover — re-proving the 569 fix in this harness so the
    /// gate didn't break reachable navigation.
    @MainActor
    func testHeaderNavigationStillWorksOverCover() throws {
        let app = launchCoveredWithMedia()
        openConversation(app, title: "NavTest Conversation 3")
        assertCoverShown(app)

        // New-conversation menu opens over the cover.
        let newConvo = app.buttons["chat.header.newConversationButton"]
        XCTAssertTrue(newConvo.waitForExistence(timeout: 5), "New-conversation button should exist")
        let newItem = app.buttons["New Conversation"]
        newConvo.tap()
        if !newItem.waitForExistence(timeout: 5) { newConvo.tap() }
        XCTAssertTrue(newItem.waitForExistence(timeout: 6),
                      "New-conversation menu must open over the cover (build 569 reachable button preserved)")
        dismissMenu(app)

        // Drawer switcher opens over the cover.
        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "Drawer button should exist")
        drawer.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.drawer.title"].waitForExistence(timeout: 5)
                        || app.buttons["chat.drawer.row.NavTest Conversation 1"].waitForExistence(timeout: 5),
                      "Drawer switcher must open over the cover")
    }

    // MARK: - LAYER 2: reveal restores the action; gallery never shows raw media.

    /// After a verified adult reveals (Reveal All), the gallery action RETURNS to
    /// the cog menu and opening it shows the gallery WITHOUT the bulk block.
    @MainActor
    func testGalleryActionReturnsAndOpensUnblockedAfterReveal() throws {
        let app = launchCoveredWithMedia(adultVerified: true)
        openConversation(app, title: "NavTest Conversation 3")
        assertCoverShown(app)

        // Reveal (verified adult → "Reveal All").
        let revealAll = app.buttons["Reveal All"]
        XCTAssertTrue(revealAll.waitForExistence(timeout: 10),
                      "Verified adult must get a Reveal All button on the cover")
        revealAll.tap()
        XCTAssertTrue(waitForGone(app.staticTexts["Sensitive Content"], timeout: 8),
                      "After Reveal All the cover must be dismissed")
        attach(app.screenshot(), "03-revealed")

        // The gallery action must now be AVAILABLE in the cog menu again.
        XCTAssertTrue(openCogMenu(app), "Cog menu must reopen after reveal")
        let galleryAction = app.buttons["chat.menu.viewMediaGallery"]
        XCTAssertTrue(galleryAction.waitForExistence(timeout: 5),
                      "After revealing, the 'View Media Gallery' action must become available again")
        attach(app.screenshot(), "04-gallery-action-restored")

        // Open the gallery — it must NOT show the bulk-block cover (revealed).
        galleryAction.tap()
        // The gallery presents; with the session revealed there is no bulk block,
        // so the chat.sensitiveCover marker must be ABSENT inside the gallery.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(waitForGone(app.descendants(matching: .any)["chat.sensitiveCover"], timeout: 8),
                      "After revealing, the opened gallery must NOT show the bulk block (no chat.sensitiveCover) — it shows the media unblocked")
        attach(app.screenshot(), "05-gallery-open-unblocked")
    }

    /// DEFENSE IN DEPTH: even when the gallery is reached BEFORE revealing, it
    /// shows the block (chat.sensitiveCover marker) rather than raw media. We
    /// reach it via the QA scene that opens the gallery directly so we exercise
    /// the gallery's own guard, not the (now-gated) menu path.
    @MainActor
    func testGalleryShowsBlockWhenReachedWhileUnrevealed() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            // Drive the gallery open directly via the screenshot scene router so
            // we test the gallery's OWN guard, independent of the gated menu. The
            // "gallery" scene materializes 6 real images; -AriSensitiveDebugFlagAll
            // flags every one so the bulk block engages deterministically.
            "-AriScreenshotMode",
            "-AriScreenshotScene", "gallery",
            "-AriSensitiveDebugFlagAll",
            "-SensitiveContentAgeStatus", "adultVerified"
        ]
        app.launch()

        // The gallery is presented by the scene router. While the session is
        // unrevealed it MUST show the bulk BLOCK marker (chat.sensitiveCover) —
        // never raw media.
        XCTAssertTrue(app.descendants(matching: .any)["chat.sensitiveCover"].waitForExistence(timeout: 25),
                      "A directly-opened gallery for a sensitive+unrevealed conversation must show the bulk BLOCK (chat.sensitiveCover), not raw media")
        attach(app.screenshot(), "06-gallery-blocked-when-reached-unrevealed")
    }
}
