//
//  NegativePromptTests.swift
//  AriTests
//
//  The negative prompt is part of the conversation, not a setting: the
//  composer has a Negative tab, every message records what it generated
//  against, and a retry puts that back. These pin the rules that decide all
//  three.
//

import XCTest
@testable import Ari

final class NegativePromptTests: XCTestCase {

    // MARK: - Which models can use one

    func testOnlyAModelThatReadsANegativePromptOffersTheTabs() {
        // Draw Things reads one…
        XCTAssertTrue(NegativePromptPolicy.isSupported(provider: .drawThings, makesPictures: false))

        // …a text model has none, on-device and Apple Intelligence included:
        // the tabs must not appear in an ordinary chat.
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .local, makesPictures: false))
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .appleIntelligence, makesPictures: false))
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .anthropic, makesPictures: false))
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .ollama, makesPictures: false))

        // The hosted image APIs have no such parameter.
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .openai, makesPictures: false))
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .grok, makesPictures: false))
        XCTAssertFalse(NegativePromptPolicy.isSupported(provider: .gemini, makesPictures: false))
    }

    func testAGuidanceDistilledDrawThingsModelHasNoNegativePrompt() {
        // FLUX.1 takes a guidance value but runs one pass: nothing to subtract
        // a negative prompt from, so the field would do nothing.
        XCTAssertFalse(NegativePromptPolicy.isSupported(
            provider: .drawThings, makesPictures: false, drawThingsModelUsesNegativePrompt: false))
        XCTAssertFalse(DrawThingsModelProfiles.flux.usesNegativePrompt)
        // SDXL and 1.5 use real classifier-free guidance.
        XCTAssertTrue(DrawThingsModelProfiles.sdxl.usesNegativePrompt)
        XCTAssertTrue(DrawThingsModelProfiles.sd15.usesNegativePrompt)
    }

    func testAPictureConversationAlwaysOffersTheTab() {
        // A picture conversation runs an on-device picture model whatever its
        // text provider happens to say.
        XCTAssertTrue(NegativePromptPolicy.isSupported(provider: .anthropic, makesPictures: true))
        XCTAssertTrue(NegativePromptPolicy.isSupported(provider: .appleIntelligence, makesPictures: true))
    }

    // MARK: - What gets sent and recorded

    func testEmptyOrWhitespaceIsNoNegativePromptAtAll() {
        // An untouched field must not record "" as a deliberate choice —
        // otherwise every message claims a negative prompt it never had.
        XCTAssertNil(NegativePromptPolicy.normalized(nil))
        XCTAssertNil(NegativePromptPolicy.normalized(""))
        XCTAssertNil(NegativePromptPolicy.normalized("   \n  "))
    }

    func testNormalizedTrims() {
        XCTAssertEqual(NegativePromptPolicy.normalized("  blurry, extra fingers \n"), "blurry, extra fingers")
    }

    // MARK: - Retry

    func testRetryRestoresTheNegativePromptTheMessageUsed() {
        // Even when the conversation has since moved on to a different one.
        XCTAssertEqual(
            NegativePromptPolicy.restored(messageNegative: "blurry", conversationNegative: "watermark"),
            "blurry"
        )
    }

    func testRetryOfAnOlderMessageFallsBackToTheConversation() {
        // Messages sent before the negative prompt was recorded carry none.
        XCTAssertEqual(
            NegativePromptPolicy.restored(messageNegative: nil, conversationNegative: "watermark"),
            "watermark"
        )
        XCTAssertEqual(
            NegativePromptPolicy.restored(messageNegative: "  ", conversationNegative: "watermark"),
            "watermark"
        )
        XCTAssertEqual(
            NegativePromptPolicy.restored(messageNegative: nil, conversationNegative: nil),
            ""
        )
    }

    // MARK: - Persistence

    func testAMessageKeepsItsNegativePromptAcrossSaveAndLoad() throws {
        var message = Message(content: "a tiger in the snow", isCurrentUser: true)
        message.negativePrompt = "blurry, watermark"

        let data = try JSONEncoder().encode(message)
        let restored = try JSONDecoder().decode(Message.self, from: data)

        XCTAssertEqual(restored.negativePrompt, "blurry, watermark")
        XCTAssertEqual(restored.content, "a tiger in the snow")
    }

    func testAMessageWithoutOneDecodesAsNone() throws {
        // Every conversation already on disk is this case.
        let json = """
        {"id":"\(UUID().uuidString)","content":"hello","isCurrentUser":true}
        """.data(using: .utf8)!
        let restored = try JSONDecoder().decode(Message.self, from: json)
        XCTAssertNil(restored.negativePrompt)
    }

    func testTheConversationsNegativePromptIsThePictureSettingsOne() {
        // One value, two views of it: the composer's Negative tab and the
        // Picture Settings sheet must never disagree.
        var conversation = Conversation(title: "Pictures")
        XCTAssertNil(conversation.negativePromptOverride)

        conversation.negativePromptOverride = "extra fingers"
        XCTAssertEqual(conversation.pictureOverrides?.negativePrompt, "extra fingers")
        XCTAssertEqual(conversation.negativePromptOverride, "extra fingers")

        // Clearing it must not leave an empty overrides bag behind.
        conversation.negativePromptOverride = nil
        XCTAssertNil(conversation.pictureOverrides)
    }

    func testClearingTheNegativePromptKeepsTheOtherPictureOverrides() {
        var conversation = Conversation(title: "Pictures")
        conversation.pictureOverrides = PictureOverrides(steps: 30)
        conversation.negativePromptOverride = "blurry"
        XCTAssertEqual(conversation.pictureOverrides?.steps, 30)

        conversation.negativePromptOverride = nil
        XCTAssertEqual(conversation.pictureOverrides?.steps, 30)
        XCTAssertNil(conversation.pictureOverrides?.negativePrompt)
    }

    func testAConversationKeepsItsNegativePromptAcrossSaveAndLoad() throws {
        var conversation = Conversation(title: "Pictures")
        conversation.negativePromptOverride = "blurry, watermark"

        let data = try JSONEncoder().encode(conversation)
        let restored = try JSONDecoder().decode(Conversation.self, from: data)

        XCTAssertEqual(restored.negativePromptOverride, "blurry, watermark")
    }
}
