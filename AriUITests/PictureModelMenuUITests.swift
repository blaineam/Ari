//
//  PictureModelMenuUITests.swift
//  AriUITests
//
//  7.1.0 build 731: choosing a picture model under the cog menu's Select
//  Model › Local Models › Picture Models "didn't take" — the rows were
//  Buttons whose checkmark was a second Image in the label, which a menu item
//  drops, so the menu never showed the choice — and Picture Settings… opened
//  nothing on the Mac, whose copy of the sheet was compiled out. The
//  "picture-model-menu" scene imports two stand-in Core ML picture models
//  and leaves the chat on screen; this chooses one, re-opens the menu to see
//  it checked, and opens Picture Settings for it.
//

import XCTest

final class PictureModelMenuUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testChoosingAPictureModelSticksAndPictureSettingsOpens() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-HasOfferedGemmaDownload", "YES",
            "-AriScreenshotMode",
            "-AriScreenshotScene", "picture-model-menu",
        ]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30), "the conversation menu never appeared")
        // The scene imports the models just after the chat appears.
        Thread.sleep(forTimeInterval: 2)

        openPictureModels(app, menu: menu)
        let choice = app.buttons["UITest Pictures B"]
        XCTAssertTrue(choice.waitForExistence(timeout: 10), "the imported picture models aren't in Picture Model for Drawing")
        XCTAssertFalse(choice.isSelected, "nothing was chosen yet")
        choice.tap()

        // Re-open: the choice must be the checked one now.
        openPictureModels(app, menu: menu)
        let chosen = app.buttons["UITest Pictures B"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 10))
        XCTAssertTrue(chosen.isSelected, "the chosen picture model isn't checked when the menu is opened again")
        XCTAssertFalse(app.buttons["UITest Pictures A"].isSelected)
        dismissMenus(app)

        // Picture Settings… opens, for the chosen model.
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        openPicturesSubmenu(app)
        let settingsItem = app.buttons["chat.menu.pictureSettings"].exists
            ? app.buttons["chat.menu.pictureSettings"]
            : app.buttons["Picture Settings…"]
        XCTAssertTrue(settingsItem.waitForExistence(timeout: 10), "Picture Settings… isn't in the menu")
        settingsItem.tap()
        XCTAssertTrue(app.navigationBars["Picture Settings"].waitForExistence(timeout: 10)
                      || app.staticTexts["Picture Settings"].waitForExistence(timeout: 2),
                      "Picture Settings… opened nothing")
        XCTAssertTrue(app.staticTexts["UITest Pictures B"].waitForExistence(timeout: 5),
                      "Picture Settings isn't for the conversation's chosen model")
        app.buttons["Done"].firstMatch.tap()
    }

    /// The drawing model (what a TEXT conversation draws with) lives in the
    /// cog menu's Pictures submenu since 7.1.0 build 733; Select Model › Picture Models now
    /// makes a picture conversation (PictureConversationUITests).
    private func openPictureModels(_ app: XCUIApplication, menu: XCUIElement) {
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        openPicturesSubmenu(app)
    }

    private func openPicturesSubmenu(_ app: XCUIApplication) {
        let pictures = app.buttons["chat.menu.pictures"].exists
            ? app.buttons["chat.menu.pictures"]
            : app.buttons["Pictures"]
        XCTAssertTrue(pictures.waitForExistence(timeout: 10), "Pictures isn't in the cog menu")
        pictures.tap()
    }

    private func dismissMenus(_ app: XCUIApplication) {
        // A tap outside closes every open menu level.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        Thread.sleep(forTimeInterval: 0.5)
    }
}
