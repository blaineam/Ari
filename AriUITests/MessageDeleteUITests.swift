//
//  MessageDeleteUITests.swift
//  AriUITests
//
//  A generated video has its own long-press menu, which hides the message's.
//  It has to be able to delete the message too.
//

import XCTest

final class MessageDeleteUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAGeneratedVideoMessageCanBeDeleted() throws {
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

        let video = app.descendants(matching: .any)["chat.message.video"].firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 15), "the seeded clip is in the chat")
        video.press(forDuration: 1.3)

        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 8), "the video's menu offers Delete")
        delete.tap()

        XCTAssertTrue(video.waitForNonExistence(timeout: 10), "the message and its video are gone")
    }
}
