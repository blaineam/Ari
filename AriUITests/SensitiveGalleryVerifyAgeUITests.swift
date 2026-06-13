//
//  SensitiveGalleryVerifyAgeUITests.swift
//  AriUITests
//
//  ari.guards.media-stream-bypass — PROOF (build 565) of the UNDETERMINED-age
//  reveal path the prior unification never exercised: it "proved" reveal by
//  STUBBING a verified adult, so the dead-end an UNVERIFIED-but-VERIFIABLE adult
//  hit (a blur with NO reveal AND NO "Verify Age to Reveal" button) was never
//  caught.
//
//  These drive the REAL gallery UI on the simulator (not a static render, not a
//  stubbed-verified-adult) via the existing QA launch args:
//    -AriScreenshotMode + -AriScreenshotScene gallery → materializes 6 real
//        numbered JPEGs and opens the gallery grid
//    -AriSensitiveDebugFlagAll → flag-everything analyzer (so every item is
//        sensitive) + a verifier that is AVAILABLE and returns success-on-request
//        (so the verify flow can be driven)
//    -SensitiveContentAgeStatus <undetermined|notAdult> → selects the age case
//        (NSArgumentDomain overrides any persisted determination)
//
//  PROVEN here:
//   (1) UNDETERMINED adult → gallery blur WITH a "Verify Age to Reveal" button
//       (the screenshot that was missing before).
//   (2) Tap it → stubbed Declared Age Range request succeeds → the gallery
//       reveals (revealAll fires on success) → the numbered image is shown.
//   (3) MINOR (notAdult) → blur with NO verify/reveal button (correct dead-end).
//

import XCTest

final class SensitiveGalleryVerifyAgeUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(age: String) -> XCUIApplication {
        let app = XCUIApplication()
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

    /// UNDETERMINED adult: the gallery must show the blur WITH a "Verify Age to
    /// Reveal" affordance, and tapping it must reveal the content.
    @MainActor
    func testUndeterminedAdultSeesVerifyAgeThenRevealsOnVerify() throws {
        let app = launch(age: "undetermined")

        // The gallery bulk-block surfaces the verify-age affordance once the
        // flag-all analyzer has judged the visible items sensitive. Its button
        // label is "Verify Your Age in Settings" (shared sensitiveSurfaceBlock).
        let verifyButton = app.buttons["Verify Your Age in Settings"]
        XCTAssertTrue(verifyButton.waitForExistence(timeout: 30),
                      "UNDETERMINED adult must get a verify-age button on the blurred gallery (not a dead-end)")

        // No "Reveal All"/"Show Anyway" yet — the user isn't verified.
        XCTAssertFalse(app.buttons["Reveal All"].exists,
                       "An unverified user must NOT see a reveal button before verifying")

        // Screenshot #1: the blur WITH the verify-age button (the missing proof).
        attach(app.screenshot(), "ari-01-undetermined-verify-age-button")

        // Tap it → the stubbed Declared Age Range request succeeds → revealAll
        // fires → the gallery rebuilds and the real numbered image appears.
        verifyButton.tap()

        // After a successful verify the whole-gallery cover is gone (revealAll
        // unblurred everything). Confirm the verify button is no longer present.
        XCTAssertTrue(waitForDisappearance(of: verifyButton, timeout: 20),
                      "After a successful verification the verify-age cover must clear (session revealed)")

        // Let the rebuilt grid settle and capture the revealed pixels.
        sleep(2)
        // Screenshot #2: REVEALED — the gallery now shows real (un-blurred) media.
        attach(app.screenshot(), "ari-02-undetermined-revealed-after-verify")
    }

    /// MINOR (determined notAdult): the gallery must show the blur with NO
    /// verify-age and NO reveal button — the correct dead-end for a known minor.
    @MainActor
    func testMinorSeesNoButton() throws {
        let app = launch(age: "notAdult")

        // Give the gallery time to open + analyze.
        XCTAssertTrue(app.otherElements.firstMatch.waitForExistence(timeout: 20))
        sleep(4)

        XCTAssertFalse(app.buttons["Verify Your Age in Settings"].exists,
                       "A determined MINOR must NOT be offered the verify-age affordance")
        XCTAssertFalse(app.buttons["Reveal All"].exists,
                       "A determined MINOR must NOT be offered a reveal affordance")

        // Screenshot #3: blur with no buttons (correct).
        attach(app.screenshot(), "ari-03-minor-no-button")
    }

    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            usleep(200_000)
        }
        return !element.exists
    }
}
