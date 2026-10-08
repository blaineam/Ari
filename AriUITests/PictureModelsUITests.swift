//
//  PictureModelsUITests.swift
//  AriUITests
//
//  A checkpoint imported "as a reference" seemed to succeed and then appeared
//  nowhere the person looked: the Local Models page (where Import Model… was
//  pressed) listed only language models, and the picture picker only showed
//  with two or more models. This drives the real page: the "picture-models"
//  scene imports two tiny synthetic SDXL checkpoints — one copied, one
//  referenced — through the real importer, then opens Local Models. Both rows
//  must be there, say how they are stored, and open settings that persist.
//

import XCTest

final class PictureModelsUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testImportedCheckpointsAreListedAndConfigurable() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-HasOfferedGemmaDownload", "YES",
            "-AriScreenshotMode",
            "-AriScreenshotScene", "picture-models",
        ]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let copied = app.staticTexts["UITest Copied XL"]
        let referenced = app.staticTexts["UITest Referenced XL"]
        var swipes = 0
        while !(copied.exists && referenced.exists) && swipes < 15 {
            if swipes == 0 { _ = app.staticTexts["Picture Models"].waitForExistence(timeout: 30) }
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(copied.waitForExistence(timeout: 5), "the copied checkpoint isn't listed on Local Models")
        XCTAssertTrue(referenced.exists, "the referenced checkpoint isn't listed on Local Models")
        XCTAssertTrue(app.staticTexts["Copied"].exists)
        XCTAssertTrue(app.staticTexts["Referenced"].exists)

        // Settings open from the row and keep what was changed.
        let settings = app.buttons["pictureModelSettings-UITest Copied XL"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.staticTexts["Steps: 25"].waitForExistence(timeout: 10), "SDXL defaults to 25 steps")
        let stepper = app.steppers["checkpointStepsStepper"]
        XCTAssertTrue(stepper.exists)
        stepper.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["Steps: 26"].waitForExistence(timeout: 5))
        app.buttons["checkpointSettingsDone"].tap()

        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        XCTAssertTrue(app.staticTexts["Steps: 26"].waitForExistence(timeout: 10), "the setting didn't persist")
        // Put it back so the next run starts from the defaults.
        app.steppers["checkpointStepsStepper"].buttons.element(boundBy: 0).tap()
        app.buttons["checkpointSettingsDone"].tap()
    }
}
