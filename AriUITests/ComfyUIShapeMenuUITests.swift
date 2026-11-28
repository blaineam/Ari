//
//  ComfyUIShapeMenuUITests.swift
//  AriUITests
//
//  With ComfyUI selected, the chat menu offers the shape to ask it for.
//

import XCTest

final class ComfyUIShapeMenuUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheChatMenuOffersAShapeForComfyUI() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-HasOfferedGemmaDownload", "YES",
                                "-UseSelectedModel", "YES",
                                "-SelectedCloudProvider", "ComfyUI",
                                "-ComfyUI_Server_URL", "http://127.0.0.1:8188",
                                "-SelectedComfyUIModel", "ckpt:sdxl.safetensors"]
        app.launchEnvironment["ARI_TEST_SANDBOX"] = "1"
        app.launch()

        let menu = app.buttons["chat.header.menuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        menu.tap()

        let settings = app.buttons["ComfyUI Settings"]
        // A long menu only builds the rows on screen.
        for _ in 0..<5 where !settings.exists {
            if !settings.waitForExistence(timeout: 2) { app.swipeUp() }
        }
        XCTAssertTrue(settings.exists, "ComfyUI Settings is in the chat menu")
        settings.tap()

        // A picker in a menu is either shown inline or behind a row naming it.
        let portrait = app.buttons["Portrait (9:16)"]
        if !portrait.waitForExistence(timeout: 5) {
            let shape = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Shape'")).firstMatch
            XCTAssertTrue(shape.waitForExistence(timeout: 5))
            shape.tap()
        }
        XCTAssertTrue(portrait.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Landscape (16:9)"].exists)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "comfyui-shape-menu"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
