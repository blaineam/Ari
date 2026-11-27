//
//  VideoOnlyExportUITests.swift
//  AriUITests
//
//  A conversation whose only media is a generated video offers export and the
//  gallery. Both used to appear only when there was a picture.
//

import XCTest

final class VideoOnlyExportUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAVideoOnlyConversationOffersExportAndGallery() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES",
                                "-AriNavJumpTest", "-AriVideoMessageTest"]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let drawer = app.buttons["chat.header.drawerButton"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 30))
        drawer.tap()
        let row = app.buttons["chat.drawer.row.NavTest Conversation 1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.message.video"].firstMatch
            .waitForExistence(timeout: 15))

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()

        let export = app.buttons["chat.menu.exportGeneratedImages"]
        let gallery = app.buttons["chat.menu.viewMediaGallery"]
        // A long menu only builds the rows on screen.
        for _ in 0..<4 where !(export.exists && gallery.exists) {
            _ = export.waitForExistence(timeout: 2)
            if !(export.exists && gallery.exists) { app.swipeUp() }
        }
        XCTAssertTrue(export.exists, "Export Generated Media is offered for video alone")
        XCTAssertTrue(gallery.exists, "View Media Gallery is offered for video alone")

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "video-only-menu"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
