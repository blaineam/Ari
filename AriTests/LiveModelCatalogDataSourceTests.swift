//
//  LiveModelCatalogDataSourceTests.swift
//  AriTests
//
//  The production data source behind Shortcuts' model picker: it must read
//  the same defaults/keychain the app writes, with the same fallbacks.
//

import XCTest
@testable import Ari

@MainActor
final class LiveModelCatalogDataSourceTests: XCTestCase {

    private static let keys = [
        "SelectedCloudProvider", "UseSelectedModel", "SelectedLocalModel",
        "SelectedOpenAIModel", "SelectedAnthropicModel", "SelectedGrokModel",
        "SelectedGeminiModel", "SelectedOllamaModel", "SelectedBedrockModel",
        "SelectedDrawThingsModel", "SelectedClaudeAgentModel", "DrawThings_Server_URL",
    ]
    private static let keychainKeys = [
        KeychainManager.openAIAPIKey, KeychainManager.anthropicAPIKey,
        KeychainManager.geminiAPIKey,
    ]
    private var saved: SavedDefaults!
    private let source = LiveModelCatalogDataSource()

    override func setUp() async throws {
        try await super.setUp()
        saved = SavedDefaults(Self.keys)
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
    }

    override func tearDown() async throws {
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        saved.restore()
        try await super.tearDown()
    }

    func testFallbackModelIDsWhenNothingIsStored() {
        XCTAssertEqual(source.selectedModelID(for: .openai), "gpt-5.5")
        XCTAssertEqual(source.selectedModelID(for: .anthropic), "claude-sonnet-5")
        XCTAssertEqual(source.selectedModelID(for: .grok), "grok-4.5")
        XCTAssertEqual(source.selectedModelID(for: .gemini), ModelSelectionHelper.geminiDefaultChatModel)
        XCTAssertEqual(source.selectedModelID(for: .ollama), "llama3.2")
        XCTAssertEqual(source.selectedModelID(for: .bedrock), "anthropic.claude-sonnet-4-6-v1:0")
        XCTAssertEqual(source.selectedModelID(for: .drawThings), "draw-things")
        XCTAssertEqual(source.selectedModelID(for: .claudeAgent), "sonnet")
        XCTAssertEqual(source.selectedModelID(for: .appleIntelligence), ModelCatalog.appleIntelligenceModelID)
        XCTAssertEqual(source.selectedModelID(for: .local), MLXModelRegistry.recommendedLocalModelName)
    }

    func testStoredSelectionsWinOverFallbacks() {
        let d = UserDefaults.standard
        d.set("gpt-x", forKey: "SelectedOpenAIModel")
        d.set("claude-x", forKey: "SelectedAnthropicModel")
        d.set("grok-x", forKey: "SelectedGrokModel")
        d.set("gemini-x", forKey: "SelectedGeminiModel")
        d.set("qwen3", forKey: "SelectedOllamaModel")
        d.set("my-local", forKey: "SelectedLocalModel")
        d.set("bedrock-x", forKey: "SelectedBedrockModel")
        d.set("flux", forKey: "SelectedDrawThingsModel")
        d.set("opus", forKey: "SelectedClaudeAgentModel")
        XCTAssertEqual(source.selectedModelID(for: .openai), "gpt-x")
        XCTAssertEqual(source.selectedModelID(for: .anthropic), "claude-x")
        XCTAssertEqual(source.selectedModelID(for: .grok), "grok-x")
        XCTAssertEqual(source.selectedModelID(for: .gemini), "gemini-x")
        XCTAssertEqual(source.selectedModelID(for: .ollama), "qwen3")
        XCTAssertEqual(source.configuredOllamaModel, "qwen3")
        XCTAssertEqual(source.selectedModelID(for: .local), "my-local")
        XCTAssertEqual(source.selectedModelID(for: .bedrock), "bedrock-x")
        XCTAssertEqual(source.selectedModelID(for: .drawThings), "flux")
        XCTAssertEqual(source.selectedDrawThingsModel, "flux")
        XCTAssertEqual(source.selectedModelID(for: .claudeAgent), "opus")
    }

    func testEmptyDrawThingsSelectionFallsBackToDefaultName() {
        UserDefaults.standard.set("", forKey: "SelectedDrawThingsModel")
        XCTAssertEqual(source.selectedDrawThingsModel, "draw-things")
    }

    func testSelectedProviderParsesStoredRawValueAndDefaultsToLocal() {
        XCTAssertEqual(source.selectedProvider, .local)
        UserDefaults.standard.set(ModelProvider.anthropic.rawValue, forKey: "SelectedCloudProvider")
        XCTAssertEqual(source.selectedProvider, .anthropic)
        UserDefaults.standard.set("not-a-provider", forKey: "SelectedCloudProvider")
        XCTAssertEqual(source.selectedProvider, .local)
    }

    func testUseSelectedModelFlag() {
        XCTAssertFalse(source.useSelectedModel)
        UserDefaults.standard.set(true, forKey: "UseSelectedModel")
        XCTAssertTrue(source.useSelectedModel)
    }

    func testDrawThingsConfiguredOnlyWithANonEmptyServerURL() {
        XCTAssertFalse(source.drawThingsServerConfigured)
        UserDefaults.standard.set("", forKey: "DrawThings_Server_URL")
        XCTAssertFalse(source.drawThingsServerConfigured)
        UserDefaults.standard.set("http://10.0.0.5:7888", forKey: "DrawThings_Server_URL")
        XCTAssertTrue(source.drawThingsServerConfigured)
    }

    func testHasAPIKeyReadsEachProvidersKeychainSlot() {
        for provider in [ModelProvider.openai, .anthropic, .gemini] {
            XCTAssertFalse(source.hasAPIKey(provider))
        }
        _ = KeychainManager.shared.setString("sk-1", forKey: KeychainManager.openAIAPIKey)
        XCTAssertTrue(source.hasAPIKey(.openai))
        XCTAssertFalse(source.hasAPIKey(.anthropic), "a key for one provider must not satisfy another")
        _ = KeychainManager.shared.setString("", forKey: KeychainManager.anthropicAPIKey)
        XCTAssertFalse(source.hasAPIKey(.anthropic), "an empty stored key is not a key")
        _ = KeychainManager.shared.setString("g-1", forKey: KeychainManager.geminiAPIKey)
        XCTAssertTrue(source.hasAPIKey(.gemini))
    }

    func testProvidersWithoutAKeychainSlotReportNoKey() {
        XCTAssertFalse(source.hasAPIKey(.ollama))
        XCTAssertFalse(source.hasAPIKey(.local))
        XCTAssertFalse(source.hasAPIKey(.drawThings))
    }

    func testLocalModelThatIsNotDownloadedGivesAnActionableError() async {
        let model = IntentModelRouter.ResolvedModel(
            provider: .local, modelID: "no-such-model-\(UUID().uuidString)", displayName: "Ghost Model")
        do {
            _ = try await IntentModelRouter.respond(to: "hi", model: model)
            XCTFail("expected a not-downloaded error")
        } catch {
            XCTAssertTrue("\(error)".contains("Ghost Model") || error.localizedDescription.contains("Ghost Model"),
                          "error should name the model: \(error)")
        }
    }
}
