//
//  ChatSendPolicyDispatchTests.swift
//  AriTests
//
//  When a prompt arriving from another device is a picture request: the
//  sender chose an image-only model. Wording never decides it (a background
//  run cannot ask the person to confirm), and asking an image model to WRITE
//  a prompt is still text.
//

import XCTest
@testable import Ari

final class ChatSendPolicyDispatchTests: XCTestCase {

    func testAnImageOnlyModelChosenBySenderMakesAPicture() {
        XCTAssertTrue(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .openai, model: "gpt-image-2"))
        XCTAssertTrue(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .grok, model: "grok-imagine-image"))
        XCTAssertTrue(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .gemini, model: "gemini-3.1-flash-image"))
        XCTAssertTrue(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .gemini, model: "imagen-4.0-generate"))
        XCTAssertTrue(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .drawThings, model: "any-checkpoint"))
    }

    func testChatModelsAndMissingChoicesAreNeverPictures() {
        XCTAssertFalse(ChatSendPolicy.dispatchedPromptMakesPicture("draw a picture of a fox", provider: .openai, model: "gpt-5.5"),
                       "wording alone is never enough")
        XCTAssertFalse(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .anthropic, model: "claude-sonnet"))
        XCTAssertFalse(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: nil, model: "gpt-image-2"))
        XCTAssertFalse(ChatSendPolicy.dispatchedPromptMakesPicture("a red fox", provider: .openai, model: nil))
    }

    func testAskingForPromptTextStaysTextEvenOnAnImageModel() {
        for text in ["write me a prompt for a fox", "Write a DALLE prompt", "generate a prompt for midjourney"] {
            XCTAssertFalse(ChatSendPolicy.dispatchedPromptMakesPicture(text, provider: .openai, model: "gpt-image-2"), text)
        }
    }
}
