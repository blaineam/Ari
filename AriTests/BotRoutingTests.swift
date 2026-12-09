//
//  BotRoutingTests.swift
//  AriTests
//
//  Bot is the chat's dispatcher: it snapshots the provider/model settings when
//  it is created, routes each turn to the right client, coerces image/video
//  model selections back to a chat model, applies Fortress Mode, and turns a
//  provider failure into a readable message. These tests drive Bot.respond
//  end to end against ProviderStub with keys in the (in-memory) test keychain.
//
//  Local MLX and Apple Intelligence turns are not driven here: the first
//  aborts in the Simulator and the second depends on the host's Apple
//  Intelligence state.
//

import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Ari

@MainActor
final class BotRoutingTests: XCTestCase {

    private static let defaultsKeys = [
        "UseSelectedModel", "SelectedCloudProvider", "SelectedOpenAIModel", "SelectedGrokModel",
        "SelectedAnthropicModel", "SelectedClaudeAgentModel", "SelectedGeminiModel", "SelectedOllamaModel",
        CustomEndpointSettings.selectedModelKey, "AutoSelectOpenAI", "AutoSelectGrok", "AutoSelectAnthropic",
        "AutoSelectGemini", "SelectedBedrockModel", "SelectedBedrockRegion", "BedrockUseFIPS", "BedrockAuthMode",
        "Ollama_Base_URL", "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "com.apple.configuration.managed", "Grok_Prefer_SuperGrok_OAuth", "Grok_SuperGrok_Only_No_API_Key",
        CustomEndpointRegistry.endpointsKey, CustomEndpointSettings.baseURLKey,
        "Ari.SessionMemory.enabled", "AppStoreRating_LastReviewRequestDate",
    ]

    private static let keychainKeys = [
        KeychainManager.openAIAPIKey, KeychainManager.anthropicAPIKey, KeychainManager.grokAPIKey,
        KeychainManager.geminiAPIKey, KeychainManager.bedrockAPIKey, KeychainManager.bedrockAccessKeyID,
        KeychainManager.bedrockSecretAccessKey, KeychainManager.bedrockSessionToken,
        KeychainManager.grokOAuthAccessToken, KeychainManager.grokOAuthExpiresAt,
    ]

    private var defaults: SavedDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = SavedDefaults(Self.defaultsKeys)
        // Keep StoreKit's review sheet out of the test host and memory out of prompts.
        UserDefaults.standard.set(Date(), forKey: "AppStoreRating_LastReviewRequestDate")
        UserDefaults.standard.set(false, forKey: "Ari.SessionMemory.enabled")
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        CustomEndpointRegistry.invalidateAPIKeyCache(for: "bot-endpoint")
        ProviderStub.install()
        ProviderStub.requiredBodyMarker = "zqbot"
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        defaults.restore()
        try await super.tearDown()
    }

    // MARK: helpers

    private func makeBot(_ provider: ModelProvider, configure: () -> Void = {}) -> Bot {
        UserDefaults.standard.set(true, forKey: "UseSelectedModel")
        UserDefaults.standard.set(provider.rawValue, forKey: "SelectedCloudProvider")
        configure()
        return Bot(nil, false, nil, false)
    }

    private func setKey(_ key: String, _ value: String = "test-key") {
        KeychainManager.shared.setString(value, forKey: key)
    }

    private func openAIStream(_ text: String) -> ProviderStub.Reply {
        .text("data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\ndata: [DONE]\n\n")
    }

    private func output(_ bot: Bot) -> String { bot.selectedModelClient.output }

    // MARK: - Provider bookkeeping

    func testOnlyResourceLimitedProvidersAreSerialized() {
        let id = UUID()
        for provider in [ModelProvider.openai, .anthropic, .grok, .gemini, .bedrock, .appleIntelligence] {
            Bot.markProviderBusy(provider, conversationID: id)
            XCTAssertTrue(Bot.canUseProvider(provider), "\(provider) handles parallel requests")
            XCTAssertNil(Bot.getConversationUsingProvider(provider))
        }
        for provider in [ModelProvider.local, .ollama, .openAICompatible, .drawThings, .claudeAgent] {
            XCTAssertTrue(Bot.canUseProvider(provider))
            Bot.markProviderBusy(provider, conversationID: id)
            XCTAssertFalse(Bot.canUseProvider(provider), "\(provider) runs one turn at a time")
            XCTAssertEqual(Bot.getConversationUsingProvider(provider), id)
            Bot.markProviderAvailable(provider)
            XCTAssertTrue(Bot.canUseProvider(provider))
        }
    }

    func testRespondReleasesTheProviderItMarkedBusy() async {
        UserDefaults.standard.set("http://localhost:11434", forKey: "Ollama_Base_URL")
        ProviderStub.enqueue(.text("{\"message\":{\"content\":\"hello back\"},\"done\":true}\n"))
        let bot = makeBot(.ollama)
        await bot.respond(to: "hello zqbot", conversationID: UUID())
        XCTAssertTrue(Bot.canUseProvider(.ollama))
        XCTAssertEqual(output(bot), "hello back")
        XCTAssertEqual(bot.lastUsedProvider, .ollama)
        XCTAssertEqual(bot.lastUsedModel, "llama3.2")
        XCTAssertFalse(bot.working)
    }

    // MARK: - Settings snapshot

    func testSettingsAreLockedAtCreationAndMigrateOldGeminiNames() {
        UserDefaults.standard.set("gemini-2.5-flash", forKey: "SelectedGeminiModel")
        UserDefaults.standard.set("gpt-5.4", forKey: "SelectedOpenAIModel")
        let bot = makeBot(.openai)
        XCTAssertEqual(bot.selectedGeminiModel, "gemini-3.6-flash", "retired Gemini ids move forward")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedGeminiModel"), "gemini-3.6-flash")

        UserDefaults.standard.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        XCTAssertEqual(bot.selectedOpenAIModel, "gpt-5.4", "a later global change doesn't leak into a live Bot")

        bot.selectedOpenAIModel = "gpt-5.1"
        bot.selectedGrokModel = "grok-4.3"
        bot.selectedAnthropicModel = "claude-opus-5"
        bot.selectedClaudeAgentModel = "opus"
        bot.selectedOllamaModel = "qwen3"
        bot.selectedCustomEndpointModel = "e::m"
        bot.selectedGeminiModel = "gemini-3.8-flash"
        bot.selectedBedrockModel = "meta.llama3-1-8b-instruct-v1:0"
        bot.autoSelectOpenAI = true
        bot.autoSelectGrok = true
        bot.autoSelectAnthropic = true
        bot.autoSelectGemini = true
        bot.useSelectedModel = false
        bot.selectedCloudProvider = .gemini
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedOpenAIModel"), "gpt-5.5",
                       "writes go to the instance, never back to the global setting")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedCloudProvider"), ModelProvider.openai.rawValue)
        XCTAssertEqual([bot.selectedOpenAIModel, bot.selectedGrokModel, bot.selectedAnthropicModel, bot.selectedClaudeAgentModel,
                        bot.selectedOllamaModel, bot.selectedCustomEndpointModel, bot.selectedGeminiModel, bot.selectedBedrockModel],
                       ["gpt-5.1", "grok-4.3", "claude-opus-5", "opus", "qwen3", "e::m", "gemini-3.8-flash", "meta.llama3-1-8b-instruct-v1:0"])
        XCTAssertTrue(bot.autoSelectOpenAI && bot.autoSelectGrok && bot.autoSelectAnthropic && bot.autoSelectGemini)
        XCTAssertFalse(bot.useSelectedModel)
        XCTAssertEqual(bot.selectedCloudProvider, .gemini)
        XCTAssertFalse(bot.hasLocalModel)
        XCTAssertEqual(bot.selectedBedrockRegion, .usEast1)
        XCTAssertFalse(bot.bedrockUseFIPS)
    }

    func testRemoteDispatchOverridesPickTheSendersModel() {
        let bot = makeBot(.local)
        let cases: [(ModelProvider, String, (Bot) -> String)] = [
            (.openai, "gpt-5.6-sol", { $0.selectedOpenAIModel }),
            (.grok, "grok-4.6", { $0.selectedGrokModel }),
            (.anthropic, "claude-sonnet-5", { $0.selectedAnthropicModel }),
            (.gemini, "gemini-3.7-flash", { $0.selectedGeminiModel }),
            (.ollama, "mistral", { $0.selectedOllamaModel }),
            (.openAICompatible, "ep::qwen", { $0.selectedCustomEndpointModel }),
            (.bedrock, "amazon.titan-text-express-v1", { $0.selectedBedrockModel }),
            (.claudeAgent, "haiku", { $0.selectedClaudeAgentModel }),
        ]
        for (provider, model, read) in cases {
            bot.applyOverrideSettings(provider: provider, model: model)
            XCTAssertEqual(bot.selectedCloudProvider, provider)
            XCTAssertTrue(bot.useSelectedModel)
            XCTAssertEqual(read(bot), model, "\(provider)")
        }
        bot.applyOverrideSettings(provider: .drawThings, model: "sdxl")
        XCTAssertEqual(bot.selectedCloudProvider, .drawThings)
        bot.applyOverrideSettings(provider: .local, model: nil)
        XCTAssertFalse(bot.useSelectedModel, "local means the on-device engine")
    }

    // MARK: - Text turns

    func testOpenAITurnCoercesAnImageModelAndRecordsHistory() async throws {
        setKey(KeychainManager.openAIAPIKey, "sk-bot")
        ProviderStub.enqueue(openAIStream("Paris is the capital."))
        let bot = makeBot(.openai) { UserDefaults.standard.set("gpt-image-2", forKey: "SelectedOpenAIModel") }
        await bot.respond(to: "Capital of France? zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(bot), "Paris is the capital.")
        XCTAssertEqual(bot.lastUsedProvider, .openai)
        XCTAssertEqual(bot.lastUsedModel, "gpt-5.5", "an image model can't chat")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "gpt-5.5")
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer sk-bot")
        XCTAssertEqual(bot.history.map(\.content), ["Capital of France? zqbot", "Paris is the capital."])
    }

    func testAutoSelectPicksTheModelFromThePrompt() async {
        setKey(KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(openAIStream("ok"))
        let bot = makeBot(.openai) { UserDefaults.standard.set(true, forKey: "AutoSelectOpenAI") }
        await bot.respond(to: "hi there zqbot", isUsingSpeech: false)
        XCTAssertEqual(bot.lastUsedModel, ModelSelectionHelper.selectOptimalModel(for: "hi there zqbot", provider: .openai))
    }

    func testMissingKeysExplainWhatToSetUp() async {
        let expectations: [(ModelProvider, String)] = [
            (.openai, "Please set your OpenAI API key"),
            (.grok, "Please sign in with SuperGrok or set your Grok API key"),
            (.anthropic, "Please set your Anthropic API key"),
            (.gemini, "Please set your Gemini API key"),
            (.bedrock, "Please configure your AWS Bedrock credentials in Settings → Cloud Providers"),
            (.drawThings, "Draw Things is only for image generation. Please select a text model."),
        ]
        for (provider, message) in expectations {
            let bot = makeBot(provider)
            await bot.respond(to: "hello zqbot", isUsingSpeech: false)
            XCTAssertEqual(output(bot), message, "\(provider)")
            XCTAssertFalse(bot.working)
            XCTAssertTrue(bot.history.isEmpty)
        }
        let custom = makeBot(.openAICompatible)
        await custom.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertTrue(output(custom).hasPrefix("Add your OpenAI-compatible server URL"))
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "nothing is sent without credentials")
    }

    func testClaudeAgentIsMacOnly() async {
        let bot = makeBot(.claudeAgent)
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(bot), ClaudeAgentError.unsupportedPlatform.errorDescription)
    }

    func testFortressModeBlocksCloudProvidersBeforeAnyRequest() async {
        setKey(KeychainManager.openAIAPIKey)
        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        let bot = makeBot(.openai)
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(bot), FortressMode.shared.blockedMessage(for: .openai))
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testGovCloudOnlyFortressBlocksACommercialBedrockRegion() async {
        UserDefaults.standard.set("bearer", forKey: "BedrockAuthMode")
        setKey(KeychainManager.bedrockAPIKey, "ABSK")
        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        UserDefaults.standard.set(true, forKey: "FortressMode_GovCloudOnly")
        let bot = makeBot(.bedrock) { UserDefaults.standard.set("eu-west-1", forKey: "SelectedBedrockRegion") }
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertTrue(output(bot).contains("Fortress Mode (GovCloud-only) is active"))
        XCTAssertTrue(output(bot).contains("EU (Ireland)"))
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testBedrockBearerTurn() async {
        UserDefaults.standard.set("bearer", forKey: "BedrockAuthMode")
        setKey(KeychainManager.bedrockAPIKey, "ABSK")
        ProviderStub.enqueue(.data(Data()))
        let bot = makeBot(.bedrock) { UserDefaults.standard.set("us-west-2", forKey: "SelectedBedrockRegion") }
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(bot.lastUsedProvider, .bedrock)
        // The default model (Claude Sonnet 5.5) lives on Bedrock's Messages
        // endpoint, where the bearer token travels as x-api-key.
        XCTAssertEqual(ProviderStub.last?.header("x-api-key"), "ABSK")
        XCTAssertNil(ProviderStub.last?.header("Authorization"))
        XCTAssertEqual(ProviderStub.last?.request.url?.host, "bedrock-mantle.us-west-2.api.aws")
        XCTAssertTrue(output(bot).hasPrefix("I need more context"), "an empty stream is replaced by the prompt guide")
    }

    func testGrokGeminiAndAnthropicTurnsCoerceMediaModels() async {
        setKey(KeychainManager.grokAPIKey, "xai-key")
        UserDefaults.standard.set(false, forKey: "Grok_Prefer_SuperGrok_OAuth")
        ProviderStub.enqueue(openAIStream("grok says hi"))
        let grok = makeBot(.grok) { UserDefaults.standard.set("grok-imagine-video", forKey: "SelectedGrokModel") }
        await grok.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(grok), "grok says hi")
        XCTAssertEqual(grok.lastUsedModel, ModelSelectionHelper.grokDefaultChatModel)
        XCTAssertEqual(ProviderStub.last?.request.url?.host, "api.x.ai")

        setKey(KeychainManager.geminiAPIKey, "AIza")
        ProviderStub.enqueue(.text(#"[{"candidates":[{"content":{"parts":[{"text":"gemini says hi"}]}}]}]"#))
        let gemini = makeBot(.gemini) { UserDefaults.standard.set("veo-3.1-generate-preview", forKey: "SelectedGeminiModel") }
        await gemini.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(gemini), "gemini says hi")
        XCTAssertEqual(gemini.lastUsedModel, ModelSelectionHelper.geminiDefaultChatModel,
                       "a media-only Gemini selection answers a text turn on the chat model")

        setKey(KeychainManager.anthropicAPIKey, "sk-ant")
        ProviderStub.enqueue(.text("data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"claude says hi\"}}\n\n"))
        let claude = makeBot(.anthropic) { UserDefaults.standard.set(true, forKey: "AutoSelectAnthropic") }
        await claude.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(claude), "claude says hi")
        XCTAssertEqual(claude.lastUsedModel, ModelSelectionHelper.selectOptimalModel(for: "hello zqbot", provider: .anthropic))
    }

    func testCustomEndpointTurnRecordsTheModelThatActuallyAnswered() async throws {
        let endpoint = CustomEndpoint(id: "bot-endpoint", label: "Studio", baseURL: "http://192.168.1.42:1234/v1",
                                      cachedModels: ["qwen3"])
        CustomEndpointRegistry.endpoints = [endpoint]
        ProviderStub.enqueue(.text("data: {\"model\":\"qwen3-30b-loaded\",\"choices\":[{\"delta\":{\"content\":\"served\"}}]}\n\ndata: [DONE]\n\n"))
        let bot = makeBot(.openAICompatible) {
            UserDefaults.standard.set("bot-endpoint::qwen3", forKey: CustomEndpointSettings.selectedModelKey)
        }
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(output(bot), "served")
        XCTAssertEqual(bot.lastUsedModel, "qwen3-30b-loaded", "LM Studio answers with whatever is loaded")
        XCTAssertEqual(ProviderStub.last?.url, "http://192.168.1.42:1234/v1/chat/completions")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "qwen3")
    }

    func testSubagentTurnsUseTheirOwnPromptAndTools() async throws {
        setKey(KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(openAIStream("sub"))
        let bot = makeBot(.openai)
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "read_file"]]]
        _ = try await CodeSessionManager.shared.withSubagentContext(allowlist: ["read_file"],
                                                                systemPrompt: "SUBAGENT ROLE", nativeTools: tools) {
            await bot.respond(to: "go zqbot", isUsingSpeech: false)
        }
        let body = try XCTUnwrap(ProviderStub.last?.json)
        let system = (body["messages"] as? [[String: Any]])?.first?["content"] as? String
        XCTAssertTrue(system?.hasSuffix("SUBAGENT ROLE") == true)
        XCTAssertEqual((body["tools"] as? [[String: Any]])?.count, 1)
    }

    func testProviderErrorsBecomeReadableMessages() async {
        setKey(KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(.json(["error": ["message": "Incorrect API key provided"]], status: 401))
        let bot = makeBot(.openai)
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertTrue(output(bot).hasPrefix("❌ An error occurred with OpenAI:\n\n**Authentication Failed**"), output(bot))
        XCTAssertTrue(bot.history.isEmpty, "a failed turn is not recorded")
    }

    func testLocalTurnWithNoDownloadedModelExplainsWhy() async {
        UserDefaults.standard.set(false, forKey: "UseSelectedModel")
        let bot = Bot(nil, false, nil, false)
        await bot.respond(to: "hello zqbot", isUsingSpeech: false)
        XCTAssertEqual(bot.lastUsedProvider, .local)
        XCTAssertTrue(bot.output.contains("is not available"), bot.output)
        XCTAssertFalse(bot.working)
    }

    // MARK: - Image turns (iOS)

    #if os(iOS)
    private func photo() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    func testImageTurnsSendTheCompressedPhotoToEachProvider() async throws {
        setKey(KeychainManager.openAIAPIKey)
        setKey(KeychainManager.anthropicAPIKey)
        setKey(KeychainManager.geminiAPIKey)
        setKey(KeychainManager.grokAPIKey)
        UserDefaults.standard.set(false, forKey: "Grok_Prefer_SuperGrok_OAuth")
        UserDefaults.standard.set("http://localhost:11434", forKey: "Ollama_Base_URL")

        ProviderStub.enqueue(openAIStream("an orange square"))
        let openai = makeBot(.openai) { UserDefaults.standard.set("gpt-image-2", forKey: "SelectedOpenAIModel") }
        await openai.respond(to: "what is this? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(openai), "an orange square")
        XCTAssertEqual(openai.lastUsedModel, "gpt-5.5")
        let parts = (ProviderStub.last?.json?["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        XCTAssertTrue((parts?.last?["image_url"] as? [String: Any])?["url"].map { "\($0)".hasPrefix("data:image/jpeg;base64,/9j/") } == true,
                      "the photo goes as JPEG")
        XCTAssertEqual(openai.history.first?.imageDataArray?.count, 1, "the image is kept for later turns")

        ProviderStub.enqueue(openAIStream("grok sees it"))
        let grok = makeBot(.grok) { UserDefaults.standard.set("grok-imagine-image", forKey: "SelectedGrokModel") }
        await grok.respond(to: "what? zqbot", with: photo(), isUsingSpeech: false)
        XCTAssertEqual(output(grok), "grok sees it")
        XCTAssertEqual(grok.lastUsedModel, ModelSelectionHelper.grokDefaultChatModel)

        ProviderStub.enqueue(.text("data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"claude sees it\"}}\n\n"))
        let claude = makeBot(.anthropic)
        await claude.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(claude), "claude sees it")
        let source = ((ProviderStub.last?.json?["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])?.last?["source"]
        XCTAssertNotNil(source)

        ProviderStub.enqueue(.text(#"[{"candidates":[{"content":{"parts":[{"text":"gemini sees it"}]}}]}]"#))
        let gemini = makeBot(.gemini) { UserDefaults.standard.set("gemini-3.1-flash-image", forKey: "SelectedGeminiModel") }
        await gemini.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(gemini), "gemini sees it")
        XCTAssertEqual(gemini.lastUsedModel, ModelSelectionHelper.geminiDefaultChatModel,
                       "a media-only Gemini selection answers a text turn on the chat model")

        ProviderStub.enqueue(.text("{\"message\":{\"content\":\"llava sees it\"},\"done\":true}\n"))
        let ollama = makeBot(.ollama)
        await ollama.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false, conversationID: UUID())
        XCTAssertEqual(output(ollama), "llava sees it")
        let images = (ProviderStub.last?.json?["messages"] as? [[String: Any]])?.last?["images"] as? [String]
        XCTAssertEqual(images?.count, 1)
        XCTAssertTrue(Bot.canUseProvider(.ollama))
    }

    func testImageTurnGatesAndErrors() async {
        for (provider, message) in [(ModelProvider.openai, "Please set your OpenAI API key"),
                                    (.grok, "Please sign in with SuperGrok or set your Grok API key"),
                                    (.anthropic, "Please set your Anthropic API key"),
                                    (.gemini, "Please set your Gemini API key"),
                                    (.bedrock, "Please configure your AWS Bedrock credentials in Settings → Cloud Providers"),
                                    (.drawThings, "Draw Things is only for image generation. Please select a text model.")] {
            let bot = makeBot(provider)
            await bot.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
            XCTAssertEqual(output(bot), message, "\(provider)")
        }
        let custom = makeBot(.openAICompatible)
        await custom.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertTrue(output(custom).hasPrefix("Add your OpenAI-compatible server URL"))

        let agent = makeBot(.claudeAgent)
        await agent.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(agent), ClaudeAgentError.unsupportedPlatform.errorDescription)

        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        let blocked = makeBot(.gemini)
        await blocked.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(blocked), FortressMode.shared.blockedMessage(for: .gemini))
        UserDefaults.standard.set(false, forKey: "FortressMode_Enabled")

        setKey(KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(.text("", status: 503))
        let failing = makeBot(.openai)
        await failing.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertTrue(output(failing).contains("**Server Error**"), output(failing))

        UserDefaults.standard.set(false, forKey: "UseSelectedModel")
        let local = Bot(nil, false, nil, false)
        await local.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertTrue(local.output.contains("is not available"))
    }

    func testImageTurnsToCustomEndpointAndBedrock() async throws {
        CustomEndpointRegistry.endpoints = [CustomEndpoint(id: "bot-endpoint", baseURL: "http://localhost:1234")]
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"local vision\"}}]}\n\n"))
        let custom = makeBot(.openAICompatible) {
            UserDefaults.standard.set("bot-endpoint::llava", forKey: CustomEndpointSettings.selectedModelKey)
        }
        await custom.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertEqual(output(custom), "local vision")
        let parts = (ProviderStub.last?.json?["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)

        UserDefaults.standard.set("bearer", forKey: "BedrockAuthMode")
        setKey(KeychainManager.bedrockAPIKey, "ABSK")
        ProviderStub.enqueue(.text("", status: 400))
        let bedrock = makeBot(.bedrock)
        await bedrock.respond(to: "what? zqbot", with: [photo()], isUsingSpeech: false)
        XCTAssertTrue(output(bedrock).hasPrefix("❌ An error occurred with AWS Bedrock"), output(bedrock))
    }
    #endif

    // MARK: - Error formatting

    func testErrorMessagesNameTheProviderAndTheLikelyCause() {
        let bot = makeBot(.openai)
        struct Plain: LocalizedError { let errorDescription: String? }
        func format(_ text: String, _ provider: ModelProvider = .openai) -> String {
            bot.formatErrorMessage(Plain(errorDescription: text), provider: provider)
        }
        XCTAssertTrue(format("401 Unauthorized").contains("**Authentication Failed**"))
        XCTAssertTrue(format("HTTP 429").contains("**Rate Limit Exceeded**"))
        XCTAssertTrue(format("400: max_tokens too large").contains("doesn't support the requested token limit"))
        XCTAssertTrue(format("Bad request: unknown model").contains("may not be available"))
        XCTAssertTrue(format("400 bad request").contains("parameters may be incorrect"))
        XCTAssertTrue(format("404 not found").contains("**Model or Endpoint Not Found**"))
        XCTAssertTrue(format("HTTP 502").contains("**Server Error**"))
        XCTAssertTrue(format("The request timed out.").contains("**Request Timeout**"))
        XCTAssertTrue(format("The network connection was lost.").contains("**Connection Error**"))
        XCTAssertTrue(format("Could not decode JSON").contains("**Response Format Error**"))
        XCTAssertTrue(format("Something odd").hasSuffix("Something odd"))
        XCTAssertFalse(format("Something odd").contains("**Debug:**"))

        let backend = bot.formatErrorMessage(ChatBackendError.message("Model is busy."), provider: .appleIntelligence)
        XCTAssertEqual(backend, "❌ An error occurred with Apple Intelligence:\n\nModel is busy.")

        let names: [(ModelProvider, String)] = [(.grok, "Grok"), (.anthropic, "Anthropic"), (.claudeAgent, "Claude Agent"),
                                                (.gemini, "Gemini"), (.ollama, "Ollama"), (.drawThings, "Draw Things"),
                                                (.bedrock, "AWS Bedrock"), (.local, "local model"),
                                                (.openAICompatible, CustomEndpointSettings.displayLabel)]
        for (provider, name) in names {
            XCTAssertTrue(format("x", provider).hasPrefix("❌ An error occurred with \(name):"), "\(provider)")
        }
    }
}
