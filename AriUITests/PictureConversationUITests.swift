//
//  PictureConversationUITests.swift
//  AriUITests
//
//  7.1.0 build 732: choosing a picture model under the cog menu's Select
//  Model made Ari use it as the conversation's TEXT model — the pill read
//  "Local: yih" and sending replied "Local Model is not available. The model
//  files are not downloaded." Choosing one now makes a picture conversation:
//  the pill says "Picture: …" and a send makes a picture, with its live
//  progress row.
//
//  The "picture-model-menu" scene imports two stand-in Core ML picture models;
//  `-AriStubPictureGenerator` swaps the pipeline for a stub that walks the
//  real progress path (Core ML can't load the stand-ins, and MLX aborts in
//  the Simulator).
//

import XCTest

final class PictureConversationUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testChoosingAPictureModelMakesEverySendAPicture() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-HasOfferedGemmaDownload", "YES",
            "-AriScreenshotMode",
            "-AriScreenshotScene", "picture-model-menu",
            "-AriStubPictureGenerator",
        ]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30), "the conversation menu never appeared")
        Thread.sleep(forTimeInterval: 2)   // the scene imports the models just after the chat appears

        // Select Model › Picture Models › UITest Pictures B
        menu.tap()
        let select = app.buttons["Select Model"]
        XCTAssertTrue(select.waitForExistence(timeout: 10), "Select Model isn't in the menu")
        select.tap()
        let pictures = app.buttons["chat.menu.pictureModels"].exists
            ? app.buttons["chat.menu.pictureModels"]
            : app.buttons["Picture Models"]
        XCTAssertTrue(pictures.waitForExistence(timeout: 10), "Picture Models isn't under Select Model")
        pictures.tap()
        let choice = app.buttons["UITest Pictures B"]
        XCTAssertTrue(choice.waitForExistence(timeout: 10), "the imported picture models aren't under Picture Models")
        choice.tap()

        // The pill says it's a picture conversation, with that model.
        let pill = app.staticTexts["chat.modelPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        let pillSays = NSPredicate(format: "label CONTAINS %@", "UITest Pictures B")
        expectation(for: pillSays, evaluatedWith: pill)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(pill.label.hasPrefix("Local"), "a picture model is never shown as the text model: \(pill.label)")

        // Send a prompt: a picture is made, no language model is involved.
        let input = app.textFields["chat.input"].exists ? app.textFields["chat.input"] : app.textViews["chat.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10), "the prompt field isn't there")
        input.tap()
        input.typeText("A lighthouse at dusk")
        let send = app.buttons["chat.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()

        let progress = app.staticTexts["liveGenerationStatus"]
        XCTAssertTrue(progress.waitForExistence(timeout: 20), "no picture progress row appeared")

        let notAvailable = NSPredicate(format: "label CONTAINS[c] %@", "is not available")
        XCTAssertEqual(app.staticTexts.containing(notAvailable).count, 0,
                       "the send went to the language model instead of the picture model")
        let pictureModelRefusal = NSPredicate(format: "label CONTAINS[c] %@", "is a picture model")
        XCTAssertEqual(app.staticTexts.containing(pictureModelRefusal).count, 0)

        // And it finishes: the progress row goes away.
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: progress)
        waitForExpectations(timeout: 60)
        XCTAssertEqual(app.staticTexts.containing(notAvailable).count, 0)
    }
}
