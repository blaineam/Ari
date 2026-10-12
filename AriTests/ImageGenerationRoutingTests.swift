//
//  ImageGenerationRoutingTests.swift
//  AriTests
//
//  Which engine makes a picture for a send: the conversation's own provider
//  when it makes pictures (a missing OpenAI or Gemini key is an error, not a
//  reason to switch), the on-device model for a local conversation, and the
//  fallback order of Draw Things, Grok, OpenAI when the conversation named
//  none. Keys are passed in as closures, so nothing here reads a keychain
//  and unused providers' keys are never looked up.
//

import XCTest
@testable import Ari

final class ImageGenerationRoutingTests: XCTestCase {

    private func explicit(
        _ provider: ModelProvider, model: String = "m", onDevice: String? = nil, drawThings: String = "",
        grok: String? = nil, openAI: String? = nil, gemini: String? = nil
    ) -> ImageGenerationRoute? {
        ImageGenerationRouting.explicitRoute(
            provider: provider, model: model, onDeviceModelName: onDevice, drawThingsModel: drawThings,
            grokKey: { grok }, openAIKey: { openAI }, geminiKey: { gemini })
    }

    func testHostedProvidersKeepTheirModelAndKey() {
        XCTAssertEqual(explicit(.openai, model: "gpt-image-2", openAI: "sk"),
                       ImageGenerationRoute(provider: .openai, model: "gpt-image-2", apiKey: "sk", isExplicit: true))
        XCTAssertEqual(explicit(.gemini, model: "gemini-image", gemini: "g"),
                       ImageGenerationRoute(provider: .gemini, model: "gemini-image", apiKey: "g", isExplicit: true))
        XCTAssertEqual(explicit(.grok, model: "grok-imagine-image", grok: "x"),
                       ImageGenerationRoute(provider: .grok, model: "grok-imagine-image", apiKey: "x", isExplicit: true))
    }

    func testAMissingOpenAIOrGeminiKeyIsStillAnExplicitChoice() {
        let openAI = explicit(.openai, openAI: nil)
        XCTAssertEqual(openAI?.isExplicit, true, "an error is reported rather than switching provider")
        XCTAssertNil(openAI?.apiKey)
        XCTAssertEqual(explicit(.gemini, gemini: "")?.apiKey, "")
    }

    func testGrokWithoutCredentialsFallsThrough() {
        XCTAssertNil(explicit(.grok, grok: nil))
        XCTAssertNil(explicit(.grok, grok: ""))
    }

    func testDrawThingsNeedsNoKeyAndNamesItsModel() {
        XCTAssertEqual(explicit(.drawThings, drawThings: "flux.ckpt"),
                       ImageGenerationRoute(provider: .drawThings, model: "flux.ckpt", apiKey: "local", isExplicit: true))
        XCTAssertEqual(explicit(.drawThings, drawThings: "")?.model, "draw-things")
    }

    func testLocalAndAppleConversationsUseTheOnDeviceModelOnlyIfThereIsOne() {
        for provider in [ModelProvider.local, .appleIntelligence] {
            XCTAssertEqual(explicit(provider, onDevice: "SD 2.1"),
                           ImageGenerationRoute(provider: .local, model: "SD 2.1", apiKey: "local", isExplicit: true))
            XCTAssertNil(explicit(provider, onDevice: nil), "\(provider): no picture model, so the fallbacks apply")
        }
    }

    func testProvidersThatCannotMakePicturesNameNoRoute() {
        for provider in [ModelProvider.anthropic, .claudeAgent, .ollama, .openAICompatible, .bedrock] {
            XCTAssertNil(explicit(provider, grok: "x", openAI: "sk", gemini: "g"), "\(provider)")
        }
    }

    func testKeysOfUnusedProvidersAreNeverLookedUp() {
        var asked: [String] = []
        _ = ImageGenerationRouting.explicitRoute(
            provider: .openai, model: "m", onDeviceModelName: nil, drawThingsModel: "",
            grokKey: { asked.append("grok"); return nil }, openAIKey: { asked.append("openai"); return "k" },
            geminiKey: { asked.append("gemini"); return nil })
        XCTAssertEqual(asked, ["openai"])
    }

    func testTheFallbackOrderIsDrawThingsThenGrokThenOpenAI() {
        func fallback(url: String = "", dt: String = "", grok: String? = nil, openAI: String? = nil) -> ImageGenerationRoute? {
            ImageGenerationRouting.fallbackRoute(
                drawThingsServerURL: url, drawThingsModel: dt, grokKey: { grok }, grokModel: "grok-m",
                openAIKey: { openAI }, openAIModel: "openai-m")
        }
        XCTAssertEqual(fallback(url: "http://mac:7888", dt: "flux", grok: "x", openAI: "k"),
                       ImageGenerationRoute(provider: .drawThings, model: "flux", apiKey: "local", isExplicit: false))
        XCTAssertEqual(fallback(url: "http://mac:7888")?.model, "draw-things")
        XCTAssertEqual(fallback(grok: "x", openAI: "k"),
                       ImageGenerationRoute(provider: .grok, model: "grok-m", apiKey: "x", isExplicit: false))
        XCTAssertEqual(fallback(grok: "", openAI: "k"),
                       ImageGenerationRoute(provider: .openai, model: "openai-m", apiKey: "k", isExplicit: false))
        XCTAssertNil(fallback(openAI: ""), "nothing configured")
        XCTAssertNil(fallback())
    }
}
