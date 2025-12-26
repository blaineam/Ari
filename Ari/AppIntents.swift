//
//  AppIntents.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import AppIntents

// MARK: - App Enum Definitions

enum AIProviderEnum: String, AppEnum {
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    case grok = "Grok"
    case ollama = "Ollama"
    case local = "Local"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "AI Provider")
    static var caseDisplayRepresentations: [AIProviderEnum: DisplayRepresentation] = [
        .openai: "OpenAI",
        .anthropic: "Anthropic",
        .grok: "Grok",
        .ollama: "Ollama",
        .local: "Local"
    ]
}

enum OpenAIModelEnum: String, AppEnum {
    case gpt5_2 = "gpt-5.2"
    case gpt5_2_pro = "gpt-5.2-pro"
    case gpt5_1 = "gpt-5.1"
    case gpt5 = "gpt-5"
    case gpt5_mini = "gpt-5-mini"
    case gpt5_nano = "gpt-5-nano"
    case gpt4_1 = "gpt-4.1"
    case gptImage1_5 = "gpt-image-1.5"
    case gptImage1 = "gpt-image-1"
    case sora2 = "sora-2"
    case sora2_pro = "sora-2-pro"
    case gpt4o = "gpt-4o"
    case gpt4o_mini = "gpt-4o-mini"
    case gpt4_turbo = "gpt-4-turbo"
    case o1 = "o1"
    case o1_mini = "o1-mini"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "OpenAI Model")
    static var caseDisplayRepresentations: [OpenAIModelEnum: DisplayRepresentation] = [
        .gpt5_2: "GPT-5.2",
        .gpt5_2_pro: "GPT-5.2 Pro",
        .gpt5_1: "GPT-5.1",
        .gpt5: "GPT-5",
        .gpt5_mini: "GPT-5 Mini",
        .gpt5_nano: "GPT-5 Nano",
        .gpt4_1: "GPT-4.1",
        .gptImage1_5: "GPT Image 1.5",
        .gptImage1: "GPT Image 1",
        .sora2: "Sora 2 (Fast)",
        .sora2_pro: "Sora 2 Pro (HQ)",
        .gpt4o: "GPT-4o",
        .gpt4o_mini: "GPT-4o Mini",
        .gpt4_turbo: "GPT-4 Turbo",
        .o1: "O1",
        .o1_mini: "O1 Mini"
    ]
}

enum AnthropicModelEnum: String, AppEnum {
    case sonnet4_5 = "claude-sonnet-4-5-20250929"
    case opus4_1 = "claude-opus-4-1-20250805"
    case opus4 = "claude-opus-4-20250514"
    case sonnet4 = "claude-sonnet-4-20250514"
    case sonnet3_5 = "claude-3-5-sonnet-20241022"
    case haiku3_5 = "claude-3-5-haiku-20241022"
    case opus3 = "claude-3-opus-20240229"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Anthropic Model")
    static var caseDisplayRepresentations: [AnthropicModelEnum: DisplayRepresentation] = [
        .sonnet4_5: "Claude Sonnet 4.5",
        .opus4_1: "Claude Opus 4.1",
        .opus4: "Claude Opus 4",
        .sonnet4: "Claude Sonnet 4",
        .sonnet3_5: "Claude 3.5 Sonnet",
        .haiku3_5: "Claude 3.5 Haiku",
        .opus3: "Claude 3 Opus"
    ]
}

enum GrokModelEnum: String, AppEnum {
    case grok4 = "grok-4"
    case grok4_fast = "grok-4-fast"
    case grok4_heavy = "grok-4-heavy"
    case grok_code_fast = "grok-code-fast"
    case grok3 = "grok-3"
    case grok3_mini = "grok-3-mini"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Grok Model")
    static var caseDisplayRepresentations: [GrokModelEnum: DisplayRepresentation] = [
        .grok4: "Grok 4",
        .grok4_fast: "Grok 4 Fast",
        .grok4_heavy: "Grok 4 Heavy",
        .grok_code_fast: "Grok Code Fast",
        .grok3: "Grok 3",
        .grok3_mini: "Grok 3 Mini"
    ]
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
                        modelId = UserDefaults.standard.string(forKey: "SelectedOpenAIModel") ?? "gpt-4o"
                    }
                    modelDisplayName = getOpenAIDisplayName(modelId)
                    
                    guard let apiKey = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !apiKey.isEmpty else {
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
                        modelId = UserDefaults.standard.string(forKey: "SelectedGrokModel") ?? "grok-4"
                    }
                    modelDisplayName = getGrokDisplayName(modelId)
                    
                    guard let apiKey = UserDefaults.standard.string(forKey: "Grok_API_Key"), !apiKey.isEmpty else {
                        response = "Please set your Grok API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    let grokResponse = try await client.makeGrokRequest(
                        prompt: question,
                        model: modelId,
                        apiKey: apiKey,
                        history: [],
                        enableWebSearch: false,
                        maxSearchResults: 10
                    )
                    response = grokResponse.content
                    
                case .anthropic:
                    // Use model override if provided, otherwise use settings
                    let modelId: String
                    if let override = anthropicModel {
                        modelId = override.rawValue
                    } else {
                        modelId = UserDefaults.standard.string(forKey: "SelectedAnthropicModel") ?? "claude-sonnet-4-20250514"
                    }
                    modelDisplayName = getAnthropicDisplayName(modelId)
                    guard let apiKey = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !apiKey.isEmpty else {
                        response = "Please set your Anthropic API key in the app settings"
                        return .result(value: response, dialog: IntentDialog(stringLiteral: response))
                    }
                    response = try await client.makeAnthropicRequest(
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
                    
                case .drawThings:
                    // Draw Things is image generation only, fallback to App Intents model
                    let appIntentsModel = UserDefaults.standard.string(forKey: "AppIntentsModel") ?? "gemma-3-4b-it-Q4_K_M.gguf"
                    let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

                    // Get model path - check if it's bundled or downloaded
                    var modelPath: String
                    if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
                        modelPath = Self.getIOSSafeModelPath(documentsPath: documentsPath, modelName: appIntentsModel)
                        modelDisplayName = "Gemma 3 4B (Fallback from Draw Things)"
                    } else {
                        modelPath = documentsPath.appendingPathComponent(appIntentsModel).path

                        // Check if the App Intents model exists
                        if !FileManager.default.fileExists(atPath: modelPath) {
                            // Fallback to bundled model if App Intents model doesn't exist
                            modelPath = Self.getIOSSafeModelPath(documentsPath: documentsPath, modelName: "gemma-3-4b-it-Q4_K_M.gguf")
                            modelDisplayName = "Gemma 3 4B (Fallback from Draw Things)"
                        } else {
                            let cleanName = appIntentsModel
                                .replacingOccurrences(of: ".gguf", with: "")
                                .replacingOccurrences(of: "-", with: " ")
                                .replacingOccurrences(of: "_", with: " ")
                            modelDisplayName = "\(cleanName) (Fallback from Draw Things)"
                        }
                    }
                    
                    let llm = LLM(from: modelPath)
                    await llm.respond(to: question)
                    response = llm.output
                    
                case .local:
                    // Shouldn't happen but handle it
                    modelDisplayName = "Local Model"
                    response = "Local model selected but cloud model expected"
                }
            } catch {
                response = "Error: \(error.localizedDescription)"
            }
        } else {
            // Local model - always use the App Intents model for Siri/Shortcuts
            let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let appIntentsModel = UserDefaults.standard.string(forKey: "AppIntentsModel") ?? "gemma-3-4b-it-Q4_K_M.gguf"

            // Always use the App Intents model for consistency with Siri/Shortcuts
            var modelPath: String
            if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
                modelPath = Self.getIOSSafeModelPath(documentsPath: documentsPath, modelName: appIntentsModel)
                modelDisplayName = "Gemma 3 4B"
            } else {
                modelPath = documentsPath.appendingPathComponent(appIntentsModel).path
                // Check if the App Intents model file exists
                if !FileManager.default.fileExists(atPath: modelPath) {
                    // Fallback to bundled model if App Intents model doesn't exist
                    modelPath = Self.getIOSSafeModelPath(documentsPath: documentsPath, modelName: "gemma-3-4b-it-Q4_K_M.gguf")
                    modelDisplayName = "Gemma 3 4B (Fallback)"
                } else {
                    // Extract display name from model filename
                    modelDisplayName = appIntentsModel
                        .replacingOccurrences(of: ".gguf", with: "")
                        .replacingOccurrences(of: "-", with: " ")
                        .replacingOccurrences(of: "_", with: " ")
                }
            }
            
            // Create LLM directly
            let llm = LLM(from: modelPath)
            await llm.respond(to: question)
            response = llm.output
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
        case "gpt-5.2": return "GPT-5.2"
        case "gpt-5.2-pro": return "GPT-5.2 Pro"
        case "gpt-5.1": return "GPT-5.1"
        case "gpt-5": return "GPT-5"
        case "gpt-5-mini": return "GPT-5 Mini"
        case "gpt-5-nano": return "GPT-5 Nano"
        case "gpt-4.1": return "GPT-4.1"
        case "gpt-4": return "GPT-4"
        case "gpt-4o": return "GPT-4o"
        case "gpt-4o-mini": return "GPT-4o Mini"
        case "gpt-4-turbo": return "GPT-4 Turbo"
        case "o1": return "O1"
        case "o1-mini": return "O1 Mini"
        case "dall-e-3": return "DALL-E 3"
        case "gpt-image-1.5": return "GPT Image 1.5"
        case "gpt-image-1": return "GPT Image 1"
        default: return modelId
        }
    }

    private func getGrokDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "grok-4": return "Grok 4"
        case "grok-4-fast": return "Grok 4 Fast"
        case "grok-4-heavy": return "Grok 4 Heavy"
        case "grok-code-fast": return "Grok Code Fast"
        case "grok-3": return "Grok 3"
        case "grok-3-mini": return "Grok 3 Mini"
        case "grok-2-image": return "Grok 2 Image"
        default: return modelId
        }
    }

    private func getAnthropicDisplayName(_ modelId: String) -> String {
        switch modelId {
        case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
        case "claude-opus-4-1-20250805": return "Claude Opus 4.1"
        case "claude-opus-4-20250514": return "Claude Opus 4"
        case "claude-sonnet-4-20250514": return "Claude Sonnet 4"
        case "claude-3-5-sonnet-20241022": return "Claude 3.5 Sonnet"
        case "claude-3-5-haiku-20241022": return "Claude 3.5 Haiku"
        case "claude-3-opus-20240229": return "Claude 3 Opus"
        default: return modelId
        }
    }

    // Helper to get iOS-safe model path (copies from bundle to Documents for mmap)
    private static func getIOSSafeModelPath(documentsPath: URL, modelName: String) -> String {
        let documentsModelPath = documentsPath.appendingPathComponent(modelName).path
        let resourceName = modelName.replacingOccurrences(of: ".gguf", with: "")

        #if os(iOS)
        // On iOS, mmap from app bundle fails for large files
        // Copy bundled model to Documents on first launch
        if FileManager.default.fileExists(atPath: documentsModelPath) {
            return documentsModelPath
        }

        if let bundlePath = Bundle.main.path(forResource: resourceName, ofType: "gguf") {
            do {
                try FileManager.default.copyItem(atPath: bundlePath, toPath: documentsModelPath)
                return documentsModelPath
            } catch {
                print("❌ iOS: Failed to copy model: \(error)")
            }
        }
        #endif

        return Bundle.main.path(forResource: resourceName, ofType: "gguf") ?? ""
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
    }
}
