//
//  SensitiveGalleryCoverDismissUITests.swift
//  AriUITests
//
//  ari.guards.gallery-cover-dismiss (USER QA build 575) — PROOF that the
//  full-screen sensitive cover over the media gallery now has a working
//  Done/Back control that EXITS the gallery. The reported regression: the
//  gallery-bulk surface block showed only "Reveal All" and covered the gallery's
//  own nav, so a user who did not want to reveal was STUCK on a blurred full
//  screen with no way out.
//
//  Harness (same as SensitiveGalleryVerifyAgeUITests):
//    -AriScreenshotMode + -AriScreenshotScene gallery → opens the gallery grid
//        on real seeded media.
//    -AriSensitiveDebugFlagAll → flag-everything analyzer so every item is
//        sensitive → the gallery-bulk surface block is up.
//    -SensitiveContentAgeStatus undetermined → no reveal happens (the cover
//        stays, which is exactly the stuck state).
//
//  PROVEN: the cover is shown, the `gallery.sensitiveCover.done` control is
//  present, tapping it dismisses the gallery (cover gone) WITHOUT revealing any
//  media. Screenshots are saved to /tmp for the report.
//

import XCTest

final class SensitiveGalleryCoverDismissUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(age: String) -> XCUIApplication {
        let app = XCUIApplication()
        // The first-launch "Add On-Device Vision" sheet (5.8.0) covers the
        // drawer and header; these tests are not about it.
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES"]
        // The seeder only clears its own conversations when told the container is
        // disposable; simulator paths are .../CoreSimulator/..., which its "/Simulator/"
        // check never matches, so every launch piled four more "NavTest" rows on.
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launchArguments += [
            "-AriScreenshotMode",
            "-AriScreenshotScene", "gallery",
            "-AriSensitiveDebugFlagAll",
            "-SensitiveContentAgeStatus", age
        ]
        app.launch()
        return app
    }

    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let a = XCTAttachment(screenshot: shot)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    /// Save a screenshot PNG to /tmp so the report can cite an on-disk path.
    private func save(_ shot: XCUIScreenshot, to path: String) {
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: path))
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !element.exists
    }

    /// The gallery-bulk sensitive cover must show a Done control that dismisses
    /// the gallery. UNDETERMINED age → no reveal happens, so the cover persists
    /// (the exact stuck state) and the Done button is the only way out.
    @MainActor
    func testGallerySensitiveCoverHasWorkingDoneButton() throws {
        let app = launch(age: "undetermined")

        // The gallery bulk-block surfaces over the open gallery. Its title is the
        // shared "Sensitive Content" heading.
        XCTAssertTrue(app.staticTexts["Sensitive Content"].waitForExistence(timeout: 30),
                      "The full-screen sensitive cover must be shown over the gallery")

        // The NEW Done control (build 575) must be present ON TOP of the cover.
        let done = app.buttons["gallery.sensitiveCover.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10),
                      "A visible Done/Back control must be present over the gallery sensitive cover (the user must always be able to leave)")

        // BEFORE: cover up, Done visible.
        let before = app.screenshot()
        attach(before, "gallery-cover-before-dismiss")
        save(before, to: "/tmp/ari-cover-dismiss-before.png")

        // No media was revealed: an UNDETERMINED user gets no "Reveal All".
        XCTAssertFalse(app.buttons["Reveal All"].exists,
                       "Dismiss must not reveal media — no Reveal All was tapped")

        // Tap Done → the gallery fullScreenCover dismisses.
        done.tap()

        // The gallery's OWN cover control must be gone — this is the
        // gallery-specific proof the fullScreenCover dismissed. (We do NOT key on
        // the shared "Sensitive Content" text: with the flag-all analyzer the
        // chat conversation behind the gallery may legitimately show its own
        // cover with the same heading; the user is no longer trapped in the
        // gallery, which is what this regression is about.)
        XCTAssertTrue(waitForGone(done, timeout: 8),
                      "After tapping Done the gallery sensitive cover (and its Done control) must be dismissed — the user is no longer stuck in the gallery")

        // AFTER: gallery dismissed.
        let after = app.screenshot()
        attach(after, "gallery-cover-after-dismiss")
        save(after, to: "/tmp/ari-cover-dismiss-after.png")
    }
}
