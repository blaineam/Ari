//
//  AppIntentsRoutingTests.swift
//  AriTests
//
//  The inference half of Ari's App Intents: IntentModelRouter (every
//  Shortcuts / Siri / watch question goes through it), the image pipeline's
//  provider resolution and generation, Ask Ari's legacy parameters and
//  image-request detection, and writing an exchange back into a regular
//  conversation — with Fortress Mode and the private-conversation rule
//  enforced at each step. Provider HTTP is answered by ProviderStub.
//

import XCTest
import AppIntents
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
@testable import Ari

@MainActor
final class AppIntentsRoutingTests: XCTestCase {

    private static let defaultsKeys = [
        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
        "DrawThings_Server_URL", "Ollama_Base_URL", "SelectedBedrockRegion", "BedrockUseFIPS", "BedrockAuthMode",
        "Grok_Prefer_SuperGrok_OAuth", "Grok_SuperGrok_Only_No_API_Key", "SelectedOpenAIModel", "SelectedAnthropicModel",
        "SelectedGrokModel", "SelectedOllamaModel", "SelectedLocalModel", "AppIntentsModel", "SelectedBedrockModel",
        CustomEndpointRegistry.endpointsKey, CustomEndpointSettings.selectedModelKey, CustomEndpointSettings.baseURLKey,
        "ImageGeneration_Quality", "ImageGeneration_Size",
    ]

    private static let keychainKeys = [
        KeychainManager.openAIAPIKey, KeychainManager.anthropicAPIKey, KeychainManager.grokAPIKey,
        KeychainManager.geminiAPIKey, KeychainManager.bedrockAPIKey, KeychainManager.grokOAuthAccessToken,
    ]

    private var defaults: SavedDefaults!
    private var savedLiveSource: ModelCatalogDataSource!
    private var addedConversations: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        defaults = SavedDefaults(Self.defaultsKeys)
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        UserDefaults.standard.set(false, forKey: "Grok_Prefer_SuperGrok_OAuth")
        savedLiveSource = ModelCatalog.liveSource
        ProviderStub.install()
    }

    override func tearDown() async throws {
        ProviderStub.uninstall()
        ModelCatalog.liveSource = savedLiveSource
        for id in addedConversations {
            ChatModel.shared.conversations.removeAll { $0.id == id }
        }
        addedConversations = []
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        defaults.restore()
        try await super.tearDown()
    }

    // MARK: helpers

    private func model(_ provider: ModelProvider, _ id: String) -> IntentModelRouter.ResolvedModel {
        IntentModelRouter.ResolvedModel(provider: provider, modelID: id, displayName: "\(provider.rawValue) \(id)")
    }

    private func entity(_ provider: ModelProvider, _ id: String) -> ModelEntity {
        ModelEntity(id: ModelCatalog.entityID(provider: provider, modelID: id), providerRawValue: provider.rawValue,
                    modelID: id, displayName: ModelDisplayName.name(provider: provider, modelID: id))
    }

    private func setKey(_ key: String, _ value: String = "test-key") {
        KeychainManager.shared.setString(value, forKey: key)
    }

    private func intentMessage<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async -> String? {
        do {
            _ = try await work()
            XCTFail("expected an AriIntentError", file: file, line: line)
            return nil
        } catch let AriIntentError.message(text) {
            return text
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
            return nil
        }
    }

    private func sse(_ text: String) -> ProviderStub.Reply {
        .text("data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\ndata: [DONE]\n\n")
    }

    private func pngData(_ size: CGFloat = 4) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
    }

    // MARK: - Router

    func testRouterSendsEachCloudProviderToItsClient() async throws {
        setKey(KeychainManager.openAIAPIKey, "sk-int")
        ProviderStub.enqueue(sse("openai"))
        var reply = try await IntentModelRouter.respond(to: "q", model: model(.openai, "gpt-image-2"),
                                                       history: [Ari.Chat(role: .user, content: "earlier")])
        XCTAssertEqual(reply, "openai")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "gpt-5.5", "image models are coerced to chat")
        XCTAssertEqual((ProviderStub.last?.json?["messages"] as? [[String: Any]])?.count, 3)

        setKey(KeychainManager.anthropicAPIKey)
        ProviderStub.enqueue(.text("data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"claude\"}}\n\n"))
        reply = try await IntentModelRouter.respond(to: "q", model: model(.anthropic, "claude-sonnet-5"), maxTokens: 12_000)
        XCTAssertEqual(reply, "claude")
        XCTAssertEqual(ProviderStub.last?.json?["max_tokens"] as? Int, 12_000)

        setKey(KeychainManager.grokAPIKey)
        ProviderStub.enqueue(sse("grok"))
        reply = try await IntentModelRouter.respond(to: "q", model: model(.grok, "grok-imagine-image"))
        XCTAssertEqual(reply, "grok")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, ModelSelectionHelper.grokDefaultChatModel)

        setKey(KeychainManager.geminiAPIKey)
        ProviderStub.enqueue(.text(#"[{"candidates":[{"content":{"parts":[{"text":"gemini"}]}}]}]"#))
        reply = try await IntentModelRouter.respond(to: "q", model: model(.gemini, "imagen-4"), maxTokens: 500)
        XCTAssertEqual(reply, "gemini")
        XCTAssertTrue(ProviderStub.last?.url.contains("/models/\(ModelSelectionHelper.geminiDefaultChatModel):") == true)
        XCTAssertEqual((ProviderStub.last?.json?["generationConfig"] as? [String: Any])?["maxOutputTokens"] as? Int, 500)

        UserDefaults.standard.set("http://10.0.0.5:11434", forKey: "Ollama_Base_URL")
        ProviderStub.enqueue(.text("{\"message\":{\"content\":\"ollama\"},\"done\":true}\n"))
        reply = try await IntentModelRouter.respond(to: "q", model: model(.ollama, "llama3.2"))
        XCTAssertEqual(reply, "ollama")
        XCTAssertEqual(ProviderStub.last?.url, "http://10.0.0.5:11434/api/chat")
    }

    func testRouterCustomEndpointAndBedrock() async throws {
        let none = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(.openAICompatible, "m")) }
        XCTAssertEqual(none, "Please set your OpenAI-compatible server URL in Ari's settings.")

        CustomEndpointRegistry.endpoints = [CustomEndpoint(id: "intent-ep", baseURL: "http://localhost:1234/v1")]
        ProviderStub.enqueue(.text("data: {\"choices\":[{\"delta\":{\"content\":\"lmstudio\"}}]}\n\n"))
        let reply = try await IntentModelRouter.respond(to: "q", model: model(.openAICompatible, "intent-ep::qwen3"))
        XCTAssertEqual(reply, "lmstudio")
        XCTAssertEqual(ProviderStub.last?.json?["model"] as? String, "qwen3")

        let noCreds = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(.bedrock, "anthropic.x")) }
        XCTAssertEqual(noCreds, "Please configure your AWS Bedrock credentials in Ari's settings.")

        UserDefaults.standard.set("bearer", forKey: "BedrockAuthMode")
        setKey(KeychainManager.bedrockAPIKey, "ABSK")
        UserDefaults.standard.set("us-gov-east-1", forKey: "SelectedBedrockRegion")
        UserDefaults.standard.set(true, forKey: "BedrockUseFIPS")
        ProviderStub.enqueue(.data(Data()))
        // An InvokeModel id: the Messages endpoint has no GovCloud or FIPS host.
        _ = try await IntentModelRouter.respond(to: "q", model: model(.bedrock, "anthropic.claude-sonnet-4-6"))
        XCTAssertEqual(ProviderStub.last?.request.url?.host, "bedrock-runtime-fips.us-gov-east-1.amazonaws.com")

        UserDefaults.standard.set("us-east-1", forKey: "SelectedBedrockRegion")
        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        UserDefaults.standard.set(true, forKey: "FortressMode_GovCloudOnly")
        let gov = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(.bedrock, "anthropic.x")) }
        XCTAssertTrue(gov?.hasPrefix("Fortress Mode (GovCloud-only) is active.") == true, gov ?? "")
    }

    func testRouterRefusalsNeedNoNetwork() async {
        let cases: [(ModelProvider, String, String)] = [
            (.openai, "gpt-5.5", "Please set your OpenAI API key in Ari's settings."),
            (.anthropic, "claude-sonnet-5", "Please set your Anthropic API key in Ari's settings."),
            (.grok, "grok-4.5", "Please sign in with SuperGrok or set your Grok API key in Ari's settings."),
            (.gemini, "gemini-3.5-flash", "Please set your Gemini API key in Ari's settings."),
            (.drawThings, "sdxl", "Draw Things only generates images. Use the Generate Image intent instead."),
            (.claudeAgent, "sonnet", ClaudeAgentError.unsupportedPlatform.errorDescription ?? ""),
        ]
        for (provider, id, expected) in cases {
            let message = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(provider, id)) }
            XCTAssertEqual(message, expected, "\(provider)")
        }
        let local = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(.local, "no-such-model-4bit")) }
        XCTAssertTrue(local?.hasSuffix("is not downloaded. Go to Settings → Model Management in Ari to download it.") == true)

        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        let blocked = await intentMessage { try await IntentModelRouter.respond(to: "q", model: self.model(.openai, "gpt-5.5")) }
        XCTAssertEqual(blocked, FortressMode.shared.blockedMessage(for: .openai))
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testResolvePrefersTheEntityThenTheCatalogThenTheBundledName() {
        let picked = IntentModelRouter.resolve(entity(.grok, "grok-4.6"))
        XCTAssertEqual(picked.provider, .grok)
        XCTAssertEqual(picked.modelID, "grok-4.6")
        XCTAssertEqual(picked.displayName, "Grok 4.6")

        var source = MockModelCatalogDataSource()
        source.apiKeys = [.anthropic]
        source.useSelectedModel = true
        source.selectedProvider = .anthropic
        ModelCatalog.liveSource = source
        let fromCatalog = IntentModelRouter.resolve(nil)
        XCTAssertEqual(fromCatalog.provider, .anthropic)
        XCTAssertEqual(fromCatalog.modelID, "claude-sonnet-4-6")

        var empty = MockModelCatalogDataSource()
        empty.localModels = []
        empty.fortressModeEnabled = true
        empty.configuredOllamaModel = "llama3.2"
        ModelCatalog.liveSource = empty
        let fallback = IntentModelRouter.resolve(ModelEntity(id: "x", providerRawValue: "Nope", modelID: "m", displayName: "d"))
        XCTAssertEqual(fallback.provider, .ollama, "an unknown provider falls back to the catalog default")
    }

    func testOffMainActorRunsOffTheMainThread() async throws {
        let onMain = try await IntentModelRouter.offMainActor { pthread_main_np() != 0 }
        XCTAssertFalse(onMain)
    }

    // MARK: - Image pipeline

    func testImageProviderResolutionForAChosenModel() throws {
        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.openai, "gpt-image-2"), editing: false)) {
            XCTAssertEqual($0 as? AriIntentError, .message("Please set your OpenAI API key in Ari's settings."))
        }
        setKey(KeychainManager.openAIAPIKey, "sk")
        let openai = try IntentImagePipeline.resolveProvider(entity(.openai, "gpt-image-2"), editing: true)
        XCTAssertEqual(openai.provider, .openai)
        XCTAssertEqual(openai.apiKey, "sk")
        XCTAssertEqual(openai.displayName, "GPT Image 2")

        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.grok, "grok-imagine-image"), editing: false))
        setKey(KeychainManager.grokAPIKey, "xai")
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(entity(.grok, "grok-imagine-image"), editing: false).apiKey, "xai")

        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.gemini, "gemini-3-pro-image"), editing: false))
        setKey(KeychainManager.geminiAPIKey, "AIza")
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(entity(.gemini, "gemini-3-pro-image"), editing: false).provider, .gemini)

        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.drawThings, "sdxl"), editing: true)) {
            XCTAssertTrue(($0 as? AriIntentError)?.errorDescription?.hasPrefix("Draw Things doesn't support image editing") == true)
        }
        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.drawThings, "sdxl"), editing: false)) {
            XCTAssertEqual($0 as? AriIntentError, .message("Draw Things isn't configured. Set the server URL in Ari's settings."))
        }
        UserDefaults.standard.set("http://127.0.0.1:7888", forKey: "DrawThings_Server_URL")
        let drawThings = try IntentImagePipeline.resolveProvider(entity(.drawThings, "sdxl"), editing: false)
        XCTAssertEqual(drawThings.apiKey, "local")

        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.anthropic, "claude-sonnet-5"), editing: true)) {
            XCTAssertTrue(($0 as? AriIntentError)?.errorDescription?.contains("can't edit images") == true)
        }
        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(entity(.openai, "gpt-image-2"), editing: false)) {
            XCTAssertEqual($0 as? AriIntentError, .message(FortressMode.shared.blockedMessage(for: .openai)))
        }
    }

    func testImageProviderFallbackOrderWithNoModelChosen() throws {
        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(nil, editing: false)) {
            XCTAssertEqual($0 as? AriIntentError, .message("Please configure Draw Things, Grok, OpenAI, or Gemini for image generation in Ari's settings."))
        }
        setKey(KeychainManager.geminiAPIKey)
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: false).provider, .gemini)
        setKey(KeychainManager.openAIAPIKey)
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: false).provider, .openai)
        setKey(KeychainManager.grokAPIKey)
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: false).displayName, "Grok Imagine")
        UserDefaults.standard.set("http://127.0.0.1:7888", forKey: "DrawThings_Server_URL")
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: false).provider, .drawThings)
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: true).provider, .grok, "Draw Things can't edit")

        UserDefaults.standard.set(true, forKey: "FortressMode_Enabled")
        XCTAssertEqual(try IntentImagePipeline.resolveProvider(nil, editing: false).provider, .drawThings)
        XCTAssertThrowsError(try IntentImagePipeline.resolveProvider(nil, editing: true)) {
            XCTAssertTrue(($0 as? AriIntentError)?.errorDescription?.hasPrefix("Fortress Mode is active") == true)
        }
    }

    func testImagePipelineNormalizesInputAndReturnsTheBytes() async throws {
        setKey(KeychainManager.openAIAPIKey, "sk")
        let generated = pngData(2)
        ProviderStub.enqueue(.json(["data": [["b64_json": generated.base64EncodedString()]]]))
        let result = try await IntentImagePipeline.runRaw(prompt: "add a moon", inputImages: [pngData(8)],
                                                          entity: entity(.openai, "gpt-image-2"))
        XCTAssertEqual(result.data, generated)
        XCTAssertEqual(result.provider, .openai)
        XCTAssertEqual(ProviderStub.last?.url, "https://api.openai.com/v1/images/edits")

        ProviderStub.enqueue(.json(["data": [["url": "https://files.openai.com/out.jpg"]]]), .data(Data([0xFF, 0xD8, 0xFF, 1])))
        let (file, name) = try await IntentImagePipeline.run(prompt: "a moon", inputImages: [], entity: entity(.openai, "gpt-image-2"))
        XCTAssertEqual(file.filename, "ari-image.jpg", "remote images are downloaded and named by their bytes")
        XCTAssertEqual(name, "GPT Image 2")
        XCTAssertEqual(ProviderStub.last?.url, "https://files.openai.com/out.jpg")

        ProviderStub.enqueue(.json(["error": ["message": "Billing hard limit has been reached"]], status: 400))
        let failure = await intentMessage { try await IntentImagePipeline.runRaw(prompt: "x", inputImages: [], entity: self.entity(.openai, "gpt-image-2")) }
        XCTAssertEqual(failure, "Billing hard limit has been reached")

        let unreadable = await intentMessage { try await IntentImagePipeline.runRaw(prompt: "x", inputImages: [Data("text".utf8)], entity: self.entity(.openai, "gpt-image-2")) }
        XCTAssertTrue(unreadable?.hasPrefix("That image couldn't be read.") == true)
    }

    func testGenerateAndEditImageIntentsRunThePipeline() async throws {
        setKey(KeychainManager.grokAPIKey, "xai")
        ProviderStub.enqueue(.json(["data": [["url": "https://imgen.x.ai/a.png"]]]), .data(pngData(2)))
        let generate = GenerateImage()
        generate.prompt = "a fox"
        generate.model = ImageModelEntity(from: entity(.grok, "grok-imagine-image"))
        _ = try await generate.perform()
        XCTAssertEqual(ProviderStub.recorded.first?.url, "https://api.x.ai/v1/images/generations")

        ProviderStub.reset()
        ProviderStub.enqueue(.json(["data": [["url": "https://imgen.x.ai/b.png"]]]), .data(pngData(2)))
        let edit = EditImage()
        edit.image = IntentFile(data: pngData(6), filename: "in.png", type: .png)
        edit.instruction = "make it red"
        edit.model = ImageEditModelEntity(from: entity(.grok, "grok-imagine-image"))
        _ = try await edit.perform()
        XCTAssertEqual(ProviderStub.recorded.first?.url, "https://api.x.ai/v1/images/edits")
        let image = (ProviderStub.recorded.first?.json?["image"] as? [String: Any])?["url"] as? String
        XCTAssertTrue(image?.hasPrefix("data:image/jpeg;base64,/9j/") == true, "Grok gets JPEG, whatever came in")
    }

    // MARK: - Ask Ari

    func testImageRequestsAreRecognised() {
        let ask = AskAri()
        for prompt in ["Generate an image of a cat", "please DRAW ME a horse", "create art for my wall",
                       "a painting of the sea", "Sketch a robot", "make a picture of a dog", "photo showing a bridge"] {
            XCTAssertTrue(ask.isImageGenerationRequest(prompt), prompt)
        }
        for prompt in ["What's the capital of France?", "Explain recursion", "summarise this article"] {
            XCTAssertFalse(ask.isImageGenerationRequest(prompt), prompt)
        }
    }

    func testLegacyParametersMapOntoTheRouter() {
        let ask = AskAri()
        XCTAssertNil(ask.legacyResolution(), "no legacy parameter → use the app selection")

        ask.providerOverride = .openai
        XCTAssertEqual(ask.legacyResolution()?.modelID, "gpt-5.5")
        ask.openaiModel = .gpt5_4_mini
        XCTAssertEqual(ask.legacyResolution()?.modelID, "gpt-5.4-mini")
        XCTAssertEqual(ask.legacyResolution()?.displayName, "GPT-5.4 Mini")

        ask.providerOverride = .anthropic
        XCTAssertEqual(ask.legacyResolution()?.modelID, "claude-sonnet-4-6")
        ask.providerOverride = .grok
        XCTAssertEqual(ask.legacyResolution()?.modelID, ModelSelectionHelper.grokDefaultChatModel)
        ask.providerOverride = .ollama
        XCTAssertEqual(ask.legacyResolution()?.modelID, "llama3.2")
        ask.ollamaModel = "phi4"
        XCTAssertEqual(ask.legacyResolution()?.modelID, "phi4")
        ask.providerOverride = .openAICompatible
        XCTAssertNil(ask.legacyResolution(), "no endpoint model anywhere")
        ask.customEndpointModel = "ep::qwen"
        XCTAssertEqual(ask.legacyResolution()?.provider, .openAICompatible)
        ask.providerOverride = .appleIntelligence
        XCTAssertEqual(ask.legacyResolution()?.modelID, ModelCatalog.appleIntelligenceModelID)
        ask.providerOverride = .local
        XCTAssertEqual(ask.legacyResolution()?.modelID, MLXModelRegistry.recommendedLocalModelName)
        UserDefaults.standard.set("qwen3-4b-4bit", forKey: "AppIntentsModel")
        XCTAssertEqual(ask.legacyResolution()?.modelID, "qwen3-4b-4bit")
        ask.providerOverride = .bedrock
        XCTAssertEqual(ask.legacyResolution()?.modelID, "anthropic.claude-sonnet-5-5")

        let modelOnly = AskAri()
        modelOnly.anthropicModel = .opus5
        XCTAssertEqual(modelOnly.legacyResolution()?.provider, .anthropic)
        modelOnly.anthropicModel = nil
        modelOnly.grokModel = .grok4_6
        XCTAssertEqual(modelOnly.legacyResolution()?.provider, .grok)
        modelOnly.grokModel = nil
        modelOnly.ollamaModel = "gemma3"
        XCTAssertEqual(modelOnly.legacyResolution()?.provider, .ollama)
        modelOnly.ollamaModel = ""
        modelOnly.customEndpointModel = "ep::m"
        XCTAssertEqual(modelOnly.legacyResolution()?.provider, .openAICompatible)
        modelOnly.customEndpointModel = nil
        modelOnly.openaiModel = .gpt6_astra
        XCTAssertEqual(modelOnly.legacyResolution()?.provider, .openai)
        XCTAssertEqual(AIProviderEnum.allCases.map(\.modelProvider).count, AIProviderEnum.allCases.count)
    }

    private func insertConversation(isPrivate: Bool = false) -> Conversation {
        var conversation = Conversation()
        conversation.isPrivate = isPrivate
        conversation.history = [Ari.Chat(role: .user, content: "my dog is called Rex"), Ari.Chat(role: .bot, content: "Nice!")]
        ChatModel.shared.conversations.insert(conversation, at: 0)
        addedConversations.append(conversation.id)
        return conversation
    }

    func testAskAriContinuesARegularConversation() async throws {
        setKey(KeychainManager.openAIAPIKey)
        ProviderStub.enqueue(sse("Rex"))
        let conversation = insertConversation()
        let ask = AskAri()
        ask.question = "What is my dog called?"
        ask.model = entity(.openai, "gpt-5.5")
        ask.conversation = ConversationEntity(from: conversation)
        _ = try await ask.perform()

        let messages = (ProviderStub.last?.json?["messages"] as? [[String: Any]])?.compactMap { $0["content"] as? String }
        XCTAssertTrue(messages?.contains("my dog is called Rex") == true, "the conversation's history is the context")
        let stored = try XCTUnwrap(ChatModel.shared.conversations.first { $0.id == conversation.id })
        XCTAssertEqual(stored.title, "What is my dog called?", "a New Chat is titled from the question")
        XCTAssertEqual(stored.history.suffix(2).map(\.content), ["What is my dog called?", "Rex"])
        XCTAssertEqual(stored.messages.last?.generatedByProvider, .openai)
        XCTAssertEqual(stored.messages.last?.generatedByModel, "gpt-5.5")
    }

    func testAskAriNeverTouchesAPrivateConversationAndKeepsErrorsFriendly() async throws {
        let secret = insertConversation(isPrivate: true)
        let ask = AskAri()
        ask.question = "hello"
        ask.model = entity(.openai, "gpt-5.5")
        ask.conversation = ConversationEntity(from: secret)
        let refused = await intentMessage { try await ask.perform() }
        XCTAssertEqual(refused, "That conversation isn't available to Shortcuts.")

        // Router errors come back as the shortcut's text, not a failure.
        ask.conversation = nil
        _ = try await ask.perform()
        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        setKey(KeychainManager.openAIAPIKey)
        _ = try await ask.perform()

        // An image request is redirected before any model is called.
        let before = ProviderStub.recorded.count
        ask.question = "Generate an image of a lighthouse"
        _ = try await ask.perform()
        XCTAssertEqual(ProviderStub.recorded.count, before)

        // Legacy and catalog resolution paths.
        ask.question = "hi"
        ask.model = nil
        ask.openaiModel = .gpt5_5
        ProviderStub.enqueue(sse("legacy"))
        _ = try await ask.perform()
        // The test host is the live app: a background refresh can land a request of
        // its own after ours (an empty-bodied one has no "model"), so look for the
        // last request that actually asked a model something.
        XCTAssertEqual(ProviderStub.recorded.last(where: { $0.json?["model"] != nil })?.json?["model"] as? String, "gpt-5.5")
    }

    // MARK: - Conversation writer

    func testWriterAppendsOnlyToRegularConversations() throws {
        let regular = insertConversation()
        let secret = insertConversation(isPrivate: true)
        let resolved = model(.grok, "grok-4.6")

        IntentConversationWriter.append(question: String(repeating: "q", count: 80), response: "a", model: resolved, to: regular.id)
        let stored = try XCTUnwrap(ChatModel.shared.conversations.first { $0.id == regular.id })
        XCTAssertEqual(stored.title.count, 50, "the title is the first 50 characters of the question")

        IntentConversationWriter.append(question: "q", response: "a", model: resolved, to: secret.id)
        XCTAssertEqual(ChatModel.shared.conversations.first { $0.id == secret.id }?.history.count, 2, "private stays untouched")
        IntentConversationWriter.append(question: "q", response: "a", model: resolved, to: UUID())

        XCTAssertFalse(IntentConversationWriter.appendImage(question: "draw", imageData: pngData(), model: resolved, to: secret.id))
        XCTAssertFalse(IntentConversationWriter.appendImage(question: "draw", imageData: pngData(), model: resolved, to: UUID()))
        let saved = IntentConversationWriter.appendImage(question: "draw a cat", imageData: pngData(), model: resolved, to: regular.id)
        XCTAssertTrue(saved)
        let withImage = try XCTUnwrap(ChatModel.shared.conversations.first { $0.id == regular.id })
        XCTAssertNotNil(withImage.messages.last?.imageFilename)
        XCTAssertEqual(withImage.history.last?.content, "[Generated an image: draw a cat]")
    }
}
