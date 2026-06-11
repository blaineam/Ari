//
//  AppIntents.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import AppIntents
import CoreSpotlight

// MARK: - Helper Functions

/// Get the model path for an MLX model directory
private func getLocalModelPath(for modelName: String) -> String {
    if modelName == "gemma-4-e2b-it-4bit" {
        if let bundlePath = Bundle.main.path(forResource: "gemma-4-e2b-it-4bit", ofType: nil) {
            return bundlePath
        }
    }

    // Check mlx-models/ and Hub cache via centralized resolver
    if let resolved = MLXModelDownloader.resolveModelDirectory(modelName) {
        return resolved.path
    }

    // Fallback to bundled model (avoid infinite recursion)
    if modelName != "gemma-4-e2b-it-4bit" {
        return getLocalModelPath(for: "gemma-4-e2b-it-4bit")
    }

    return ""
}

// MARK: - App Enum Definitions

enum AIProviderEnum: String, AppEnum {
    case appleIntelligence = "Apple Intelligence"
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    case grok = "Grok"
    case ollama = "Ollama"
    case local = "Local"
    case bedrock = "AWS Bedrock"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "AI Provider")
    static var caseDisplayRepresentations: [AIProviderEnum: DisplayRepresentation] = [
        .appleIntelligence: "Apple Intelligence",
        .openai: "OpenAI",
        .anthropic: "Anthropic",
        .grok: "Grok",
        .ollama: "Ollama",
        .local: "Local",
        .bedrock: "AWS Bedrock"
    ]
}

enum OpenAIModelEnum: String, AppEnum {
    case gpt5_5 = "gpt-5.5"
    case gpt5_4 = "gpt-5.4"
    case gpt5_4_pro = "gpt-5.4-pro"
    case gpt5_2 = "gpt-5.2"
    case gpt5_2_pro = "gpt-5.2-pro"
    case gpt5_1 = "gpt-5.1"
    case gpt5 = "gpt-5"
    case gpt5_mini = "gpt-5-mini"
    case gpt5_nano = "gpt-5-nano"
    case gptImage1_5 = "gpt-image-1.5"
    case gptImage1 = "gpt-image-1"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "OpenAI Model")
    static var caseDisplayRepresentations: [OpenAIModelEnum: DisplayRepresentation] = [
        .gpt5_5: "GPT-5.5",
        .gpt5_4: "GPT-5.4",
        .gpt5_4_pro: "GPT-5.4 Pro",
        .gpt5_2: "GPT-5.2",
        .gpt5_2_pro: "GPT-5.2 Pro",
        .gpt5_1: "GPT-5.1",
        .gpt5: "GPT-5",
        .gpt5_mini: "GPT-5 Mini",
        .gpt5_nano: "GPT-5 Nano",
        .gptImage1_5: "GPT Image 1.5",
        .gptImage1: "GPT Image 1"
    ]
}

enum AnthropicModelEnum: String, AppEnum {
    case opus4_7 = "claude-opus-4-7"
    case opus4_6 = "claude-opus-4-6"
    case sonnet4_6 = "claude-sonnet-4-6"
    case sonnet4_5 = "claude-sonnet-4-5-20250929"
    case opus4_5 = "claude-opus-4-5-20251101"
    case opus4_1 = "claude-opus-4-1-20250805"
    case haiku4_5 = "claude-haiku-4-5-20251001"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Anthropic Model")
    static var caseDisplayRepresentations: [AnthropicModelEnum: DisplayRepresentation] = [
        .opus4_7: "Claude Opus 4.7",
        .opus4_6: "Claude Opus 4.6",
        .sonnet4_6: "Claude Sonnet 4.6",
        .sonnet4_5: "Claude Sonnet 4.5",
        .opus4_5: "Claude Opus 4.5",
        .opus4_1: "Claude Opus 4.1",
        .haiku4_5: "Claude Haiku 4.5"
    ]
}

enum GrokModelEnum: String, AppEnum {
    case grok4_3 = "grok-4.3"
    case grok4_20_reasoning = "grok-4.20-0309-reasoning"
    case grok4_20_non_reasoning = "grok-4.20-0309-non-reasoning"
    case grok4_20_multi_agent = "grok-4.20-multi-agent-0309"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Grok Model")
    static var caseDisplayRepresentations: [GrokModelEnum: DisplayRepresentation] = [
        .grok4_3: "Grok 4.3",
        .grok4_20_reasoning: "Grok 4.20 (Reasoning)",
        .grok4_20_non_reasoning: "Grok 4.20 (Non-Reasoning)",
        .grok4_20_multi_agent: "Grok 4.20 Multi-Agent"
    ]
}

// MARK: - Conversation Entity (Spotlight / Shortcuts)

/// AppEntity for a chat conversation. Conforms to IndexedEntity so the
/// entities Siri/Shortcuts resolve are the same objects Core Spotlight
/// indexes (ConversationSpotlightIndexer attaches this entity to each
/// CSSearchableItem it submits).
///
/// PRIVACY: every accessor below only ever surfaces REGULAR conversations.
/// Private conversations must never leak through entity queries, suggested
/// entities, or Spotlight (see ConversationSpotlightIndexer.shouldIndex).
struct ConversationEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Conversation")
    static let defaultQuery = ConversationEntityQuery()

    var id: UUID
    var title: String
    var lastModified: Date

    init(from conversation: Conversation) {
        self.id = conversation.id
        self.title = conversation.title
        self.lastModified = conversation.lastModified
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            image: .init(systemName: "bubble.left.and.bubble.right")
        )
    }

    /// Attribute set used when the entity itself is indexed. Transcript text
    /// is attached by ConversationSpotlightIndexer (which owns the privacy
    /// gate); the entity only carries the title.
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = title
        attributes.contentModificationDate = lastModified
        return attributes
    }
}

struct ConversationEntityQuery: EntityQuery, EntityStringQuery {
    /// All conversations exposed to App Intents — REGULAR ONLY, never private.
    @MainActor
    private func indexableConversations() -> [Conversation] {
        ChatModel.shared.conversations.filter {
            ConversationSpotlightIndexer.shared.shouldIndex($0)
        }
    }

    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [ConversationEntity] {
        indexableConversations()
            .filter { identifiers.contains($0.id) }
            .map(ConversationEntity.init(from:))
    }

    @MainActor
    func suggestedEntities() async throws -> [ConversationEntity] {
        indexableConversations()
            .prefix(10)
            .map(ConversationEntity.init(from:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [ConversationEntity] {
        indexableConversations()
            .filter { $0.title.localizedCaseInsensitiveContains(string) }
            .map(ConversationEntity.init(from:))
    }
}

// MARK: - Open Conversation Intent

struct OpenConversation: AppIntent {
    static let title: LocalizedStringResource = "Open Conversation"
    static let description = IntentDescription("Opens a conversation in Ari")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Conversation")
    var conversation: ConversationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$conversation)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ChatModel.shared.openConversation(withID: conversation.id)
        return .result()
    }
}

// MARK: - App Intent

struct AskAri: AppIntent {
    static var title: LocalizedStringResource = "Ask Ari"
    static var description = IntentDescription("Ask Ari your AI assistant a question and get a response")

    @Parameter(title: "Question")
    var question: String

    @Parameter(title: "AI Provider", default: nil)
    var providerOverride: AIProviderEnum?

    @Parameter(title: "OpenAI Model", default: nil)
    var openaiModel: OpenAIModelEnum?

    @Parameter(title: "Anthropic Model", default: nil)
    var anthropicModel: AnthropicModelEnum?

    @Parameter(title: "Grok Model", default: nil)
    var grokModel: GrokModelEnum?

    @Parameter(title: "Ollama Model (enter name)", default: nil)
    var ollamaModel: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // Check if prompt is requesting image generation
        if isImageGenerationRequest(question) {
            let response = "Ari cannot process image generation requests using App Intents including from Siri or Shortcuts. Please try your prompt from inside the Ari app directly."
            return .result(value: response, dialog: IntentDialog(stringLiteral: response))
        }
        
        // Determine which provider and model to use
        let useCloudModel: Bool
        let provider: ModelProvider

        // Check if provider override is specified
        if let providerEnum = providerOverride {
            // Override with specified provider
            switch providerEnum {
            case .appleIntelligence:
                provider = .appleIntelligence
            case .openai:
                provider = .openai
            case .anthropic:
                provider = .anthropic
            case .grok:
                provider = .grok
            case .ollama:
                provider = .ollama
            case .local:
                provider = .local
            case .bedrock:
                provider = .bedrock
            }
            useCloudModel = provider != .local
        } else {
            // Use settings from UserDefaults
            useCloudModel = UserDefaults.standard.bool(forKey: "UseSelectedModel")
            provider = ModelProvider(rawValue: UserDefaults.standard.string(forKey: "SelectedCloudProvider") ?? "local") ?? .local
        }

        var modelDisplayName: String = ""
        var response: String = ""

        if useCloudModel {
            // Use CloudModelClient directly instead of Bot class
            let client = CloudModelClient()
            
            do {
                switch provider {
                case .openai:
                    // Use model override if provided, otherwise use settings
                    var modelId: String
                    if let override = openaiModel {
                        modelId = override.rawValue
                    } else {
                        modelId = UserDefaults.standard.string(forKey: "SelectedOpenAIModel") ?? "gpt-5.5"
                    }
                    modelDisplayName = getOpenAIDisplayName(modelId)
                    
                    guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !apiKey.isEmpty else {
                        response = "Please set your OpenAI API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    response = try await client.makeOpenAIRequest(
                        prompt: question,
                        model: modelId,
                        apiKey: apiKey,
                        history: []
                    )
                    
                case .grok:
                    // Use model override if provided, otherwise use settings
                    var modelId: String
                    if let override = grokModel {
                        modelId = override.rawValue
                    } else {
                        modelId = UserDefaults.standard.string(forKey: "SelectedGrokModel") ?? "grok-4.3"
                    }
                    modelDisplayName = getGrokDisplayName(modelId)
                    
                    guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.grokAPIKey), !apiKey.isEmpty else {
                        response = "Please set your Grok API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    response = try await client.makeGrokRequest(
                        prompt: question,
                        model: modelId,
                        apiKey: apiKey,
                        history: []
                    )
                    
                case .anthropic:
                    // Use model override if provided, otherwise use settings
                    let modelId: String
                    if let override = anthropicModel {
                        modelId = override.rawValue
                    } else {
                        modelId = UserDefaults.standard.string(forKey: "SelectedAnthropicModel") ?? "claude-sonnet-4-6"
                    }
                    modelDisplayName = getAnthropicDisplayName(modelId)
                    guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !apiKey.isEmpty else {
                        response = "Please set your Anthropic API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    response = try await client.makeAnthropicRequest(
                        prompt: question,
                        model: modelId,
                        apiKey: apiKey,
                        history: []
                    )

                case .gemini:
                    // Use settings for Gemini model
                    let modelId = UserDefaults.standard.string(forKey: "SelectedGeminiModel") ?? "gemini-2.5-flash"
                    modelDisplayName = getGeminiDisplayName(modelId)
                    guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !apiKey.isEmpty else {
                        response = "Please set your Gemini API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    response = try await client.makeGeminiRequest(
                        prompt: question,
                        model: modelId,
                        apiKey: apiKey,
                        history: []
                    )

                case .ollama:
                    // Use model override if provided, otherwise use settings
                    let modelId: String
                    if let override = ollamaModel, !override.isEmpty {
                        modelId = override
                    } else {
                        modelId = UserDefaults.standard.string(forKey: "SelectedOllamaModel") ?? "llama3.2"
                    }
                    modelDisplayName = modelId
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    response = try await client.makeOllamaRequest(
                        prompt: question,
                        model: modelId,
                        baseURL: baseURL,
                        history: []
                    )
                    
                case .bedrock:
                    let modelId = UserDefaults.standard.string(forKey: "SelectedBedrockModel") ?? "anthropic.claude-sonnet-4-6-v1:0"
                    modelDisplayName = BedrockModelInfo.displayName(for: modelId)
                    guard BedrockAuth.hasCredentials else {
                        response = "Please configure your AWS Bedrock credentials in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    let regionStr = UserDefaults.standard.string(forKey: "SelectedBedrockRegion") ?? "us-east-1"
                    let region = AWSBedrockRegion(rawValue: regionStr) ?? .usEast1
                    let useFIPS = UserDefaults.standard.bool(forKey: "BedrockUseFIPS")
                    response = try await client.makeBedrockRequest(
                        prompt: question,
                        model: modelId,
                        credentials: BedrockAuth.mode == .iamCredentials ? AWSCredentials.fromKeychain() : nil,
                        region: region,
                        history: [],
                        useFIPS: useFIPS,
                        bearerToken: BedrockAuth.mode == .bearerToken ? BedrockAuth.bearerToken : nil
                    )

                case .drawThings:
                    // Draw Things is image generation only, fallback to App Intents model
                    let appIntentsModel = UserDefaults.standard.string(forKey: "AppIntentsModel") ?? "gemma-4-e2b-it-4bit"

                    // Get model path using helper that handles iOS mmap issue
                    let modelPath = getLocalModelPath(for: appIntentsModel)

                    if appIntentsModel == "gemma-4-e2b-it-4bit" {
                        modelDisplayName = "Gemma 4 E2B (Fallback from Draw Things)"
                    } else {
                        let cleanName = appIntentsModel
                            .replacingOccurrences(of: "-4bit", with: "")
                            .replacingOccurrences(of: "-", with: " ")
                            .replacingOccurrences(of: "_", with: " ")
                        modelDisplayName = "\(cleanName) (Fallback from Draw Things)"
                    }

                    let llm = LLM(from: modelPath)
                    await llm.respond(to: question)
                    response = llm.output
                    
                case .appleIntelligence:
                    // Apple's on-device foundation model, via the swappable
                    // ChatModelBackend protocol. defaultBackend() falls back
                    // to the existing local engine when the system model is
                    // unavailable (ineligible device, Apple Intelligence off,
                    // model still downloading).
                    let backend = ChatBackendSelector.defaultBackend()
                    modelDisplayName = backend.displayName
                    response = try await backend.respond(
                        to: question,
                        history: [],
                        instructions: AriPersona.instructions
                    )

                case .local:
                    // Shouldn't happen but handle it
                    modelDisplayName = "Local Model"
                    response = "Local model selected but cloud model expected"
                }
            } catch {
                response = "Error: \(error.localizedDescription)"
            }
        } else {
            // On-device path, routed through the swappable ChatModelBackend
            // protocol. When the user explicitly asked for "Local" we honor
            // that and use the existing engine; otherwise the default backend
            // picks Apple's on-device foundation model when it's available
            // and falls back to the local engine when it isn't.
            let backend: ChatModelBackend = (providerOverride == .local)
                ? LocalEngineBackend()
                : ChatBackendSelector.defaultBackend()
            modelDisplayName = backend.displayName
            do {
                response = try await backend.respond(
                    to: question,
                    history: [],
                    instructions: AriPersona.instructions
                )
            } catch {
                response = "Error: \(error.localizedDescription)"
            }
        }
        
        // Prefix with model name
        let formattedResponse = "Using model: \(modelDisplayName)\n\n\(response)"
        
        return .result(value: formattedResponse, dialog: IntentDialog(stringLiteral: formattedResponse))
    }
    
    // Check if the prompt is requesting image generation
    private func isImageGenerationRequest(_ prompt: String) -> Bool {
        let lowercased = prompt.lowercased()
        
        // Image generation keywords
        let imageKeywords = ["generate", "create", "make", "draw", "design", "render", "produce", "paint", "sketch", "illustrate"]
        let imageNouns = ["image", "picture", "photo", "photograph", "illustration", "drawing", "artwork", "art", "painting", "sketch", "design", "graphic", "visual", "poster", "portrait", "landscape"]
        
        // Check for image generation patterns
        for keyword in imageKeywords {
            for noun in imageNouns {
                if lowercased.contains("\(keyword) a \(noun)") ||
                   lowercased.contains("\(keyword) an \(noun)") ||
                   lowercased.contains("\(keyword) \(noun)") ||
                   lowercased.contains("\(noun) of") ||
                   lowercased.contains("\(noun) showing") {
                    return true
                }
            }
        }
        
        // Check for specific image generation phrases
        let imageGenPhrases = [
            "generate an image",
            "create an image",
            "make an image",
            "draw me",
            "show me a picture",
            "show me an image",
            "create a picture",
            "make a picture",
            "generate art",
            "create art",
            "design a",
            "paint a",
            "sketch a",
            "illustrate a"
        ]
        
        for phrase in imageGenPhrases {
            if lowercased.contains(phrase) {
                return true
            }
        }
        
        return false
    }
    
    // Helper functions to get display names
    private func getOpenAIDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "gpt-5.5": return "GPT-5.5"
        case "gpt-5.4": return "GPT-5.4"
        case "gpt-5.4-pro": return "GPT-5.4 Pro"
        case "gpt-5.2": return "GPT-5.2"
        case "gpt-5.2-pro": return "GPT-5.2 Pro"
        case "gpt-5.1": return "GPT-5.1"
        case "gpt-5": return "GPT-5"
        case "gpt-5-mini": return "GPT-5 Mini"
        case "gpt-5-nano": return "GPT-5 Nano"
        case "gpt-image-1.5": return "GPT Image 1.5"
        case "gpt-image-1": return "GPT Image 1"
        default: return modelId
        }
    }

    private func getGrokDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "grok-4.3": return "Grok 4.3"
        case "grok-4.20-0309-reasoning": return "Grok 4.20 (Reasoning)"
        case "grok-4.20-0309-non-reasoning": return "Grok 4.20 (Non-Reasoning)"
        case "grok-4.20-multi-agent-0309": return "Grok 4.20 Multi-Agent"
        case "grok-imagine-image": return "Grok Imagine Image"
        case "grok-imagine-image-quality": return "Grok Imagine Image (Quality)"
        case "grok-imagine-video": return "Grok Imagine Video"
        default: return modelId
        }
    }

    private func getAnthropicDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "claude-opus-4-7": return "Claude Opus 4.7"
        case "claude-opus-4-6": return "Claude Opus 4.6"
        case "claude-sonnet-4-6": return "Claude Sonnet 4.6"
        case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
        case "claude-opus-4-5-20251101": return "Claude Opus 4.5"
        case "claude-opus-4-1-20250805": return "Claude Opus 4.1"
        case "claude-haiku-4-5-20251001": return "Claude Haiku 4.5"
        default: return modelId
        }
    }

    private func getGeminiDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "gemini-3.1-pro-preview": return "Gemini 3.1 Pro (Preview)"
        case "gemini-3-flash-preview": return "Gemini 3 Flash (Preview)"
        case "gemini-3.1-flash-lite": return "Gemini 3.1 Flash Lite"
        case "gemini-3-pro-image-preview": return "Gemini 3 Pro Image (Preview)"
        case "imagen-4": return "Imagen 4"
        case "gemini-2.5-pro": return "Gemini 2.5 Pro"
        case "gemini-2.5-flash": return "Gemini 2.5 Flash"
        case "gemini-2.5-flash-lite": return "Gemini 2.5 Flash Lite"
        case "veo-3.1-generate-preview": return "Veo 3.1 (Video)"
        default: return modelId
        }
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Ask \(\.$question)") {
            \.$providerOverride
            \.$openaiModel
            \.$anthropicModel
            \.$grokModel
            \.$ollamaModel
        }
    }
}

final class AppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAri(),
            phrases: [
                "Ask \(.applicationName)",
                "Question for \(.applicationName)",
                "Talk to \(.applicationName)"
            ],
            shortTitle: "Ask Ari",
            systemImageName: "bubble.left.and.bubble.right"
        )
        AppShortcut(
            intent: OpenConversation(),
            phrases: [
                "Open a conversation in \(.applicationName)",
                "Resume a \(.applicationName) conversation"
            ],
            shortTitle: "Open Conversation",
            systemImageName: "text.magnifyingglass"
        )
    }
}
