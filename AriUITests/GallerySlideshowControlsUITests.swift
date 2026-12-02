//
//  GallerySlideshowControlsUITests.swift
//  AriUITests
//
//  The gallery's controls must stay out of the way while a slideshow plays,
//  and stay dismissed when the slide changes.
//

import XCTest

final class GallerySlideshowControlsUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func openSlideshow() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES",
                                "-AriNavJumpTest", "-AriGalleryBypassTest", "-AriGallerySlideshowTest",
                                "-MediaGallery_SlideshowDuration", "3"]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 30))
        drawer.tap()
        let row = app.buttons["chat.drawer.row.NavTest Conversation 1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        menu.tap()
        // On a busy machine the menu is slow to finish opening; dragging into it early scrolls nothing.
        Thread.sleep(forTimeInterval: 1.5)
        let gallery = app.buttons["chat.menu.viewMediaGallery"]
        var drags = 0
        while !(gallery.exists && gallery.isHittable), drags < 16 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6))
            from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -240)))
            drags += 1
            Thread.sleep(forTimeInterval: 0.3)
        }
        if !(gallery.exists && gallery.isHittable) {
            attach(app, "menu-without-gallery")
            // Under load the menu can open half-drawn; close it and open it again once.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap()
            Thread.sleep(forTimeInterval: 1)
            if menu.waitForExistence(timeout: 8) { menu.tap() }
            Thread.sleep(forTimeInterval: 2)
            var again = 0
            while !(gallery.exists && gallery.isHittable), again < 16 {
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6))
                from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -240)))
                again += 1
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        XCTAssertTrue(gallery.waitForExistence(timeout: 10))
        gallery.tap()
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    /// Samples for `seconds` and returns the moments the controls were up.
    @MainActor
    private func controlSightings(_ marker: XCUIElement, seconds: TimeInterval) -> [TimeInterval] {
        let start = Date()
        var seen: [TimeInterval] = []
        while Date().timeIntervalSince(start) < seconds {
            if marker.exists { seen.append(Date().timeIntervalSince(start)) }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return seen
    }

    @MainActor
    func testControlsStayHiddenWhileTheSlideshowAdvances() throws {
        let app = openSlideshow()
        let marker = app.descendants(matching: .any)["sca.slideshow.backToGrid"].firstMatch
        if !marker.waitForExistence(timeout: 4) {
            attach(app, "gallery-opened")
            // The gallery opened on its grid: open the first picture.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.2)).tap()
        }
        attach(app, "slideshow-opened")
        XCTAssertTrue(marker.waitForExistence(timeout: 8), "the slideshow opens with its controls up")

        // By identifier: "offline playback" is also a button.
        let play = app.buttons["play.square.fill"]
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        play.tap()
        Thread.sleep(forTimeInterval: 1)
        attach(app, "playing-start")

        // About three slide changes at 3 s each, ending short of a full lap.
        let seen = controlSightings(marker, seconds: 9)
        attach(app, "playing-end")
        XCTAssertEqual(seen, [], "controls came back while the slideshow was playing")

        // The first-run notification prompt can land partway through.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let decline = springboard.buttons["Don’t Allow"]
        if decline.waitForExistence(timeout: 2) { decline.tap() }

        // And it really did advance: bring the controls up and read the counter.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(marker.waitForExistence(timeout: 5))
        attach(app, "after-playing")
        // The show is still playing and loops, so on a slow machine a full lap can bring it
        // back to 1 / 5. Wait for any later slide: one that never advances stays on 1 / 5.
        let laterSlide = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[2-5] / 5")).firstMatch
        XCTAssertTrue(laterSlide.waitForExistence(timeout: 8), "the slideshow never left the first slide")
    }

    @MainActor
    func testControlsStayDismissedAfterSwipingToAnotherSlide() throws {
        let app = openSlideshow()
        let marker = app.descendants(matching: .any)["sca.slideshow.backToGrid"].firstMatch
        if !marker.waitForExistence(timeout: 4) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.2)).tap()
        }
        XCTAssertTrue(marker.waitForExistence(timeout: 8))

        // A centre tap dismisses them.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(marker.exists, "a centre tap hides the controls")

        app.swipeLeft()
        XCTAssertEqual(controlSightings(marker, seconds: 3), [], "a swipe brought the controls back")
        app.swipeLeft()
        XCTAssertEqual(controlSightings(marker, seconds: 3), [], "a second swipe brought the controls back")
        attach(app, "after-swipes")
    }
}
