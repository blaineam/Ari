//
//  ModelSelectionHelperTests.swift
//  AriTests
//
//  Automatic model choice ("Auto") and the model pickers' labels. The
//  invariants that matter: Auto only ever picks a model the provider's list
//  actually offers, every offered model has a human label, and self-hosted
//  providers never get a cloud model id forced on them.
//

import XCTest
@testable import Ari

final class ModelSelectionHelperTests: XCTestCase {

    private let catalogs: [(ModelProvider, [String])] = [
        (.openai, ModelSelectionHelper.openAIModels),
        (.grok, ModelSelectionHelper.grokModels),
        (.anthropic, ModelSelectionHelper.anthropicModels),
        (.gemini, ModelSelectionHelper.geminiModels),
    ]

    private let prompts = [
        "hi",
        "Write a Swift function that parses JSON and fix this bug ```let x = 1```",
        "Research the history of the printing press and compare sources",
        "Write a poem about the sea",
        "Calculate the integral of x squared and prove the result",
        "Analyze this quarterly data and summarize the trends",
        String(repeating: "Explain step by step why the reasoning in this long argument holds. ", count: 10),
        String(repeating: "Please research and analyze the following detailed report carefully. ", count: 10),
    ]

    func testAutoOnlyPicksModelsTheProviderOffers() {
        for (provider, models) in catalogs {
            for prompt in prompts {
                let picked = ModelSelectionHelper.selectOptimalModel(for: prompt, provider: provider)
                XCTAssertTrue(models.contains(picked),
                              "\(provider) auto-picked \(picked), which its model list doesn't offer (prompt: \(prompt.prefix(30)))")
            }
        }
    }

    func testEveryOfferedModelHasAHumanLabel() {
        for (provider, models) in catalogs {
            for model in models {
                XCTAssertNotEqual(ModelSelectionHelper.getDisplayName(for: model, provider: provider), model,
                                  "\(model) would show its raw id in the picker")
            }
        }
    }

    func testModelListsHaveNoDuplicates() {
        for (provider, models) in catalogs {
            XCTAssertEqual(Set(models).count, models.count, "\(provider) lists a model twice")
        }
    }

    func testSelfHostedProvidersAreNeverAutoSelected() {
        for provider in [ModelProvider.ollama, .openAICompatible, .local, .appleIntelligence, .drawThings, .bedrock] {
            XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "write code", provider: provider), "")
        }
    }

    func testRoutingByPromptKind() {
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "hi", provider: .openai), "gpt-6-luna",
                       "a short chat goes to the cheapest model")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "fix this ```code```", provider: .openai), "gpt-6.1-sol")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "hi", provider: .anthropic), "claude-haiku-5-5")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "fix this ```code```", provider: .anthropic), "claude-sonnet-5-5")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "hi", provider: .claudeAgent), "haiku",
                       "Claude Agent takes CLI aliases, not model ids")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "hi", provider: .grok), "grok-4.7")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(for: "hi", provider: .gemini), "gemini-3.1-flash-lite")
        XCTAssertEqual(ModelSelectionHelper.selectOptimalModel(
            for: String(repeating: "Research and analyze this report step by step. ", count: 12), provider: .gemini), "gemini-4-argon")
    }

    func testGrokVisionModelsAreAllChatModelsInTheList() {
        XCTAssertTrue(ModelSelectionHelper.grokVisionChatModels.isSubset(of: Set(ModelSelectionHelper.grokModels)))
        XCTAssertTrue(ModelSelectionHelper.grokModels.contains(ModelSelectionHelper.grokDefaultChatModel))
    }

    func testGeminiMediaGatesCoverTheCurrentAndRetiredIds() {
        XCTAssertTrue(ModelSelectionHelper.geminiModels.contains(ModelSelectionHelper.geminiDefaultChatModel))
        XCTAssertTrue(ModelSelectionHelper.geminiModels.contains(ModelSelectionHelper.geminiDefaultVideoModel))
        for id in ["gemini-nano-banana-2.1", "gemini-3-pro-image", "gemini-3.1-flash-lite-image", "imagen-4"] {
            XCTAssertTrue(ModelSelectionHelper.isGeminiImageModel(id), id)
            XCTAssertFalse(ModelSelectionHelper.isGeminiVideoModel(id), id)
        }
        for id in ["gemini-omni-1.1-flash", "veo-3.1-generate-preview"] {
            XCTAssertTrue(ModelSelectionHelper.isGeminiVideoModel(id), id)
            XCTAssertFalse(ModelSelectionHelper.isGeminiImageModel(id), id)
        }
        for id in ["gemini-4-argon", "gemini-3.8-flash", "gemini-3.1-flash-lite"] {
            XCTAssertFalse(ModelSelectionHelper.isGeminiMediaModel(id), id)
        }
    }
}
