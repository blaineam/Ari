//
//  ChatSendPolicyTests.swift
//  AriTests
//
//  The decisions ChatView makes on a send, pulled out of the view so they can
//  be checked without one: whether the conversation's model makes pictures or
//  video, whether the wording asks for a picture, whether the model takes an
//  attached image, what of a reply is still left to speak, and which prompts a
//  remote dispatch queues for a template or a repeat.
//

import XCTest
@testable import Ari

final class ChatSendPolicyTests: XCTestCase {

    // MARK: Picture requests

    private func type(_ text: String, _ provider: ModelProvider, _ model: String, code: Bool = false) -> ChatView.ImageDetectionResult {
        ChatSendPolicy.imageGenerationType(text, provider: provider, model: model, codeModeActive: code)
    }

    func testImageOnlyModelsAlwaysMakePictures() {
        XCTAssertEqual(type("hello", .drawThings, "anything"), .modelBased)
        XCTAssertEqual(type("hello", .openai, "gpt-image-2"), .modelBased)
        XCTAssertEqual(type("hello", .grok, "grok-imagine-image"), .modelBased)
        XCTAssertEqual(type("hello", .gemini, "gemini-2.5-flash-image"), .modelBased)
        XCTAssertEqual(type("hello", .gemini, "imagen-4.0-generate"), .modelBased)
    }

    func testChatModelsOnlyMakePicturesWhenAskedInWords() {
        XCTAssertEqual(type("hello there", .openai, "gpt-5.5"), .none)
        XCTAssertEqual(type("Draw a picture of a fox", .openai, "gpt-5.5"), .keywordBased)
        XCTAssertEqual(type("generate an illustration", .anthropic, "claude"), .keywordBased)
        XCTAssertEqual(type("draw me something", .anthropic, "claude"), .none, "an action with no picture noun")
        XCTAssertEqual(type("what is in this image?", .anthropic, "claude"), .none, "a noun with no action")
    }

    func testAskingForAPromptIsNeverAPicture() {
        XCTAssertEqual(type("Write a prompt to generate an image of a fox", .openai, "gpt-5.5"), .none)
        XCTAssertEqual(type("give me a midjourney prompt for a painting", .drawThings, "x"), .none,
                       "wins even over an image-only model")
    }

    func testCodeModeSuppressesKeywordDetectionButNotImageModels() {
        XCTAssertEqual(type("create an image loader class", .anthropic, "claude", code: true), .none)
        XCTAssertEqual(type("create an image", .openai, "gpt-image-2", code: true), .modelBased)
    }

    // MARK: Video requests

    func testOnlyAnExplicitVideoModelMakesVideo() {
        XCTAssertFalse(ChatSendPolicy.isVideoGenerationRequest(provider: .openai, model: "sora-2"),
                       "OpenAI shut Sora and the Videos API down on 2026-09-24; a stored sora-2 is a plain chat")
        XCTAssertFalse(ChatSendPolicy.isVideoGenerationRequest(provider: .openai, model: "sora-2-pro"))
        XCTAssertTrue(ChatSendPolicy.isVideoGenerationRequest(provider: .grok, model: "grok-imagine-video-1.5"))
        XCTAssertTrue(ChatSendPolicy.isVideoGenerationRequest(provider: .gemini, model: "gemini-omni-1.1-flash"))
        XCTAssertTrue(ChatSendPolicy.isVideoGenerationRequest(provider: .gemini, model: "veo-3.1-generate-preview"), "a stored Veo id is still a video choice")
        XCTAssertFalse(ChatSendPolicy.isVideoGenerationRequest(provider: .openai, model: "gpt-5.5"))
        XCTAssertFalse(ChatSendPolicy.isVideoGenerationRequest(provider: .grok, model: "grok-imagine-image"))
        XCTAssertFalse(ChatSendPolicy.isVideoGenerationRequest(provider: .anthropic, model: "sora-2"),
                       "the model name alone is not enough; it has to be that provider's")
    }

    // MARK: Vision

    private func vision(
        _ provider: ModelProvider, openAI: String = "", grok: String = "", local: String = "",
        localVision: Bool = false, apple: Bool = true, llama: Bool = false
    ) -> Bool {
        ChatSendPolicy.modelSupportsVision(
            provider: provider, openAIModel: openAI, grokModel: grok, localModel: local,
            localVisionEnabled: localVision, appleIntelligenceAvailable: apple, llamaHasVision: { _ in llama }
        )
    }

    func testCloudProvidersVision() {
        XCTAssertTrue(vision(.openai, openAI: ModelSelectionHelper.openAIModels[0]))
        XCTAssertFalse(vision(.openai, openAI: "not-a-model"))
        XCTAssertTrue(vision(.grok, grok: "grok-4.5"))
        XCTAssertFalse(vision(.grok, grok: "grok-imagine-video"), "Imagine generators don't read pictures")
        for provider in [ModelProvider.anthropic, .claudeAgent, .gemini, .ollama, .openAICompatible, .drawThings] {
            XCTAssertTrue(vision(provider), "\(provider)")
        }
        XCTAssertFalse(vision(.bedrock))
        XCTAssertTrue(vision(.appleIntelligence, apple: true))
        XCTAssertFalse(vision(.appleIntelligence, apple: false))
    }

    func testLocalModelsVisionByNameRegistryOrLlama() {
        XCTAssertTrue(vision(.local, local: "Qwen2.5-VL-7B"))
        XCTAssertTrue(vision(.local, local: "SmolVLM-Instruct"))
        XCTAssertTrue(vision(.local, local: "gemma-3-4b-it"))
        XCTAssertFalse(vision(.local, local: "gemma-3n-E2B"), "Gemma 3n is text-only here")
        XCTAssertFalse(vision(.local, local: "Llama-3.2-3B"))
        XCTAssertFalse(vision(.local, local: "Llama-3.2-3B", localVision: false, llama: true),
                       "llama.cpp vision only when it is switched on")
        XCTAssertTrue(vision(.local, local: "Llama-3.2-3B", localVision: true, llama: true))
        XCTAssertFalse(vision(.local, local: "Llama-3.2-3B", localVision: true, llama: false))
    }

    // MARK: Content screen

    func testInappropriateContentHasSafeContexts() {
        XCTAssertTrue(ChatSendPolicy.containsInappropriateContent("show me PORN"))
        XCTAssertFalse(ChatSendPolicy.containsInappropriateContent("how do I prevent suicide"))
        XCTAssertFalse(ChatSendPolicy.containsInappropriateContent("a murder mystery story"))
        XCTAssertFalse(ChatSendPolicy.containsInappropriateContent("what's the weather"))
    }

    // MARK: Speech

    func testOnlyTheUnspokenTailIsSpoken() {
        XCTAssertEqual(ChatSendPolicy.textToSpeak("Hello there. How are you?", alreadySaid: "Hello there."),
                       "How are you?")
        XCTAssertEqual(ChatSendPolicy.textToSpeak("Hello   there.\nHow are you?", alreadySaid: "Hello there."),
                       "How are you?", "whitespace differences don't defeat the prefix match")
        XCTAssertNil(ChatSendPolicy.textToSpeak("Hello there.", alreadySaid: "Hello there."), "all said already")
        XCTAssertNil(ChatSendPolicy.textToSpeak("there", alreadySaid: "Hello there. Bye."), "a fragment already voiced")
        XCTAssertEqual(ChatSendPolicy.textToSpeak("New  text", alreadySaid: "Old"), "New  text",
                       "unrelated text is spoken as given")
        XCTAssertEqual(ChatSendPolicy.textToSpeak("First", alreadySaid: ""), "First")
        XCTAssertEqual(ChatSendPolicy.collapseWhitespace("  a \n\t b  "), "a b")
    }

    // MARK: Remote dispatch planning

    func testDispatchExpandsTemplatesWithOrWithoutThePrefix() {
        let prefixed = ChatSendPolicy.remoteDispatchPrompts(
            for: "templated: a {b,c}", disableTemplate: false, executionType: .template, repeatCount: 1)
        XCTAssertTrue(prefixed.isTemplate)
        XCTAssertEqual(prefixed.prompts, ["a b", "a c"])

        let raw = ChatSendPolicy.remoteDispatchPrompts(
            for: "a {b,c}", disableTemplate: false, executionType: .single, repeatCount: 1)
        XCTAssertTrue(raw.isTemplate)
        XCTAssertEqual(raw.prompts, ["a b", "a c"])
    }

    func testDispatchKeepsTheTextWhenTemplatingIsOffOrSingle() {
        let off = ChatSendPolicy.remoteDispatchPrompts(
            for: "a {b,c}", disableTemplate: true, executionType: .single, repeatCount: 1)
        XCTAssertFalse(off.isTemplate)
        XCTAssertEqual(off.prompts, ["a {b,c}"])

        let plain = ChatSendPolicy.remoteDispatchPrompts(
            for: "just text", disableTemplate: false, executionType: .single, repeatCount: 1)
        XCTAssertFalse(plain.isTemplate)
        XCTAssertEqual(plain.prompts, ["just text"])

        let single = ChatSendPolicy.remoteDispatchPrompts(
            for: "templated: only {one}", disableTemplate: false, executionType: .template, repeatCount: 1)
        XCTAssertTrue(single.isTemplate)
        XCTAssertEqual(single.prompts, ["templated: only {one}"], "one permutation is sent as typed")
    }

    func testDispatchRepeatsTheWholeList() {
        let repeated = ChatSendPolicy.remoteDispatchPrompts(
            for: "a {b,c}", disableTemplate: false, executionType: .repeat, repeatCount: 3)
        XCTAssertEqual(repeated.prompts, ["a b", "a c", "a b", "a c", "a b", "a c"])

        let once = ChatSendPolicy.remoteDispatchPrompts(
            for: "x", disableTemplate: false, executionType: .single, repeatCount: 3)
        XCTAssertEqual(once.prompts, ["x"], "a repeat count only applies to a repeat")
    }

    // MARK: Agentic loop helpers

    func testScreenshotMarkersAreExtracted() {
        let text = "ok screenshot saved: a.png (~10 KB) — attached\nthen screenshot saved: b.png"
        XCTAssertEqual(ChatView.extractScreenshotFilenames(from: text), ["a.png", "b.png"])
        XCTAssertEqual(ChatView.extractScreenshotFilenames(from: "nothing here"), [])
        XCTAssertEqual(ChatView.extractScreenshotFilenames(from: "screenshot saved:  "), [])
    }

    func testViewImageMarkersAreExtractedAlongsideScreenshots() {
        // view_image attaches with "image saved:", the browser with
        // "screenshot saved:"; one round can contain both, in order.
        let text = "[image saved: seen.png (~3 KB) — attached] then screenshot saved: shot.png (~9 KB)"
        XCTAssertEqual(ChatView.extractImageAttachmentFilenames(from: text), ["seen.png", "shot.png"])
        XCTAssertEqual(ChatView.extractImageAttachmentFilenames(from: "image saved:  "), [])
    }

    func testToolNudgeOnlyForIntentWithoutTools() {
        XCTAssertFalse(ChatView.responseNeedsToolNudge(""))
        XCTAssertFalse(ChatView.responseNeedsToolNudge(#"{"tool": "read_file"}"#))
        XCTAssertFalse(ChatView.responseNeedsToolNudge("<function_calls>…"))
        XCTAssertTrue(ChatView.responseNeedsToolNudge("I'll dig into the code and report back."))
        XCTAssertTrue(ChatView.responseNeedsToolNudge("Sure."), "a short non-answer in a code session")
        let long = String(repeating: "This is a full explanation with plenty of detail. ", count: 10)
        XCTAssertFalse(ChatView.responseNeedsToolNudge(long), "a real answer is left alone")
        XCTAssertFalse(ChatView.responseNeedsToolNudge("```swift\nlet x = 1\n```"), "code is an answer")
    }

    // MARK: Gallery index

    func testGalleryIndexIsClampedOrAbsent() {
        XCTAssertNil(MediaGalleryIndexPolicy.initialIndex(storedIndex: 3, itemCount: 0))
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: nil, itemCount: 4), 0)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 9, itemCount: 4), 3)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: -2, itemCount: 4), 0)
        XCTAssertEqual(MediaGalleryIndexPolicy.initialIndex(storedIndex: 2, itemCount: 4), 2)
    }
}
