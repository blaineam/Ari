//
//  AppIntents.swift
//  Ari
//
//  Ari's full App Intents capability catalog.
//
//  Every inference-running intent takes a dynamic Model parameter
//  (ModelEntity, resolved live from what is actually available on this
//  device) and routes through the SAME pipelines the app uses:
//  ChatModelBackend (Apple Intelligence / local engine), LLM (local MLX),
//  and CloudModelClient (cloud providers + image generation). There are no
//  intent-only inference paths.
//
//  PRIVACY RULES (match the in-app semantics, do not weaken):
//  - ConversationEntity queries only ever surface REGULAR conversations
//    (ConversationSpotlightIndexer.shouldIndex is the gate).
//  - Intents may never read or write PRIVATE conversation content —
//    private conversations are not resolvable as intent parameters at all,
//    and AppIntentPrivacyPolicy.canTarget is enforced again at perform time.
//  - Secrets (API keys / tokens / passphrases) live in the Keychain and are
//    structurally excluded from the settings catalog; GetSetting refuses
//    any secret-looking key as defense in depth.
//  - Fortress Mode blocks the same providers it blocks in-app, and
//    admin-locked Fortress settings cannot be changed via SetSetting.
//

import Foundation
import AppIntents
import CoreSpotlight
import AVFoundation
import PDFKit
import UniformTypeIdentifiers
import ImageIO

// MARK: - Helper Functions

/// Get the model path for an MLX model directory
private func getLocalModelPath(for modelName: String) -> String {
    // No bundled model anymore — resolve from downloaded models (mlx-models/
    // symlinks + Hub cache). Empty string means "not downloaded"; callers
    // handle that gracefully (cloud / Apple Intelligence fallback).
    if let resolved = MLXModelDownloader.resolveModelDirectory(modelName) {
        return resolved.path
    }
    return ""
}

// MARK: - Intent Errors

/// User-facing intent error. Shortcuts shows `localizedStringResource`;
/// LocalizedError conformance covers any other presentation path.
enum AriIntentError: Error, LocalizedError, CustomLocalizedStringResourceConvertible, Equatable {
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .message(let text): return "\(text)"
        }
    }

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

// MARK: - Privacy Policy

/// Single decision point for which conversations App Intents may touch.
///
/// DOCUMENTED CHOICE: intents can NEVER read or write a private
/// conversation — not even append when explicitly targeted. Private
/// conversations sit behind the app's biometric gate and encrypted store;
/// Shortcuts/Siri run outside that gate, so surfacing them as resolvable
/// entities (a precondition for explicit targeting) would already leak
/// their titles. This matches the Spotlight policy (never index private)
/// and ConversationEntityQuery (never resolve private).
enum AppIntentPrivacyPolicy {
    static func canTarget(_ conversation: Conversation) -> Bool {
        !conversation.isPrivate
    }

    static func resolvable(_ conversations: [Conversation]) -> [Conversation] {
        conversations.filter(canTarget)
    }
}

// MARK: - Model Display Names

/// Human-readable names for model identifiers, shared by ModelEntity and
/// the intents' dialogs. Mirrors the names used in the in-app pickers.
enum ModelDisplayName {
    static func openAI(_ modelId: String) -> String {
        switch modelId {
        case "gpt-6-astra": return "GPT-6 Astra"
        case "gpt-6.1-sol": return "GPT-6.1 Sol"
        case "gpt-6-sol": return "GPT-6 Sol"
        case "gpt-6-luna": return "GPT-6 Luna"
        case "gpt-5.6-sol": return "GPT-5.6 Sol"
        case "gpt-5.6-terra": return "GPT-5.6 Terra"
        case "gpt-5.6-luna": return "GPT-5.6 Luna"
        case "gpt-5.6-cyber": return "GPT-5.6 Cyber"
        case "gpt-5.5": return "GPT-5.5"
        case "gpt-5.5-pro": return "GPT-5.5 Pro"
        case "gpt-5.4": return "GPT-5.4"
        case "gpt-5.4-pro": return "GPT-5.4 Pro"
        case "gpt-5.4-mini": return "GPT-5.4 Mini"
        case "gpt-5.4-nano": return "GPT-5.4 Nano"
        case "gpt-5.2": return "GPT-5.2"
        case "gpt-5.2-pro": return "GPT-5.2 Pro"
        case "gpt-5.1": return "GPT-5.1"
        case "gpt-image-2.5-sunburst": return "GPT Image 2.5 Sunburst"
        case "gpt-image-2.5-flare": return "GPT Image 2.5 Flare"
        case "gpt-image-2": return "GPT Image 2"
        default: return modelId
        }
    }

    static func grok(_ modelId: String) -> String {
        switch modelId {
        case "grok-4.7": return "Grok 4.7"
        case "grok-4.6": return "Grok 4.6"
        case "grok-4.5": return "Grok 4.5"
        case "grok-4.3": return "Grok 4.3"
        case "grok-4.20-0309-reasoning": return "Grok 4.20 (Reasoning)"
        case "grok-4.20-0309-non-reasoning": return "Grok 4.20 (Non-Reasoning)"
        case "grok-4.20-multi-agent-0309": return "Grok 4.20 Multi-Agent"
        case "grok-build-0.1": return "Grok Build 0.1 (Coding)"
        case "grok-imagine-image-2.0": return "Grok Imagine Image 2.0"
        case "grok-imagine-image": return "Grok Imagine Image"
        case "grok-imagine-image-quality": return "Grok Imagine Image (Quality)"
        case "grok-imagine-video": return "Grok Imagine Video"
        case "grok-imagine-video-1.5": return "Grok Imagine Video 1.5"
        case "grok-imagine-video-1.5-lite": return "Grok Imagine Video 1.5 Lite"
        default: return modelId
        }
    }

    static func anthropic(_ modelId: String) -> String {
        switch modelId {
        case "claude-fable-5-1": return "Claude Fable 5.1"
        case "claude-opus-5-5": return "Claude Opus 5.5"
        case "claude-sonnet-5-5": return "Claude Sonnet 5.5"
        case "claude-haiku-5-5": return "Claude Haiku 5.5"
        case "claude-fable-5": return "Claude Fable 5"
        case "claude-opus-5": return "Claude Opus 5"
        case "claude-opus-4-8": return "Claude Opus 4.8"
        case "claude-opus-4-7": return "Claude Opus 4.7"
        case "claude-opus-4-6": return "Claude Opus 4.6"
        case "claude-sonnet-5": return "Claude Sonnet 5"
        case "claude-sonnet-4-6": return "Claude Sonnet 4.6"
        case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
        case "claude-opus-4-5-20251101": return "Claude Opus 4.5"
        case "claude-haiku-4-5-20251001": return "Claude Haiku 4.5"
        default: return modelId
        }
    }

    static func gemini(_ modelId: String) -> String {
        switch modelId {
        case "gemini-4-argon": return "Gemini 4 Argon"
        case "gemini-3.8-flash": return "Gemini 3.8 Flash"
        case "gemini-3.7-flash": return "Gemini 3.7 Flash"
        case "gemini-3.6-flash": return "Gemini 3.6 Flash"
        case "gemini-3.1-pro-preview": return "Gemini 3.1 Pro (Preview)"
        case "gemini-3.5-flash": return "Gemini 3.5 Flash"
        case "gemini-3.5-flash-lite": return "Gemini 3.5 Flash Lite"
        case "gemini-3.1-flash-lite": return "Gemini 3.1 Flash Lite"
        case "gemini-nano-banana-2.1": return "Nano Banana 2.1 (Image)"
        case "gemini-3-pro-image": return "Gemini 3 Pro Image"
        case "gemini-3.1-flash-image": return "Gemini 3.1 Flash Image"
        case "gemini-3.1-flash-lite-image": return "Gemini 3.1 Flash Lite Image"
        case "gemini-omni-1.1-flash": return "Gemini Omni Flash (Video)"
        case "veo-3.1-generate-preview": return "Veo 3.1 (Video)"
        case "veo-3.1-fast-generate-preview": return "Veo 3.1 Fast (Video)"
        case "veo-3.1-lite-generate-preview": return "Veo 3.1 Lite (Video)"
        default: return modelId
        }
    }

    static func name(provider: ModelProvider, modelID: String) -> String {
        switch provider {
        case .openai: return openAI(modelID)
        case .grok: return grok(modelID)
        case .anthropic: return anthropic(modelID)
        case .gemini: return gemini(modelID)
        case .bedrock: return BedrockModelInfo.displayName(for: modelID)
        case .appleIntelligence: return "Apple Intelligence"
        case .drawThings: return "Draw Things (\(modelID))"
        case .comfyUI: return "ComfyUI (\(ComfyUISettings.displayName(for: modelID)))"
        case .localAI: return "LocalAI (\(modelID))"
        case .claudeAgent: return "Claude Agent (\(modelID))"
        case .local, .ollama: return modelID
        case .openAICompatible:
            if let resolved = CustomEndpointRegistry.resolve(modelID) {
                return "\(resolved.model) (\(resolved.endpoint.displayName))"
            }
            return modelID
        }
    }
}

// MARK: - Model Catalog (dynamic, testable)

/// Everything the catalog needs to know about the current device/config.
/// A protocol so unit tests can drive the (pure) catalog logic with mocks —
/// no Keychain, no MLX, no FoundationModels.
protocol ModelCatalogDataSource {
    func hasAPIKey(_ provider: ModelProvider) -> Bool
    var bedrockConfigured: Bool { get }
    var appleIntelligenceAvailable: Bool { get }
    var fortressModeEnabled: Bool { get }
    /// Fully-downloaded MLX model directory names (bundled model first).
    func downloadedLocalModelNames() -> [String]
    var configuredOllamaModel: String { get }
    /// Models last seen on the user's OpenAI-compatible endpoint. Empty when
    /// no endpoint is configured, or when it has never validated.
    var customEndpointModels: [String] { get }
    var customEndpointConfigured: Bool { get }
    var configuredCustomEndpointModel: String { get }
    var drawThingsServerConfigured: Bool { get }
    var selectedDrawThingsModel: String { get }
    /// ComfyUI / LocalAI media servers. Default implementations below read
    /// their settings, so test doubles only override them when they care.
    var comfyUIConfigured: Bool { get }
    var selectedComfyUIModel: String { get }
    var localAIConfigured: Bool { get }
    var selectedLocalAIModel: String { get }
    /// Current in-app selection (used for the default model).
    var useSelectedModel: Bool { get }
    var selectedProvider: ModelProvider { get }
    func selectedModelID(for provider: ModelProvider) -> String
}

extension ModelCatalogDataSource {
    var comfyUIConfigured: Bool { ComfyUISettings.isConfigured }
    var selectedComfyUIModel: String { ComfyUISettings.selectedModel }
    var localAIConfigured: Bool { LocalAISettings.isConfigured && !LocalAISettings.selectedModel.isEmpty }
    var selectedLocalAIModel: String { LocalAISettings.selectedModel }
}

/// Production data source backed by the app's real state.
struct LiveModelCatalogDataSource: ModelCatalogDataSource {
    func hasAPIKey(_ provider: ModelProvider) -> Bool {
        if provider == .grok {
            return GrokCredentialResolver.hasCredentials()
        }
        let keychainKey: String?
        switch provider {
        case .openai: keychainKey = KeychainManager.openAIAPIKey
        case .anthropic: keychainKey = KeychainManager.anthropicAPIKey
        case .grok: keychainKey = KeychainManager.grokAPIKey
        case .gemini: keychainKey = KeychainManager.geminiAPIKey
        default: keychainKey = nil
        }
        guard let keychainKey else { return false }
        let value = KeychainManager.shared.getString(forKey: keychainKey)
        return value?.isEmpty == false
    }

    var bedrockConfigured: Bool { BedrockAuth.hasCredentials }

    var appleIntelligenceAvailable: Bool {
        ChatBackendSelector.foundationModelsBackend()?.availability.isAvailable == true
    }

    var fortressModeEnabled: Bool { FortressMode.shared.isEnabled }

    func downloadedLocalModelNames() -> [String] {
        // The recommended model is no longer bundled, so only list models that
        // are actually present on disk. An empty result is valid — it means the
        // user hasn't downloaded any local model yet.
        var names: [String] = []
        for model in MLXModelDownloader.shared.listDownloadedModelsDetailed()
        where !model.isPartial {
            names.append(model.name)
        }
        return names
    }

    var configuredOllamaModel: String {
        UserDefaults.standard.string(forKey: "SelectedOllamaModel") ?? "llama3.2"
    }

    var customEndpointModels: [String] { CustomEndpointRegistry.allComposedModelIDs() }

    var customEndpointConfigured: Bool { CustomEndpointSettings.isConfigured }

    var configuredCustomEndpointModel: String { CustomEndpointSettings.selectedModel }

    var drawThingsServerConfigured: Bool {
        !(UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "").isEmpty
    }

    var selectedDrawThingsModel: String {
        let stored = UserDefaults.standard.string(forKey: "SelectedDrawThingsModel") ?? ""
        return stored.isEmpty ? "draw-things" : stored
    }

    var useSelectedModel: Bool { UserDefaults.standard.bool(forKey: "UseSelectedModel") }

    var selectedProvider: ModelProvider {
        ModelProvider(rawValue: UserDefaults.standard.string(forKey: "SelectedCloudProvider") ?? "Local") ?? .local
    }

    func selectedModelID(for provider: ModelProvider) -> String {
        let defaults = UserDefaults.standard
        switch provider {
        case .local:
            return defaults.string(forKey: "SelectedLocalModel") ?? MLXModelRegistry.recommendedLocalModelName
        case .appleIntelligence:
            return ModelCatalog.appleIntelligenceModelID
        case .openai:
            return defaults.string(forKey: "SelectedOpenAIModel") ?? "gpt-5.5"
        case .anthropic:
            return defaults.string(forKey: "SelectedAnthropicModel") ?? "claude-sonnet-5"
        case .grok:
            return defaults.string(forKey: "SelectedGrokModel") ?? "grok-4.5"
        case .gemini:
            return defaults.string(forKey: "SelectedGeminiModel") ?? ModelSelectionHelper.geminiDefaultChatModel
        case .ollama:
            return configuredOllamaModel
        case .openAICompatible:
            return configuredCustomEndpointModel
        case .bedrock:
            return defaults.string(forKey: "SelectedBedrockModel") ?? "anthropic.claude-sonnet-5-5"
        case .drawThings:
            return selectedDrawThingsModel
        case .comfyUI:
            return selectedComfyUIModel
        case .localAI:
            return selectedLocalAIModel
        case .claudeAgent:
            return defaults.string(forKey: "SelectedClaudeAgentModel") ?? "sonnet"
        }
    }
}

/// Pure catalog logic: which models exist right now, and which one is the
/// default. Resolved live on every entity query, so newly downloaded local
/// models / newly configured providers appear in Shortcuts automatically.
enum ModelCatalog {
    static let appleIntelligenceModelID = "apple-intelligence"

    /// Production data source. Swappable in tests if a test ever needs to
    /// exercise the live wrapper (catalog tests should pass mocks directly).
    nonisolated(unsafe) static var liveSource: ModelCatalogDataSource = LiveModelCatalogDataSource()

    static func entityID(provider: ModelProvider, modelID: String) -> String {
        "\(provider.rawValue)::\(modelID)"
    }

    static func parseEntityID(_ id: String) -> (provider: ModelProvider, modelID: String)? {
        guard let range = id.range(of: "::") else { return nil }
        guard let provider = ModelProvider(rawValue: String(id[..<range.lowerBound])) else { return nil }
        let modelID = String(id[range.upperBound...])
        guard !modelID.isEmpty else { return nil }
        return (provider, modelID)
    }

    /// True when the model generates images rather than chat text.
    static func isImageGenerationModel(provider: ModelProvider, modelID: String) -> Bool {
        switch provider {
        case .openai: return modelID.hasPrefix("gpt-image-")
        case .grok: return modelID.hasPrefix("grok-imagine-image")
        case .gemini: return ModelSelectionHelper.isGeminiImageModel(modelID)
        case .drawThings, .comfyUI, .localAI: return true
        default: return false
        }
    }

    /// True when the model can EDIT an existing image (accepts input
    /// images). Draw Things only generates in Ari — everything else that
    /// generates can also edit.
    static func supportsImageEditing(provider: ModelProvider, modelID: String) -> Bool {
        // ComfyUI and LocalAI take a picture in (image-to-image, or the first
        // frame of a clip); Draw Things' edit path isn't wired for intents.
        isImageGenerationModel(provider: provider, modelID: modelID) && provider != .drawThings
    }

    /// The image-capable subset of the catalog (same configuration /
    /// Fortress gates as `entities`). `editing: true` narrows further to
    /// models that accept input images.
    static func imageEntities(from source: ModelCatalogDataSource, editing: Bool) -> [ModelEntity] {
        entities(from: source).filter { entity in
            guard let provider = entity.provider else { return false }
            return editing
                ? supportsImageEditing(provider: provider, modelID: entity.modelID)
                : isImageGenerationModel(provider: provider, modelID: entity.modelID)
        }
    }

    /// Default image model = the app's current selection when it is an
    /// image-capable model; otherwise the same provider fallback order the
    /// in-app image pipeline uses (Draw Things → Grok → OpenAI → Gemini,
    /// Draw Things skipped for editing).
    static func defaultImageEntity(from source: ModelCatalogDataSource, editing: Bool) -> ModelEntity? {
        let available = imageEntities(from: source, editing: editing)
        if source.useSelectedModel {
            let provider = source.selectedProvider
            let wantedID = entityID(provider: provider, modelID: source.selectedModelID(for: provider))
            if let match = available.first(where: { $0.id == wantedID }) {
                return match
            }
        }
        let fallbackOrder: [ModelProvider] = editing
            ? [.grok, .openai, .gemini]
            : [.drawThings, .comfyUI, .localAI, .grok, .openai, .gemini]
        for provider in fallbackOrder {
            if let match = available.first(where: { $0.provider == provider }) {
                return match
            }
        }
        return available.first
    }

    /// Every model currently available, in display order: Apple Intelligence,
    /// local MLX models, then configured cloud providers. Fortress Mode
    /// filters out blocked (non-private) providers, same as the app does.
    static func entities(from source: ModelCatalogDataSource) -> [ModelEntity] {
        var result: [ModelEntity] = []
        let fortress = source.fortressModeEnabled

        func allowed(_ provider: ModelProvider) -> Bool {
            !fortress || provider.isPrivateProvider
        }

        func append(_ provider: ModelProvider, _ modelID: String) {
            result.append(ModelEntity(
                id: entityID(provider: provider, modelID: modelID),
                providerRawValue: provider.rawValue,
                modelID: modelID,
                displayName: ModelDisplayName.name(provider: provider, modelID: modelID)
            ))
        }

        if source.appleIntelligenceAvailable {
            append(.appleIntelligence, appleIntelligenceModelID)
        }

        for name in source.downloadedLocalModelNames() {
            append(.local, name)
        }

        if allowed(.openai), source.hasAPIKey(.openai) {
            for model in ModelSelectionHelper.openAIModels { append(.openai, model) }
        }
        if allowed(.anthropic), source.hasAPIKey(.anthropic) {
            for model in ModelSelectionHelper.anthropicModels { append(.anthropic, model) }
        }
        if allowed(.grok), source.hasAPIKey(.grok) {
            for model in ModelSelectionHelper.grokModels { append(.grok, model) }
        }
        if allowed(.gemini), source.hasAPIKey(.gemini) {
            for model in ModelSelectionHelper.geminiModels { append(.gemini, model) }
        }
        if allowed(.ollama) {
            append(.ollama, source.configuredOllamaModel)
        }
        if allowed(.openAICompatible), source.customEndpointConfigured {
            // Every model the endpoint last advertised, so Shortcuts and the
            // watch offer the same list the chat picker does. Fall back to the
            // stored selection when /v1/models has never been fetched.
            let models = source.customEndpointModels.isEmpty
                ? [source.configuredCustomEndpointModel].filter { !$0.isEmpty }
                : source.customEndpointModels
            for model in models { append(.openAICompatible, model) }
        }
        if allowed(.bedrock), source.bedrockConfigured {
            for model in BedrockModelInfo.availableModels { append(.bedrock, model.modelID) }
        }
        if allowed(.drawThings), source.drawThingsServerConfigured {
            append(.drawThings, source.selectedDrawThingsModel)
        }
        if allowed(.comfyUI), source.comfyUIConfigured {
            append(.comfyUI, source.selectedComfyUIModel.isEmpty ? "comfyui" : source.selectedComfyUIModel)
        }
        if allowed(.localAI), source.localAIConfigured {
            append(.localAI, source.selectedLocalAIModel)
        }

        return result
    }

    /// The default model = the app's current selection, when it is present
    /// in the catalog; otherwise the first available model.
    static func defaultEntity(from source: ModelCatalogDataSource) -> ModelEntity? {
        let all = entities(from: source)
        let provider: ModelProvider = source.useSelectedModel ? source.selectedProvider : .local
        let modelID = source.selectedModelID(for: provider)
        let wantedID = entityID(provider: provider, modelID: modelID)
        if let match = all.first(where: { $0.id == wantedID }) {
            return match
        }
        // Selection not currently available (key removed, model deleted,
        // fortress) — fall back to the first available model.
        return all.first
    }
}

// MARK: - Model Entity

/// AppEntity for "a model Ari can run right now": Apple Intelligence (when
/// available), each fully-downloaded local MLX model, and every configured
/// cloud provider's models. Queried live, so the list in Shortcuts always
/// matches the app.
struct ModelEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "AI Model")
    static let defaultQuery = ModelEntityQuery()

    /// "<provider rawValue>::<model id>"
    var id: String
    var providerRawValue: String
    var modelID: String
    var displayName: String

    var provider: ModelProvider? { ModelProvider(rawValue: providerRawValue) }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(displayName)",
            subtitle: "\(providerRawValue)"
        )
    }
}

struct ModelEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    private func catalog() -> [ModelEntity] {
        ModelCatalog.entities(from: ModelCatalog.liveSource)
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [ModelEntity] {
        let all = catalog()
        return identifiers.compactMap { id in all.first(where: { $0.id == id }) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ModelEntity] {
        catalog()
    }

    @MainActor
    func entities(matching string: String) async throws -> [ModelEntity] {
        catalog().filter {
            $0.displayName.localizedCaseInsensitiveContains(string)
                || $0.modelID.localizedCaseInsensitiveContains(string)
                || $0.providerRawValue.localizedCaseInsensitiveContains(string)
        }
    }

    @MainActor
    func defaultResult() async -> ModelEntity? {
        ModelCatalog.defaultEntity(from: ModelCatalog.liveSource)
    }
}

// MARK: - Image Model Entities

/// AppEntity for "a model that can GENERATE images right now": the
/// image-capable subset of the live catalog (Draw Things, Grok Imagine,
/// GPT Image, Gemini image models — as configured, Fortress-filtered).
/// Distinct from ModelEntity so the Shortcuts picker for the image intents
/// only ever offers image-capable choices.
struct ImageModelEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Image Model")
    static let defaultQuery = ImageModelEntityQuery()

    /// "<provider rawValue>::<model id>" (same scheme as ModelEntity).
    var id: String
    var providerRawValue: String
    var modelID: String
    var displayName: String

    var provider: ModelProvider? { ModelProvider(rawValue: providerRawValue) }

    init(from model: ModelEntity) {
        id = model.id
        providerRawValue = model.providerRawValue
        modelID = model.modelID
        displayName = model.displayName
    }

    /// Bridge back to the carrier type the shared image pipeline takes.
    var asModelEntity: ModelEntity {
        ModelEntity(id: id, providerRawValue: providerRawValue, modelID: modelID, displayName: displayName)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(providerRawValue)")
    }
}

struct ImageModelEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    private func catalog() -> [ImageModelEntity] {
        ModelCatalog.imageEntities(from: ModelCatalog.liveSource, editing: false)
            .map(ImageModelEntity.init)
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [ImageModelEntity] {
        let all = catalog()
        return identifiers.compactMap { id in all.first(where: { $0.id == id }) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ImageModelEntity] {
        catalog()
    }

    @MainActor
    func entities(matching string: String) async throws -> [ImageModelEntity] {
        catalog().filter {
            $0.displayName.localizedCaseInsensitiveContains(string)
                || $0.modelID.localizedCaseInsensitiveContains(string)
                || $0.providerRawValue.localizedCaseInsensitiveContains(string)
        }
    }

    @MainActor
    func defaultResult() async -> ImageModelEntity? {
        ModelCatalog.defaultImageEntity(from: ModelCatalog.liveSource, editing: false)
            .map(ImageModelEntity.init)
    }
}

/// AppEntity for "a model that can EDIT images right now" — like
/// ImageModelEntity but restricted to edit-capable providers (Draw Things
/// generates only, so it never appears here).
struct ImageEditModelEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Image Edit Model")
    static let defaultQuery = ImageEditModelEntityQuery()

    /// "<provider rawValue>::<model id>" (same scheme as ModelEntity).
    var id: String
    var providerRawValue: String
    var modelID: String
    var displayName: String

    var provider: ModelProvider? { ModelProvider(rawValue: providerRawValue) }

    init(from model: ModelEntity) {
        id = model.id
        providerRawValue = model.providerRawValue
        modelID = model.modelID
        displayName = model.displayName
    }

    /// Bridge back to the carrier type the shared image pipeline takes.
    var asModelEntity: ModelEntity {
        ModelEntity(id: id, providerRawValue: providerRawValue, modelID: modelID, displayName: displayName)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(providerRawValue)")
    }
}

struct ImageEditModelEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    private func catalog() -> [ImageEditModelEntity] {
        ModelCatalog.imageEntities(from: ModelCatalog.liveSource, editing: true)
            .map(ImageEditModelEntity.init)
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [ImageEditModelEntity] {
        let all = catalog()
        return identifiers.compactMap { id in all.first(where: { $0.id == id }) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ImageEditModelEntity] {
        catalog()
    }

    @MainActor
    func entities(matching string: String) async throws -> [ImageEditModelEntity] {
        catalog().filter {
            $0.displayName.localizedCaseInsensitiveContains(string)
                || $0.modelID.localizedCaseInsensitiveContains(string)
                || $0.providerRawValue.localizedCaseInsensitiveContains(string)
        }
    }

    @MainActor
    func defaultResult() async -> ImageEditModelEntity? {
        ModelCatalog.defaultImageEntity(from: ModelCatalog.liveSource, editing: true)
            .map(ImageEditModelEntity.init)
    }
}

// MARK: - Intent Model Router

/// THE single inference entry point for App Intents. Routes to the exact
/// same pipelines the app's Bot uses: ChatModelBackend for Apple
/// Intelligence (with local-engine fallback), LLM for local MLX models, and
/// CloudModelClient's streaming requests for cloud providers. Applies the
/// same Fortress Mode gates as Bot.respond.
@MainActor
enum IntentModelRouter {
    struct ResolvedModel {
        let provider: ModelProvider
        let modelID: String
        let displayName: String
    }

    /// Resolve the user's chosen ModelEntity (or the current app selection
    /// when nil) into a concrete provider + model.
    static func resolve(_ entity: ModelEntity?) -> ResolvedModel {
        if let entity, let provider = entity.provider {
            return ResolvedModel(provider: provider, modelID: entity.modelID, displayName: entity.displayName)
        }
        if let fallback = ModelCatalog.defaultEntity(from: ModelCatalog.liveSource),
           let provider = fallback.provider {
            return ResolvedModel(provider: provider, modelID: fallback.modelID, displayName: fallback.displayName)
        }
        let fallback = MLXModelRegistry.recommendedLocalModelName
        return ResolvedModel(provider: .local, modelID: fallback, displayName: fallback)
    }

    /// Run a single text response through the app's pipelines.
    static func respond(
        to prompt: String,
        model: ResolvedModel,
        history: [Chat] = [],
        imageDataArray: [Data] = [],
        maxTokens: Int? = nil
    ) async throws -> String {
        // Free tier: cloud and server models need Ari Pro or Miller Suite. Shortcuts and Siri keep working on the
        // on-device model instead of failing.
        var model = model
        if model.provider.requiresAriPaidTier, !(await AriSuite.shared.isEntitled()) {
            let local = MLXModelRegistry.recommendedLocalModelName
            model = ResolvedModel(provider: .local, modelID: local, displayName: local)
        }
        // Fortress Mode: same provider gate as Bot.respond.
        guard FortressMode.shared.isProviderAllowed(model.provider) else {
            throw AriIntentError.message(FortressMode.shared.blockedMessage(for: model.provider))
        }

        let client = CloudModelClient()

        switch model.provider {
        case .appleIntelligence:
            // System foundation model via the swappable backend protocol,
            // local-engine fallback when unavailable — same as Bot.
            let backendHistory = ChatBackendMessage.from(history)
            if let foundation = ChatBackendSelector.foundationModelsBackend(),
               foundation.availability.isAvailable {
                return try await foundation.respond(
                    to: prompt,
                    history: backendHistory,
                    instructions: AriPersona.instructions
                )
            }
            let fallback = LocalEngineBackend()
            guard fallback.availability.isAvailable else {
                throw AriIntentError.message(
                    "Apple Intelligence is unavailable on this device and no local model is downloaded. Go to Settings → Model Management in Ari to download one."
                )
            }
            return try await fallback.respond(
                to: prompt,
                history: backendHistory,
                instructions: AriPersona.instructions
            )

        case .local:
            let path = getLocalModelPath(for: model.modelID)
            guard !path.isEmpty else {
                throw AriIntentError.message(
                    "\(model.displayName) is not downloaded. Go to Settings → Model Management in Ari to download it."
                )
            }
            // MAIN-THREAD AUDIT (watch-relay freeze fix): the local MLX
            // engine — LLM(from:) setup, the multi-GB model load, AND the
            // token-generation loop — runs on a DETACHED background task.
            // This @MainActor function is awaited from watch-relay and
            // App Intents contexts; doing that work inline used to compete
            // with the UI thread while Ari was foregrounded.
            return try await Self.respondWithLocalModel(path: path, prompt: prompt, history: history)

        case .openai:
            guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !apiKey.isEmpty else {
                throw AriIntentError.message("Please set your OpenAI API key in Ari's settings.")
            }
            // Image models can't chat — same coercion Bot applies.
            let chatModel = model.modelID.hasPrefix("gpt-image-") ? "gpt-5.5" : model.modelID
            return try await client.makeOpenAIRequestStreaming(
                prompt: prompt,
                model: chatModel,
                apiKey: apiKey,
                history: history,
                imageDataArray: imageDataArray
            )

        case .anthropic:
            guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !apiKey.isEmpty else {
                throw AriIntentError.message("Please set your Anthropic API key in Ari's settings.")
            }
            return try await client.makeAnthropicRequestStreaming(
                prompt: prompt,
                model: model.modelID,
                apiKey: apiKey,
                history: history,
                imageDataArray: imageDataArray,
                maxTokens: maxTokens
            )

        case .claudeAgent:
            #if os(macOS)
            guard ClaudeCodeCLI.isAvailable else {
                throw AriIntentError.message(ClaudeAgentError.helperNotInstalled.errorDescription ?? "Claude Agent isn't set up.")
            }
            // No conversationID here: Shortcuts turns are one-offs, so they get
            // a throwaway CLI session with the history carried in the prompt.
            return try await client.makeClaudeAgentRequestStreaming(
                prompt: prompt,
                model: model.modelID,
                history: history,
                imageDataArray: imageDataArray
            )
            #else
            throw AriIntentError.message(ClaudeAgentError.unsupportedPlatform.errorDescription ?? "")
            #endif

        case .grok:
            guard let apiKey = GrokCredentialResolver.bearerTokenSync(), !apiKey.isEmpty else {
                throw AriIntentError.message("Please sign in with SuperGrok or set your Grok API key in Ari's settings.")
            }
            let chatModel = model.modelID.hasPrefix("grok-imagine-") ? ModelSelectionHelper.grokDefaultChatModel : model.modelID
            return try await client.makeGrokRequestStreaming(
                prompt: prompt,
                model: chatModel,
                apiKey: apiKey,
                history: history,
                imageDataArray: imageDataArray
            )

        case .gemini:
            guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !apiKey.isEmpty else {
                throw AriIntentError.message("Please set your Gemini API key in Ari's settings.")
            }
            let chatModel = ModelSelectionHelper.isGeminiMediaModel(model.modelID)
                ? ModelSelectionHelper.geminiDefaultChatModel : model.modelID
            return try await client.makeGeminiRequestStreaming(
                prompt: prompt,
                model: chatModel,
                apiKey: apiKey,
                history: history,
                imageDataArray: imageDataArray,
                maxTokens: maxTokens
            )

        case .ollama:
            let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
            return try await client.makeOllamaRequestStreaming(
                prompt: prompt,
                model: model.modelID,
                baseURL: baseURL,
                history: history,
                imageDataArray: imageDataArray
            )

        case .openAICompatible:
            guard CustomEndpointSettings.isConfigured else {
                throw AriIntentError.message("Please set your OpenAI-compatible server URL in Ari's settings.")
            }
            return try await client.makeCustomOpenAIRequestStreaming(
                prompt: prompt,
                model: CustomEndpointRegistry.resolve(model.modelID)?.model ?? model.modelID,
                baseURL: CustomEndpointRegistry.resolve(model.modelID)?.endpoint.baseURL ?? CustomEndpointSettings.baseURL,
                apiKey: CustomEndpointRegistry.resolve(model.modelID).map { CustomEndpointRegistry.apiKey(for: $0.endpoint) } ?? CustomEndpointSettings.apiKey,
                history: history,
                imageDataArray: imageDataArray
            )

        case .bedrock:
            guard BedrockAuth.hasCredentials else {
                throw AriIntentError.message("Please configure your AWS Bedrock credentials in Ari's settings.")
            }
            let regionStr = UserDefaults.standard.string(forKey: "SelectedBedrockRegion") ?? "us-east-1"
            let region = AWSBedrockRegion(rawValue: regionStr) ?? .usEast1
            // Same GovCloud-only gate as Bot.respond.
            guard FortressMode.shared.isRegionAllowed(region) else {
                throw AriIntentError.message(
                    "Fortress Mode (GovCloud-only) is active. The selected region \(region.displayName) is not a GovCloud region."
                )
            }
            let useFIPS = UserDefaults.standard.bool(forKey: "BedrockUseFIPS")
            return try await client.makeBedrockRequestStreaming(
                prompt: prompt,
                model: model.modelID,
                credentials: BedrockAuth.mode == .iamCredentials ? AWSCredentials.fromKeychain() : nil,
                region: region,
                history: history,
                useFIPS: useFIPS,
                bearerToken: BedrockAuth.mode == .bearerToken ? BedrockAuth.bearerToken : nil
            )

        case .drawThings, .comfyUI, .localAI:
            throw AriIntentError.message(
                model.provider == .drawThings
                    ? "Draw Things only generates images. Use the Generate Image intent instead."
                    : "\(model.provider.rawValue) only generates images and video. Use the Generate Image intent instead."
            )
        }
    }

    // MARK: Off-main inference seam (regression-tested)

    /// Runs `work` on a DETACHED background task — never the main actor.
    /// The heavy local-engine path goes through here so a watch question
    /// or Siri intent can never block the UI thread with a model load or
    /// token generation (the build-553 "iPhone froze with Ari foregrounded"
    /// report). Kept as a named seam so WatchRelayTests can assert the
    /// off-main guarantee without loading a model.
    nonisolated static func offMainActor<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await Task.detached(priority: priority) {
            try await work()
        }.value
    }

    /// Local-MLX inference, fully off the main actor. Mirrors
    /// LocalEngineBackend's load-check sequence so load failures surface
    /// as readable errors (→ error chunks on the watch) instead of empty
    /// output.
    private nonisolated static func respondWithLocalModel(
        path: String,
        prompt: String,
        history: [Chat]
    ) async throws -> String {
        try await offMainActor {
            let llm = LLM(from: path, history: history)
            await llm.awaitModelLoad()
            if let loadError = llm.modelLoadError {
                throw AriIntentError.message(loadError)
            }
            guard llm.isModelLoaded else {
                throw AriIntentError.message(
                    "The local model could not be loaded. Try re-downloading it in Ari's Settings → Model Management."
                )
            }
            await llm.respond(to: prompt)
            return llm.output
        }
    }
}

// MARK: - Conversation Writing (intents → ChatModel)

/// Appends an intent-produced exchange to a REGULAR conversation through
/// ChatModel (which handles persistence, sync, and Spotlight re-indexing).
@MainActor
enum IntentConversationWriter {
    static func append(
        question: String,
        response: String,
        model: IntentModelRouter.ResolvedModel,
        to conversationID: UUID
    ) {
        guard var conversation = ChatModel.shared.conversations.first(where: { $0.id == conversationID }),
              AppIntentPrivacyPolicy.canTarget(conversation) else {
            return
        }
        if conversation.title == "New Chat" {
            conversation.title = String(question.prefix(50))
        }
        let userMessage = Message(content: question, isCurrentUser: true)
        var botMessage = Message(content: response, isCurrentUser: false)
        botMessage.generatedByProvider = model.provider
        botMessage.generatedByModel = model.modelID
        conversation.messages.append(userMessage)
        conversation.messages.append(botMessage)
        conversation.history.append(Chat(role: .user, content: question))
        conversation.history.append(Chat(role: .bot, content: response))
        ChatModel.shared.update(conversation)
    }

    /// Appends an image-generation exchange: the user's prompt plus an
    /// assistant message carrying the generated image (saved to the regular
    /// GeneratedImages store and referenced by filename) so the iPhone
    /// conversation shows the SAME image the watch received. Returns false
    /// when the conversation can't be targeted (e.g. it became private).
    @discardableResult
    static func appendImage(
        question: String,
        imageData: Data,
        model: IntentModelRouter.ResolvedModel,
        to conversationID: UUID
    ) -> Bool {
        guard var conversation = ChatModel.shared.conversations.first(where: { $0.id == conversationID }),
              AppIntentPrivacyPolicy.canTarget(conversation) else {
            return false
        }
        if conversation.title == "New Chat" {
            conversation.title = String(question.prefix(50))
        }
        let userMessage = Message(content: question, isCurrentUser: true)
        var botMessage = Message(content: "Here's the image you asked for from your Apple Watch.", isCurrentUser: false)
        botMessage.generatedByProvider = model.provider
        botMessage.generatedByModel = model.modelID
        // Persist the generated image into the regular (non-private) store and
        // reference it by filename — the watch only ever targets regular
        // conversations, so this never writes to the encrypted private store.
        if let filename = try? ImageEncryptionHelper.shared.saveGeneratedImage(
            data: imageData,
            isPrivate: false,
            userPrompt: question,
            modelName: model.displayName
        ) {
            botMessage.imageFilename = filename
        }
        conversation.messages.append(userMessage)
        conversation.messages.append(botMessage)
        conversation.history.append(Chat(role: .user, content: question))
        conversation.history.append(Chat(role: .bot, content: "[Generated an image: \(question)]"))
        ChatModel.shared.update(conversation)
        return botMessage.imageFilename != nil
    }
}

// MARK: - App Enum Definitions (legacy AskAri parameters, kept so existing
// user shortcuts don't break; the dynamic Model parameter supersedes them)

enum AIProviderEnum: String, AppEnum {
    case appleIntelligence = "Apple Intelligence"
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    case grok = "Grok"
    case ollama = "Ollama"
    case openAICompatible = "OpenAI-Compatible"
    case local = "Local"
    case bedrock = "AWS Bedrock"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "AI Provider")
    static var caseDisplayRepresentations: [AIProviderEnum: DisplayRepresentation] = [
        .appleIntelligence: "Apple Intelligence",
        .openai: "OpenAI",
        .anthropic: "Anthropic",
        .grok: "Grok",
        .ollama: "Ollama",
        .openAICompatible: "Custom (OpenAI-Compatible)",
        .local: "Local",
        .bedrock: "AWS Bedrock"
    ]

    var modelProvider: ModelProvider {
        switch self {
        case .appleIntelligence: return .appleIntelligence
        case .openai: return .openai
        case .anthropic: return .anthropic
        case .grok: return .grok
        case .ollama: return .ollama
        case .openAICompatible: return .openAICompatible
        case .local: return .local
        case .bedrock: return .bedrock
        }
    }
}

enum OpenAIModelEnum: String, AppEnum {
    case gpt6_astra = "gpt-6-astra"
    case gpt6_1_sol = "gpt-6.1-sol"
    case gpt6_sol = "gpt-6-sol"
    case gpt6_luna = "gpt-6-luna"
    case gpt5_6_sol = "gpt-5.6-sol"
    case gpt5_6_terra = "gpt-5.6-terra"
    case gpt5_6_luna = "gpt-5.6-luna"
    case gpt5_6_cyber = "gpt-5.6-cyber"
    case gpt5_5 = "gpt-5.5"
    case gpt5_5_pro = "gpt-5.5-pro"
    case gpt5_4 = "gpt-5.4"
    case gpt5_4_pro = "gpt-5.4-pro"
    case gpt5_4_mini = "gpt-5.4-mini"
    case gpt5_2 = "gpt-5.2"
    case gpt5_2_pro = "gpt-5.2-pro"
    case gptImage2 = "gpt-image-2"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "OpenAI Model")
    static var caseDisplayRepresentations: [OpenAIModelEnum: DisplayRepresentation] = [
        .gpt6_astra: "GPT-6 Astra",
        .gpt6_1_sol: "GPT-6.1 Sol",
        .gpt6_sol: "GPT-6 Sol",
        .gpt6_luna: "GPT-6 Luna",
        .gpt5_6_sol: "GPT-5.6 Sol",
        .gpt5_6_terra: "GPT-5.6 Terra",
        .gpt5_6_luna: "GPT-5.6 Luna",
        .gpt5_6_cyber: "GPT-5.6 Cyber",
        .gpt5_5: "GPT-5.5",
        .gpt5_5_pro: "GPT-5.5 Pro",
        .gpt5_4: "GPT-5.4",
        .gpt5_4_pro: "GPT-5.4 Pro",
        .gpt5_4_mini: "GPT-5.4 Mini",
        .gpt5_2: "GPT-5.2",
        .gpt5_2_pro: "GPT-5.2 Pro",
        .gptImage2: "GPT Image 2"
    ]
}

enum AnthropicModelEnum: String, AppEnum {
    case fable5_1 = "claude-fable-5-1"
    case opus5_5 = "claude-opus-5-5"
    case sonnet5_5 = "claude-sonnet-5-5"
    case haiku5_5 = "claude-haiku-5-5"
    case fable5 = "claude-fable-5"
    case opus5 = "claude-opus-5"
    case sonnet5 = "claude-sonnet-5"
    case opus4_8 = "claude-opus-4-8"
    case opus4_7 = "claude-opus-4-7"
    case opus4_6 = "claude-opus-4-6"
    case opus4_5 = "claude-opus-4-5-20251101"
    case sonnet4_6 = "claude-sonnet-4-6"
    case haiku4_5 = "claude-haiku-4-5-20251001"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Anthropic Model")
    static var caseDisplayRepresentations: [AnthropicModelEnum: DisplayRepresentation] = [
        .fable5_1: "Claude Fable 5.1",
        .opus5_5: "Claude Opus 5.5",
        .sonnet5_5: "Claude Sonnet 5.5",
        .haiku5_5: "Claude Haiku 5.5",
        .fable5: "Claude Fable 5",
        .opus5: "Claude Opus 5",
        .sonnet5: "Claude Sonnet 5",
        .opus4_8: "Claude Opus 4.8",
        .opus4_7: "Claude Opus 4.7",
        .opus4_6: "Claude Opus 4.6",
        .opus4_5: "Claude Opus 4.5",
        .sonnet4_6: "Claude Sonnet 4.6",
        .haiku4_5: "Claude Haiku 4.5"
    ]
}

enum GrokModelEnum: String, AppEnum {
    case grok4_7 = "grok-4.7"
    case grok4_6 = "grok-4.6"
    case grok4_5 = "grok-4.5"
    case grok4_3 = "grok-4.3"
    case grok4_20_reasoning = "grok-4.20-0309-reasoning"
    case grok4_20_non_reasoning = "grok-4.20-0309-non-reasoning"
    case grok4_20_multi_agent = "grok-4.20-multi-agent-0309"
    case grokBuild0_1 = "grok-build-0.1"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Grok Model")
    static var caseDisplayRepresentations: [GrokModelEnum: DisplayRepresentation] = [
        .grok4_7: "Grok 4.7",
        .grok4_6: "Grok 4.6",
        .grok4_5: "Grok 4.5",
        .grok4_3: "Grok 4.3",
        .grok4_20_reasoning: "Grok 4.20 (Reasoning)",
        .grok4_20_non_reasoning: "Grok 4.20 (Non-Reasoning)",
        .grok4_20_multi_agent: "Grok 4.20 Multi-Agent",
        .grokBuild0_1: "Grok Build 0.1 (Coding)"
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
    /// Round 17: never from a locked device (Siri runs intents there): it reaches a conversation's title and contents.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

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

// MARK: - Look at Something

/// Opens the camera viewfinder.
///
/// A request rather than a direct presentation, because the intent can run
/// before there is any interface to present into — from the Lock Screen, from
/// the Action Button, from Siri while the app is cold. The flag survives that
/// gap; the chat picks it up as soon as it exists.
@MainActor
enum LiveLookLaunch {

    static let notification = Notification.Name("ari.live-look.requested")
    private static var pending = false

    static func request() {
        pending = true
        NotificationCenter.default.post(name: notification, object: nil)
    }

    /// True once, for whoever is ready to act on it.
    static func takePending() -> Bool {
        defer { pending = false }
        return pending
    }
}

/// The app's half of `OpenLookIntent` (shared with the Lock Screen control, see LookControlIntent.swift).
enum LookLaunchBridge {
    @MainActor static func perform() { LiveLookLaunch.request() }
}

struct LookAtSomething: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let title: LocalizedStringResource = "Look at Something"
    static let description = IntentDescription(
        "Opens Ari's camera so you can ask about whatever is in front of it."
    )
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        LiveLookLaunch.request()
        return .result()
    }
}

// MARK: - Ask Ari Intent

struct AskAri: AppIntent {
    /// Round 17: never from a locked device (Siri runs intents there): it reaches a conversation's contents, the stored API keys and credits.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Ask Ari"
    static var description = IntentDescription(
        "Ask Ari a question and get a response. Pick any available model and optionally continue an existing conversation."
    )

    @Parameter(title: "Question")
    var question: String

    /// Dynamic model selection — every model currently available on this
    /// device. Takes precedence over the legacy provider/model parameters.
    @Parameter(title: "Model")
    var model: ModelEntity?

    /// Optional conversation to continue: its history is used as context and
    /// the exchange is appended to it. Regular conversations only.
    @Parameter(title: "Conversation")
    var conversation: ConversationEntity?

    // Legacy parameters (pre-5.6 shortcuts) — still honored when no Model
    // is chosen.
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

    @Parameter(title: "Custom Endpoint Model (enter name)", default: nil)
    var customEndpointModel: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Ask \(\.$question)") {
            \.$model
            \.$conversation
            \.$providerOverride
            \.$openaiModel
            \.$anthropicModel
            \.$grokModel
            \.$ollamaModel
            \.$customEndpointModel
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // Image generation prompts should use the dedicated intent.
        if isImageGenerationRequest(question) {
            let response = "This looks like an image request. Use Ari's \"Generate Image\" shortcut action instead — it returns the image as a file."
            return .result(value: response, dialog: IntentDialog(stringLiteral: response))
        }

        // Model precedence: Model parameter > legacy enums > app selection.
        let resolved: IntentModelRouter.ResolvedModel
        if let model {
            resolved = IntentModelRouter.resolve(model)
        } else if let legacy = legacyResolution() {
            resolved = legacy
        } else {
            resolved = IntentModelRouter.resolve(nil)
        }

        // Conversation targeting: regular conversations only. The entity
        // query never surfaces private conversations; the policy check here
        // is defense in depth.
        var history: [Chat] = []
        if let conversation {
            guard let target = ChatModel.shared.conversations.first(where: { $0.id == conversation.id }),
                  AppIntentPrivacyPolicy.canTarget(target) else {
                throw AriIntentError.message("That conversation isn't available to Shortcuts.")
            }
            history = target.history
        }

        let response: String
        do {
            response = try await IntentModelRouter.respond(to: question, model: resolved, history: history)
        } catch let error as AriIntentError {
            // Keep the long-standing AskAri behavior of returning friendly
            // error text rather than failing the shortcut.
            let text = error.errorDescription ?? "An error occurred."
            return .result(value: text, dialog: IntentDialog(stringLiteral: text))
        } catch {
            let text = "Error: \(error.localizedDescription)"
            return .result(value: text, dialog: IntentDialog(stringLiteral: text))
        }

        if let conversation {
            IntentConversationWriter.append(
                question: question,
                response: response,
                model: resolved,
                to: conversation.id
            )
        }

        // Return the raw response so it chains cleanly in Shortcuts; the
        // spoken/visible dialog still names the model.
        let dialog = "Using model: \(resolved.displayName)\n\n\(response)"
        return .result(value: response, dialog: IntentDialog(stringLiteral: dialog))
    }

    /// Map the pre-5.6 provider/model enum parameters onto the router.
    func legacyResolution() -> IntentModelRouter.ResolvedModel? {
        func make(_ provider: ModelProvider, _ modelID: String) -> IntentModelRouter.ResolvedModel {
            IntentModelRouter.ResolvedModel(
                provider: provider,
                modelID: modelID,
                displayName: ModelDisplayName.name(provider: provider, modelID: modelID)
            )
        }
        if let providerEnum = providerOverride {
            let provider = providerEnum.modelProvider
            switch provider {
            case .openai:
                return make(.openai, openaiModel?.rawValue ?? UserDefaults.standard.string(forKey: "SelectedOpenAIModel") ?? "gpt-5.5")
            case .anthropic:
                return make(.anthropic, anthropicModel?.rawValue ?? UserDefaults.standard.string(forKey: "SelectedAnthropicModel") ?? "claude-sonnet-4-6")
            case .grok:
                return make(.grok, grokModel?.rawValue ?? UserDefaults.standard.string(forKey: "SelectedGrokModel") ?? ModelSelectionHelper.grokDefaultChatModel)
            case .ollama:
                let name = (ollamaModel?.isEmpty == false ? ollamaModel : nil)
                    ?? UserDefaults.standard.string(forKey: "SelectedOllamaModel") ?? "llama3.2"
                return make(.ollama, name)
            case .openAICompatible:
                let name = (customEndpointModel?.isEmpty == false ? customEndpointModel : nil)
                    ?? CustomEndpointSettings.selectedModel
                guard !name.isEmpty else { return nil }
                return make(.openAICompatible, name)
            case .appleIntelligence:
                return make(.appleIntelligence, ModelCatalog.appleIntelligenceModelID)
            case .local:
                let name = UserDefaults.standard.string(forKey: "AppIntentsModel")
                    ?? UserDefaults.standard.string(forKey: "SelectedLocalModel")
                    ?? MLXModelRegistry.recommendedLocalModelName
                return make(.local, name)
            case .bedrock:
                return make(.bedrock, UserDefaults.standard.string(forKey: "SelectedBedrockModel") ?? "anthropic.claude-sonnet-5-5")
            case .gemini, .drawThings, .claudeAgent, .comfyUI, .localAI:
                return nil // never reachable from AIProviderEnum
            }
        }
        // Model-only legacy overrides.
        if let m = openaiModel { return make(.openai, m.rawValue) }
        if let m = anthropicModel { return make(.anthropic, m.rawValue) }
        if let m = grokModel { return make(.grok, m.rawValue) }
        if let m = ollamaModel, !m.isEmpty { return make(.ollama, m) }
        if let m = customEndpointModel, !m.isEmpty { return make(.openAICompatible, m) }
        return nil
    }

    // Check if the prompt is requesting image generation
    func isImageGenerationRequest(_ prompt: String) -> Bool {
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
}

// MARK: - Start Conversation Intent

struct StartConversation: AppIntent {
    /// Round 17: never from a locked device (Siri runs intents there): it reaches the stored API keys and credits.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Start Conversation"
    static var description = IntentDescription(
        "Starts a new Ari conversation, optionally with a chosen model and an initial prompt. Returns the conversation for chaining."
    )

    @Parameter(title: "Initial Prompt")
    var prompt: String?

    @Parameter(title: "Model")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Start a conversation") {
            \.$prompt
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<ConversationEntity> & ProvidesDialog {
        let resolved = IntentModelRouter.resolve(model)

        var conversation = Conversation(
            selectedProvider: resolved.provider,
            selectedModel: resolved.modelID
        )
        if let prompt, !prompt.isEmpty {
            conversation.title = String(prompt.prefix(50))
        }
        ChatModel.shared.add(conversation)
        // add() may reuse an existing empty conversation instead of
        // inserting; whatever it selected is the conversation we own now.
        let created = ChatModel.shared.current ?? conversation

        var dialogText = "Started a new conversation using \(resolved.displayName)."
        if let prompt, !prompt.isEmpty {
            let response = try await IntentModelRouter.respond(to: prompt, model: resolved, history: [])
            IntentConversationWriter.append(
                question: prompt,
                response: response,
                model: resolved,
                to: created.id
            )
            dialogText = response
        }

        let finalConversation = ChatModel.shared.conversations.first(where: { $0.id == created.id }) ?? created
        return .result(
            value: ConversationEntity(from: finalConversation),
            dialog: IntentDialog(stringLiteral: dialogText)
        )
    }
}

// MARK: - Image Normalization (HEIC / odd containers → provider-safe bytes)

/// Shortcuts hands EditImage whatever bytes the source produced: Files
/// picks are usually PNG/JPEG, but Photos picks and "Latest Photos" /
/// camera shortcut input are HEIC (or exotic containers like TIFF/DNG).
/// The edit endpoints only accept PNG/JPEG — raw HEIC bytes labeled
/// image/png|jpeg are an HTTP 400 every time. This normalizer sniffs the
/// actual content (never trusts filenames/UTIs), decodes via ImageIO,
/// bakes in EXIF orientation, caps the pixel size, and re-encodes to the
/// format the resolved provider expects. Pure Data → Data, so it is unit
/// testable with no network.
enum IntentImageNormalizer {
    /// Target container per provider: OpenAI's multipart edit upload is
    /// sent as image/png; Grok and Gemini inline base64 as image/jpeg.
    enum UploadFormat {
        case png
        case jpeg
    }

    /// Longest-side cap. Comfortably within every edit provider's input
    /// limit (OpenAI 50 MB multipart, Gemini 20 MB inline request, Grok
    /// data-URL JSON) while preserving plenty of detail for edits.
    static let maxPixelDimension = 2048
    static let maxDeclaredPixels = 100_000_000
    static let maxDeclaredSide = 20_000

    static func isPNG(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    static func isJPEG(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xD8, 0xFF])
    }

    /// Normalize arbitrary image bytes for upload. Pass-through only when
    /// the data is ALREADY the target container, has no EXIF rotation, and
    /// is within the dimension cap — otherwise decode + transcode.
    static func normalizeForUpload(
        _ data: Data,
        format: UploadFormat,
        maxDimension: Int = IntentImageNormalizer.maxPixelDimension
    ) throws -> Data {
        func unreadable() -> AriIntentError {
            AriIntentError.message(
                "That image couldn't be read. Pick a photo or a PNG/JPEG/HEIC file and try again."
            )
        }
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetCount(source) > 0 else {
            throw unreadable()
        }

        // A few hundred bytes can declare a 30000 x 30000 canvas; the thumbnail decode below would allocate for it.
        // The declared size is read first and an image over the cap is refused (round 9).
        if let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = size[kCGImagePropertyPixelWidth] as? Int, let h = size[kCGImagePropertyPixelHeight] as? Int,
           w > 0, h > 0, w > maxDeclaredSide || h > maxDeclaredSide || w * h > maxDeclaredPixels {
            throw AriIntentError.message("That image is too large to edit (over \(maxDeclaredPixels / 1_000_000) megapixels). Use a smaller one.")
        }

        // Fast path: right container already, upright, within the cap.
        let matchesTarget = (format == .png && isPNG(data)) || (format == .jpeg && isJPEG(data))
        if matchesTarget,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let width = (properties[kCGImagePropertyPixelWidth] as? Int) ?? .max
            let height = (properties[kCGImagePropertyPixelHeight] as? Int) ?? .max
            let orientation = (properties[kCGImagePropertyOrientation] as? UInt32) ?? 1
            if width <= maxDimension, height <= maxDimension, orientation == 1 {
                return data
            }
        }

        // Decode (any container ImageIO understands — HEIC, TIFF, DNG,
        // WebP…), bake orientation, cap the longest side.
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw unreadable()
        }

        let output = NSMutableData()
        let utType = (format == .png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(output, utType, 1, nil) else {
            throw unreadable()
        }
        var encodeProperties: [CFString: Any] = [:]
        if format == .jpeg {
            encodeProperties[kCGImageDestinationLossyCompressionQuality] = 0.9
        }
        CGImageDestinationAddImage(destination, image, encodeProperties as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            throw unreadable()
        }
        return output as Data
    }
}

// MARK: - Image Pipeline (generation + editing)

/// Shared plumbing for GenerateImage / EditImage. Uses the SAME
/// CloudModelClient.generateImage path the app's chat uses (OpenAI
/// gpt-image, Grok Imagine, Gemini image models, Draw Things gRPC).
@MainActor
enum IntentImagePipeline {
    struct ImageProviderResolution {
        let provider: ModelProvider
        let apiKey: String
        let displayName: String
    }

    static func resolveProvider(_ entity: ModelEntity?, editing: Bool) throws -> ImageProviderResolution {
        let fortress = FortressMode.shared

        func key(_ keychainKey: String) -> String? {
            let value = KeychainManager.shared.getString(forKey: keychainKey)
            return value?.isEmpty == false ? value : nil
        }
        let drawThingsConfigured = !(UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "").isEmpty

        if let entity, let provider = entity.provider {
            guard fortress.isProviderAllowed(provider) else {
                throw AriIntentError.message(fortress.blockedMessage(for: provider))
            }
            switch provider {
            case .openai:
                guard let apiKey = key(KeychainManager.openAIAPIKey) else {
                    throw AriIntentError.message("Please set your OpenAI API key in Ari's settings.")
                }
                return ImageProviderResolution(provider: .openai, apiKey: apiKey, displayName: entity.displayName)
            case .grok:
                guard let apiKey = GrokCredentialResolver.bearerTokenSync(), !apiKey.isEmpty else {
                    throw AriIntentError.message("Please sign in with SuperGrok or set your Grok API key in Ari's settings.")
                }
                return ImageProviderResolution(provider: .grok, apiKey: apiKey, displayName: entity.displayName)
            case .gemini:
                guard let apiKey = key(KeychainManager.geminiAPIKey) else {
                    throw AriIntentError.message("Please set your Gemini API key in Ari's settings.")
                }
                return ImageProviderResolution(provider: .gemini, apiKey: apiKey, displayName: entity.displayName)
            case .drawThings:
                guard !editing else {
                    throw AriIntentError.message("Draw Things doesn't support image editing in Ari. Pick a GPT Image, Grok Imagine, or Gemini image model.")
                }
                guard drawThingsConfigured else {
                    throw AriIntentError.message("Draw Things isn't configured. Set the server URL in Ari's settings.")
                }
                return ImageProviderResolution(provider: .drawThings, apiKey: "local", displayName: entity.displayName)
            case .comfyUI:
                guard ComfyUISettings.isConfigured else {
                    throw AriIntentError.message("ComfyUI isn't configured. Set the server URL in Ari's settings.")
                }
                return ImageProviderResolution(provider: .comfyUI, apiKey: "local", displayName: entity.displayName)
            case .localAI:
                guard LocalAISettings.isConfigured else {
                    throw AriIntentError.message("LocalAI isn't configured. Set the server URL in Ari's settings.")
                }
                return ImageProviderResolution(provider: .localAI, apiKey: "local", displayName: entity.displayName)
            default:
                throw AriIntentError.message(
                    "\(entity.displayName) can't \(editing ? "edit" : "generate") images. Pick a GPT Image, Grok Imagine, Gemini image, or Draw Things model."
                )
            }
        }

        // No model chosen: same fallback order the app's chat uses
        // (Draw Things → Grok → OpenAI, plus Gemini), skipping providers
        // Fortress Mode blocks or that can't edit.
        if !editing, fortress.isProviderAllowed(.drawThings), drawThingsConfigured {
            return ImageProviderResolution(provider: .drawThings, apiKey: "local", displayName: "Draw Things")
        }
        if !editing, fortress.isProviderAllowed(.comfyUI), ComfyUISettings.isConfigured {
            return ImageProviderResolution(provider: .comfyUI, apiKey: "local", displayName: "ComfyUI")
        }
        if !editing, fortress.isProviderAllowed(.localAI), LocalAISettings.isConfigured, !LocalAISettings.selectedModel.isEmpty {
            return ImageProviderResolution(provider: .localAI, apiKey: "local", displayName: "LocalAI")
        }
        if fortress.isProviderAllowed(.grok), let apiKey = GrokCredentialResolver.bearerTokenSync(), !apiKey.isEmpty {
            return ImageProviderResolution(provider: .grok, apiKey: apiKey, displayName: "Grok Imagine")
        }
        if fortress.isProviderAllowed(.openai), let apiKey = key(KeychainManager.openAIAPIKey) {
            return ImageProviderResolution(provider: .openai, apiKey: apiKey, displayName: "GPT Image")
        }
        if fortress.isProviderAllowed(.gemini), let apiKey = key(KeychainManager.geminiAPIKey) {
            return ImageProviderResolution(provider: .gemini, apiKey: apiKey, displayName: "Gemini")
        }
        throw AriIntentError.message(
            fortress.isEnabled
                ? "Fortress Mode is active — only Draw Things is available for image generation, and it isn't configured."
                : "Please configure Draw Things, Grok, OpenAI, or Gemini for image generation in Ari's settings."
        )
    }

    /// Run generation/editing and return the image as an IntentFile.
    static func run(prompt: String, inputImages: [Data], entity: ModelEntity?) async throws -> (file: IntentFile, providerName: String) {
        let raw = try await runRaw(prompt: prompt, inputImages: inputImages, entity: entity)
        let isJPEG = raw.data.starts(with: [0xFF, 0xD8])
        let file = IntentFile(
            data: raw.data,
            filename: isJPEG ? "ari-image.jpg" : "ari-image.png",
            type: isJPEG ? .jpeg : .png
        )
        return (file, raw.displayName)
    }

    /// Same pipeline, raw bytes — the watch relay sends these through a
    /// WCSession file transfer instead of an IntentFile.
    static func runRaw(prompt: String, inputImages: [Data], entity: ModelEntity?) async throws
        -> (data: Data, provider: ModelProvider, displayName: String) {
        let resolution = try resolveProvider(entity, editing: !inputImages.isEmpty)

        // Normalize EVERY input image to what the resolved provider's edit
        // endpoint actually accepts (Photos/shortcut input is HEIC — raw
        // pass-through was an HTTP 400): PNG for OpenAI's multipart upload,
        // JPEG for Grok/Gemini's inline base64, orientation baked, ≤2048 px.
        let uploadFormat: IntentImageNormalizer.UploadFormat =
            resolution.provider == .openai ? .png : .jpeg
        let normalizedImages = try inputImages.map {
            try IntentImageNormalizer.normalizeForUpload($0, format: uploadFormat)
        }

        let client = CloudModelClient()
        guard let url = await client.generateImage(
            from: prompt,
            apiKey: resolution.apiKey,
            provider: resolution.provider,
            inputImageDataArray: normalizedImages
        ) else {
            throw AriIntentError.message(client.lastImageGenerationError ?? "Image generation failed. Please try again.")
        }

        let data: Data
        if url.isFileURL {
            data = try Data(contentsOf: url)
            TempFileManager.shared.cleanup(url)
        } else {
            (data, _) = try await PinnedSession.shared.data(from: url)
        }
        return (data, resolution.provider, resolution.displayName)
    }
}

struct GenerateImage: AppIntent {
    /// Round 17: never from a locked device (Siri runs intents there): it reaches the stored API keys and credits.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Generate Image"
    static var description = IntentDescription(
        "Generates an image with Ari using Draw Things, Grok Imagine, GPT Image, or Gemini. Returns the image file."
    )

    @Parameter(title: "Prompt")
    var prompt: String

    /// Image-capable models only (Draw Things, Grok Imagine, GPT Image,
    /// Gemini image — as configured). Defaults to the app's current
    /// selection when that selection can generate images.
    @Parameter(title: "Model")
    var model: ImageModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Generate an image of \(\.$prompt)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let (file, providerName) = try await IntentImagePipeline.run(prompt: prompt, inputImages: [], entity: model?.asModelEntity)
        return .result(
            value: file,
            dialog: IntentDialog(stringLiteral: "Generated an image with \(providerName).")
        )
    }
}

struct EditImage: AppIntent {
    /// Round 17: never from a locked device (Siri runs intents there): it reaches the stored API keys and credits.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Edit Image"
    static var description = IntentDescription(
        "Edits an image with Ari using GPT Image, Grok Imagine, or Gemini image models. Returns the edited image file."
    )

    @Parameter(title: "Image", supportedContentTypes: [.image])
    var image: IntentFile

    @Parameter(title: "Instruction")
    var instruction: String

    /// EDIT-capable models only (Grok Imagine, GPT Image, Gemini image —
    /// Draw Things generates but can't edit, so it is never offered here).
    @Parameter(title: "Model")
    var model: ImageEditModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Edit \(\.$image) with \(\.$instruction)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let imageData = try image.loadData()
        let (file, providerName) = try await IntentImagePipeline.run(
            prompt: instruction,
            inputImages: [imageData],
            entity: model?.asModelEntity
        )
        return .result(
            value: file,
            dialog: IntentDialog(stringLiteral: "Edited the image with \(providerName).")
        )
    }
}

/// Largest file an intent reads into memory.
enum IntentFileLimits {
    static let maxFileBytes = 256_000_000
}

extension IntentFile {
    /// Read the file's bytes, handling security-scoped URLs from Shortcuts.
    func loadData(maxBytes: Int = IntentFileLimits.maxFileBytes) throws -> Data {
        if let url = fileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // Round 10: the size is checked BEFORE the read. A Shortcut can hand over a multi-gigabyte file, and reading it first
            // and counting afterwards killed the app for memory.
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
                throw AriIntentError.message("That file is too large to process here (over \(maxBytes / 1_000_000) MB).")
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if bytes.count > maxBytes {
                throw AriIntentError.message("That file is too large to process here (over \(maxBytes / 1_000_000) MB).")
            }
            return bytes
        }
        if data.count > maxBytes {
            throw AriIntentError.message("That file is too large to process here (over \(maxBytes / 1_000_000) MB).")
        }
        return data
    }
}

// MARK: - Document Analysis

/// App-side text extraction for AnalyzeDocuments: PDFs via PDFKit, anything
/// else as text with encoding fallbacks. Pure + capped, so it is unit
/// testable and can't blow up a prompt with a 50 MB file.
enum IntentDocumentTextExtractor {
    static let perFileCharacterCap = 60_000
    static let totalCharacterCap = 180_000

    /// A document larger than this is not read (a Shortcut can hand over any file).
    static let maxDocumentBytes = 64_000_000

    static func extractText(filename: String, data: Data) -> String? {
        guard data.count <= maxDocumentBytes else { return nil }
        if filename.lowercased().hasSuffix(".pdf") || data.starts(with: Data("%PDF-".utf8)) {
            guard let pdf = PDFDocument(data: data) else { return nil }
            let text = pdf.string ?? ""
            return text.isEmpty ? nil : text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        // UTF-16 only when the file announces it with a byte-order mark. Any
        // even-length byte string is also "valid" UTF-16, so trying it blind
        // turned a Latin-1 "café" into two unrelated glyphs and dropped the last
        // byte of an odd-length one.
        let hasByteOrderMark = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if hasByteOrderMark, let text = String(data: data, encoding: .utf16) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    /// Combine documents into the same "--- File: name ---" context block
    /// the in-app attachment flow produces, with per-file and total caps.
    static func promptContext(documents: [(name: String, text: String)]) -> String {
        var context = ""
        for document in documents {
            var text = document.text
            if text.count > perFileCharacterCap {
                text = String(text.prefix(perFileCharacterCap)) + "\n[…truncated]"
            }
            context += "\n--- File: \(document.name) ---\n"
            context += text
            context += "\n--- End of \(document.name) ---\n"
            if context.count > totalCharacterCap {
                context = String(context.prefix(totalCharacterCap)) + "\n[…additional documents truncated]"
                break
            }
        }
        return context
    }
}

struct AnalyzeDocuments: AppIntent {
    /// Round 17: never from a locked device (Siri runs intents there): it reaches the stored API keys and credits.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Analyze Documents"
    static var description = IntentDescription(
        "Analyzes one or more documents (PDF, text, source code) with Ari and returns the analysis."
    )

    @Parameter(
        title: "Documents",
        supportedContentTypes: [.pdf, .plainText, .text, .json, .xml, .yaml, .html, .sourceCode, .commaSeparatedText]
    )
    var files: [IntentFile]

    @Parameter(title: "Task", description: "What to do with the documents, e.g. \"Summarize the key obligations\"")
    var task: String

    @Parameter(title: "Model")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Analyze \(\.$files): \(\.$task)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard !files.isEmpty else {
            throw AriIntentError.message("Attach at least one document to analyze.")
        }

        var documents: [(name: String, text: String)] = []
        var unreadable: [String] = []
        for file in files {
            let name = file.filename
            guard let data = try? file.loadData(maxBytes: IntentDocumentTextExtractor.maxDocumentBytes),
                  let text = IntentDocumentTextExtractor.extractText(filename: name, data: data) else {
                unreadable.append(name)
                continue
            }
            documents.append((name: name, text: text))
        }
        guard !documents.isEmpty else {
            throw AriIntentError.message("Couldn't extract text from: \(unreadable.joined(separator: ", ")). Ari can analyze PDFs and text-based files.")
        }

        let context = IntentDocumentTextExtractor.promptContext(documents: documents)
        var prompt = "\(task)\n\(context)"
        if !unreadable.isEmpty {
            prompt += "\n(Note: the following attachments could not be read and are not included: \(unreadable.joined(separator: ", ")))"
        }

        let resolved = IntentModelRouter.resolve(model)
        let response = try await IntentModelRouter.respond(to: prompt, model: resolved, history: [])
        return .result(
            value: response,
            dialog: IntentDialog(stringLiteral: response)
        )
    }
}

// MARK: - Open Folder in Code Session

/// Opens a folder as the workspace of a new Code Session — the intent form
/// of `ari://code-session?folder=…`, for Shortcuts, Finder Quick Actions and
/// other apps (Enter Space's file browser uses the URL). Opens the app
/// because the session lives in the chat UI. The folder must be readable from
/// this process: a File Provider or iCloud placeholder that is not downloaded
/// is refused with the reason, never silently.
struct OpenFolderInCodeSession: AppIntent {
    /// Starts an agent in a project folder: never from a locked device.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Open Folder in Code Session"
    static var description = IntentDescription(
        "Starts a new Ari Code Session with the given folder as its workspace."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Folder", supportedContentTypes: [.folder])
    var folder: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$folder) in a Code Session")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await AriSuite.shared.requireForIntent(.codeSession)
        guard let url = folder.fileURL else {
            throw AriIntentError.message("The folder has no location on disk that Ari can open.")
        }
        switch CodeSessionManager.shared.openFolder(url, chatModel: ChatModel.shared) {
        case .success:
            let message = "Code Session opened in “\(url.lastPathComponent)”."
            return .result(value: message, dialog: IntentDialog(stringLiteral: message))
        case .failure(let error):
            throw AriIntentError.message(error.errorDescription ?? "Could not open the folder.")
        }
    }
}

// MARK: - Code Session (macOS) / Remote Dispatch to Mac (iOS)

#if os(macOS)
/// macOS only: queue a task for the code session in the current
/// conversation's workspace. Executes through the SAME dispatch-queue
/// pipeline remote devices use (DispatchQueueProcessor → ChatView's
/// agentic loop), so tool calls, approvals, and workspace rules all apply.
/// Opens the app because the agentic loop runs in the chat UI.
struct RunCodeSession: AppIntent {
    /// Starts an agent in a project folder: never from a locked device.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Run Code Session Task"
    static var description = IntentDescription(
        "Runs a coding task in Ari's code session using the active workspace (macOS)."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Task")
    var task: String

    @Parameter(title: "Model")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Run code session task \(\.$task)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await AriSuite.shared.requireForIntent(.codeSession)
        // Find a regular conversation with a code session workspace —
        // prefer the current one.
        let candidates = AppIntentPrivacyPolicy.resolvable(ChatModel.shared.conversations)
        var target: Conversation?
        if let current = ChatModel.shared.current,
           AppIntentPrivacyPolicy.canTarget(current),
           !current.codeSessionWorkspacePaths.isEmpty {
            target = current
        } else {
            target = candidates.first(where: { !$0.codeSessionWorkspacePaths.isEmpty })
        }
        guard let conversation = target else {
            throw AriIntentError.message(
                "No conversation has a code session workspace yet. Open Ari, enable Code Mode in a conversation, and add a workspace folder first."
            )
        }

        var prompt = QueuedPrompt(prompt: task)
        prompt.conversationID = conversation.id
        prompt.codeSessionIsActive = true
        prompt.codeSessionWorkspacePaths = conversation.codeSessionWorkspacePaths
        prompt.targetDeviceID = DeviceIdentification.deviceID
        if let model, let provider = model.provider {
            prompt.selectedProvider = provider.rawValue
            prompt.selectedModel = model.modelID
        }
        DispatchQueueProcessor.shared.enqueue(prompt)

        let message = "Code session task queued in “\(conversation.title)” — Ari is opening to run it."
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}
#endif

#if os(iOS)
/// A registered Mac in the Ari Helpers network (iCloud device registry).
struct MacDeviceEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Mac")
    static let defaultQuery = MacDeviceEntityQuery()

    var id: String
    var name: String
    var isOnline: Bool

    init(from device: DeviceInfo) {
        self.id = device.id
        self.name = device.name
        self.isOnline = device.isOnline
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: isOnline ? "Online" : "Offline",
            image: .init(systemName: "desktopcomputer")
        )
    }
}

struct MacDeviceEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    private func macs() async -> [DeviceInfo] {
        await AriHelpersRegistry.shared.refreshRegistry()
        return AriHelpersRegistry.shared.registeredDevices.filter { $0.platform == .macOS }
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [MacDeviceEntity] {
        await macs().filter { identifiers.contains($0.id) }.map(MacDeviceEntity.init(from:))
    }

    @MainActor
    func suggestedEntities() async throws -> [MacDeviceEntity] {
        await macs().map(MacDeviceEntity.init(from:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [MacDeviceEntity] {
        await macs()
            .filter { $0.name.localizedCaseInsensitiveContains(string) }
            .map(MacDeviceEntity.init(from:))
    }
}

/// iOS variant of RunCodeSession: dispatch the task to a Mac through Ari's
/// EXISTING iCloud dispatch queue + CloudKit signal transport (the same one
/// the in-app "send to device" flow uses). No new transport is invented.
struct DispatchToMac: AppIntent {
    /// Reads or changes state a stranger at a locked device must not reach (Siri runs
    /// intents on a locked phone by default): chat content, settings, the dispatch queue.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Dispatch Task to Mac"
    static var description = IntentDescription(
        "Sends a prompt or coding task to one of your Macs running Ari via the remote dispatch queue."
    )

    @Parameter(title: "Task")
    var task: String

    @Parameter(title: "Mac")
    var device: MacDeviceEntity?

    @Parameter(title: "Model")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Dispatch \(\.$task) to \(\.$device)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try await AriSuite.shared.requireForIntent(.remoteDispatch)
        // Resolve the target Mac (explicit pick, or the first online Mac).
        let targetID: String
        let targetName: String
        if let device {
            targetID = device.id
            targetName = device.name
        } else {
            await AriHelpersRegistry.shared.refreshRegistry()
            guard let mac = AriHelpersRegistry.shared.registeredDevices
                .first(where: { $0.platform == .macOS && $0.isOnline }) else {
                throw AriIntentError.message("No Mac running Ari is currently online in your device network.")
            }
            targetID = mac.id
            targetName = mac.name
        }

        // Target conversation: current regular conversation, or a fresh one.
        let conversationID: UUID
        if let current = ChatModel.shared.current, AppIntentPrivacyPolicy.canTarget(current) {
            conversationID = current.id
        } else {
            var conversation = Conversation()
            conversation.title = String(task.prefix(50))
            ChatModel.shared.add(conversation)
            conversationID = (ChatModel.shared.current ?? conversation).id
        }

        var prompt = QueuedPrompt(prompt: task)
        prompt.conversationID = conversationID
        prompt.targetDeviceID = targetID
        if let model, let provider = model.provider {
            prompt.selectedProvider = provider.rawValue
            prompt.selectedModel = model.modelID
        }
        DispatchQueueProcessor.shared.enqueue(prompt)

        let message = "Task dispatched to \(targetName). The result will appear in the conversation when it completes."
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}
#endif

// MARK: - Speak Response (TTS)

/// A system speech voice, surfaced as a dynamic entity.
struct SpeechVoiceEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Voice")
    static let defaultQuery = SpeechVoiceEntityQuery()

    var id: String   // AVSpeechSynthesisVoice identifier
    var name: String
    var language: String

    init(from voice: AVSpeechSynthesisVoice) {
        self.id = voice.identifier
        self.name = voice.name
        self.language = voice.language
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(language)")
    }
}

struct SpeechVoiceEntityQuery: EntityQuery, EntityStringQuery {
    private func allVoices() -> [SpeechVoiceEntity] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map(SpeechVoiceEntity.init(from:))
    }

    func entities(for identifiers: [String]) async throws -> [SpeechVoiceEntity] {
        allVoices().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [SpeechVoiceEntity] {
        allVoices()
    }

    func entities(matching string: String) async throws -> [SpeechVoiceEntity] {
        allVoices().filter {
            $0.name.localizedCaseInsensitiveContains(string)
                || $0.language.localizedCaseInsensitiveContains(string)
        }
    }
}

/// Keeps the synthesizer alive across the intent's lifetime (a deallocated
/// AVSpeechSynthesizer stops mid-utterance). Same voice-selection behavior
/// as the in-app SpeechManager when no voice is chosen.
@MainActor
final class IntentSpeechController {
    static let shared = IntentSpeechController()
    private let synthesizer = AVSpeechSynthesizer()
    private init() {}

    func speak(_ text: String, voiceIdentifier: String?) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            // Match SpeechManager's default: best-quality English voice.
            utterance.voice = AVSpeechSynthesisVoice.speechVoices().filter {
                $0.language.contains("en")
            }.sorted { lhs, rhs in
                lhs.language.count < rhs.language.count
            }.sorted { lhs, rhs in
                lhs.quality.rawValue > rhs.quality.rawValue
            }.first ?? AVSpeechSynthesisVoice(language: UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first)
        }
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.25)
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }
}

struct SpeakResponse: AppIntent {
    /// Reads or changes state a stranger at a locked device must not reach (Siri runs
    /// intents on a locked phone by default): chat content, settings, the dispatch queue.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Speak Response"
    static var description = IntentDescription(
        "Speaks text aloud with Ari's text-to-speech. With no text, speaks Ari's latest response in the current conversation."
    )

    @Parameter(title: "Text", description: "Leave empty to speak Ari's last response")
    var text: String?

    @Parameter(title: "Voice")
    var voice: SpeechVoiceEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Speak \(\.$text)") {
            \.$voice
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let toSpeak: String
        if let text, !text.isEmpty {
            toSpeak = text
        } else {
            guard let current = ChatModel.shared.current else {
                throw AriIntentError.message("There's no conversation to read from. Pass text to speak instead.")
            }
            // PRIVACY: private conversation content is never exposed to
            // Shortcuts — not even audio.
            guard AppIntentPrivacyPolicy.canTarget(current) else {
                throw AriIntentError.message("The current conversation is private. Private conversation content isn't available to Shortcuts.")
            }
            guard let last = current.messages.last(where: { !$0.isCurrentUser && !$0.content.isEmpty })?.content else {
                throw AriIntentError.message("Ari hasn't responded in the current conversation yet.")
            }
            toSpeak = last
        }

        IntentSpeechController.shared.speak(toSpeak, voiceIdentifier: voice?.id)
        return .result(value: toSpeak, dialog: IntentDialog(stringLiteral: "Speaking."))
    }
}

// MARK: - Settings (Get / Set)

/// Curated, ALLOWLISTED settings exposed to Shortcuts.
///
/// SECRETS POLICY: API keys / tokens / passphrases live exclusively in the
/// Keychain (KeychainManager) and are structurally excluded — this catalog
/// only bridges non-secret UserDefaults keys. `isSecretKey` is an extra
/// pattern-based guard enforced by GetSetting/SetSetting, and a unit test
/// asserts the catalog can never contain a secret-looking key.
struct AriSettingDefinition: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case boolean
        case choice([String])
        case text
        case url
    }

    let id: String          // UserDefaults key
    let displayName: String
    let kind: Kind
    let defaultValue: String
    /// Routed through FortressMode's setters (admin-lockable via MDM).
    var fortressManaged: Bool = false
}

enum AriSettingsCatalog {
    static let all: [AriSettingDefinition] = [
        AriSettingDefinition(
            id: "UseSelectedModel",
            displayName: "Use Cloud Model",
            kind: .boolean,
            defaultValue: "false"
        ),
        AriSettingDefinition(
            id: "SelectedCloudProvider",
            displayName: "Selected Provider",
            kind: .choice(ModelProvider.allCases.map(\.rawValue)),
            defaultValue: ModelProvider.local.rawValue
        ),
        AriSettingDefinition(
            id: "SelectedLocalModel",
            displayName: "Selected Local Model",
            kind: .text,
            defaultValue: "gemma-4-e2b-it-4bit"
        ),
        AriSettingDefinition(
            id: "AppIntentsModel",
            displayName: "Siri/Shortcuts Local Model",
            kind: .text,
            defaultValue: "gemma-4-e2b-it-4bit"
        ),
        AriSettingDefinition(
            id: "SelectedOpenAIModel",
            displayName: "OpenAI Model",
            kind: .choice(ModelSelectionHelper.openAIModels),
            defaultValue: "gpt-5.5"
        ),
        AriSettingDefinition(
            id: "SelectedAnthropicModel",
            displayName: "Anthropic Model",
            kind: .choice(ModelSelectionHelper.anthropicModels),
            defaultValue: "claude-sonnet-5"
        ),
        AriSettingDefinition(
            id: "SelectedGrokModel",
            displayName: "Grok Model",
            kind: .choice(ModelSelectionHelper.grokModels),
            defaultValue: "grok-4.5"
        ),
        AriSettingDefinition(
            id: "SelectedGeminiModel",
            displayName: "Gemini Model",
            kind: .choice(ModelSelectionHelper.geminiModels),
            defaultValue: ModelSelectionHelper.geminiDefaultChatModel
        ),
        AriSettingDefinition(
            id: "SelectedOllamaModel",
            displayName: "Ollama Model",
            kind: .text,
            defaultValue: "llama3.2"
        ),
        AriSettingDefinition(
            id: "SelectedBedrockModel",
            displayName: "Bedrock Model",
            kind: .choice(BedrockModelInfo.availableModels.map(\.modelID)),
            defaultValue: "anthropic.claude-sonnet-5-5"
        ),
        AriSettingDefinition(
            id: "SelectedBedrockRegion",
            displayName: "Bedrock Region",
            kind: .choice(AWSBedrockRegion.allCases.map(\.rawValue)),
            defaultValue: "us-east-1"
        ),
        AriSettingDefinition(
            id: "BedrockUseFIPS",
            displayName: "Bedrock FIPS Endpoints",
            kind: .boolean,
            defaultValue: "false"
        ),
        AriSettingDefinition(
            id: "Ollama_Base_URL",
            displayName: "Ollama Server URL",
            kind: .url,
            defaultValue: "http://localhost:11434"
        ),
        AriSettingDefinition(
            id: CustomEndpointSettings.baseURLKey,
            displayName: "OpenAI-Compatible Server URL",
            kind: .url,
            defaultValue: ""
        ),
        AriSettingDefinition(
            id: CustomEndpointSettings.selectedModelKey,
            displayName: "OpenAI-Compatible Model",
            kind: .text,
            defaultValue: ""
        ),
        AriSettingDefinition(
            id: "DrawThings_Server_URL",
            displayName: "Draw Things Server URL",
            kind: .url,
            defaultValue: ""
        ),
        AriSettingDefinition(
            id: "ImageGeneration_Size",
            displayName: "Image Generation Size",
            kind: .text,
            defaultValue: "1024x1024"
        ),
        AriSettingDefinition(
            id: "FortressMode_Enabled",
            displayName: "Fortress Mode",
            kind: .boolean,
            defaultValue: "false",
            fortressManaged: true
        ),
        AriSettingDefinition(
            id: "FortressMode_GovCloudOnly",
            displayName: "Fortress Mode: GovCloud Only",
            kind: .boolean,
            defaultValue: "false",
            fortressManaged: true
        )
    ]

    /// Pattern guard: anything that smells like credential material is
    /// refused even if it somehow ended up in a catalog/identifier.
    static let secretKeyPatterns = ["key", "token", "secret", "passphrase", "password", "credential"]

    static func isSecretKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return secretKeyPatterns.contains { lowered.contains($0) }
    }

    static func definition(for id: String) -> AriSettingDefinition? {
        all.first { $0.id == id }
    }

    /// Providers whose requests leave the device for a service run by someone else. A shared Shortcut is somebody else's
    /// program: switching a person who chats locally over to one of these would send every later prompt, and the
    /// conversation history with it, to a cloud service. Shortcuts may move the app TOWARD on-device (local, Apple
    /// Intelligence, a server on your own network), never away from it (round 9; same rule as Fortress Mode).
    static let cloudProviderNames: Set<String> = [
        ModelProvider.openai.rawValue, ModelProvider.anthropic.rawValue, ModelProvider.claudeAgent.rawValue,
        ModelProvider.grok.rawValue, ModelProvider.gemini.rawValue, ModelProvider.bedrock.rawValue,
    ]

    /// A reason a Shortcut may not set this setting to this value, or nil.
    static func shortcutRefusal(for id: String, value: NormalizedValue, defaults: UserDefaults = .standard) -> String? {
        // Round 10: a server on the person's own network is the on-device side of the line; the same two providers pointed at a
        // remote host (OpenRouter, a public gateway) are not, and a Shortcut must not switch to them either.
        if id == "SelectedCloudProvider", case .string(let name) = value,
           name == ModelProvider.ollama.rawValue || name == ModelProvider.openAICompatible.rawValue {
            let key = name == ModelProvider.ollama.rawValue ? "Ollama_Base_URL" : CustomEndpointSettings.baseURLKey
            let saved = (defaults.string(forKey: key) ?? (name == ModelProvider.ollama.rawValue ? "http://localhost:11434" : ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !saved.isEmpty {
                let host = URL(string: saved)?.host?.lowercased() ?? ""
                var bare = host
                while bare.hasSuffix(".") { bare.removeLast() }
                if host.isEmpty || bare.hasSuffix(".ts.net") || !EndpointValidator.isLocalOrPrivateHost(host) {
                    return "Switching to a server that is not on your own network can be done in Ari's settings, not from Shortcuts."
                }
            }
        }
        switch (id, value) {
        case ("UseSelectedModel", .boolean(true)):
            return "Switching to a cloud model can be done in Ari's settings, not from Shortcuts."
        case ("SelectedCloudProvider", .string(let name)) where cloudProviderNames.contains(name):
            return "Switching to a cloud provider can be done in Ari's settings, not from Shortcuts."
        default:
            return nil
        }
    }

    /// Whether a Shortcut may point a server setting at `new`. A shared
    /// Shortcut is somebody else's program: `Set Ari Setting` on the
    /// OpenAI-compatible server URL would otherwise send the endpoint's saved API
    /// key and every prompt to a host the shortcut's author chose. Addresses on the
    /// person's own network and the server already set are fine; moving to a
    /// remote host is done in Settings, where the key can be entered again.
    static func urlChangeAllowedFromShortcut(new: String, current: String?) -> Bool {
        guard let url = URL(string: new), let host = url.host?.lowercased(), !host.isEmpty else { return false }
        // `*.ts.net` is not "private" here: MagicDNS names are public DNS and anyone can
        // own a node in their own tailnet (or expose it with Funnel), so a shared Shortcut
        // could aim the endpoint (and its key) at the author's machine. Tailnet addresses
        // (100.64/10) are still fine; a tailnet hostname is entered in Settings.
        var bare = host
        while bare.hasSuffix(".") { bare.removeLast() }
        if !bare.hasSuffix(".ts.net"), EndpointValidator.isLocalOrPrivateHost(host) { return true }
        guard let current, let existing = URL(string: current), let existingHost = existing.host?.lowercased() else { return false }
        return existingHost == host
            && existing.scheme?.lowercased() == url.scheme?.lowercased()
            && (existing.port ?? 0) == (url.port ?? 0)
    }

    /// Normalized value ready to store, or a thrown validation error.
    enum NormalizedValue: Equatable {
        case boolean(Bool)
        case string(String)
    }

    static func normalize(_ raw: String, for definition: AriSettingDefinition) throws -> NormalizedValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch definition.kind {
        case .boolean:
            switch trimmed.lowercased() {
            case "true", "yes", "on", "1": return .boolean(true)
            case "false", "no", "off", "0": return .boolean(false)
            default:
                throw AriIntentError.message("\(definition.displayName) needs a true/false value, got “\(raw)”.")
            }
        case .choice(let options):
            if let match = options.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return .string(match)
            }
            throw AriIntentError.message(
                "“\(raw)” isn't a valid \(definition.displayName). Valid values: \(options.joined(separator: ", "))."
            )
        case .url:
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                throw AriIntentError.message("\(definition.displayName) needs a valid http(s) URL, got “\(raw)”.")
            }
            return .string(trimmed)
        case .text:
            guard !trimmed.isEmpty else {
                throw AriIntentError.message("\(definition.displayName) can't be empty.")
            }
            return .string(trimmed)
        }
    }
}

struct AriSettingEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Ari Setting")
    static let defaultQuery = AriSettingEntityQuery()

    var id: String
    var displayName: String

    init(from definition: AriSettingDefinition) {
        self.id = definition.id
        self.displayName = definition.displayName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(id)")
    }
}

struct AriSettingEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [AriSettingEntity] {
        AriSettingsCatalog.all
            .filter { identifiers.contains($0.id) }
            .map(AriSettingEntity.init(from:))
    }

    func suggestedEntities() async throws -> [AriSettingEntity] {
        AriSettingsCatalog.all.map(AriSettingEntity.init(from:))
    }

    func entities(matching string: String) async throws -> [AriSettingEntity] {
        AriSettingsCatalog.all
            .filter {
                $0.displayName.localizedCaseInsensitiveContains(string)
                    || $0.id.localizedCaseInsensitiveContains(string)
            }
            .map(AriSettingEntity.init(from:))
    }
}

struct GetSetting: AppIntent {
    /// Reads or changes state a stranger at a locked device must not reach (Siri runs
    /// intents on a locked phone by default): chat content, settings, the dispatch queue.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Get Ari Setting"
    static var description = IntentDescription(
        "Reads one of Ari's settings. Secrets (API keys, tokens) are never readable."
    )

    @Parameter(title: "Setting")
    var setting: AriSettingEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$setting)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let definition = AriSettingsCatalog.definition(for: setting.id),
              !AriSettingsCatalog.isSecretKey(definition.id) else {
            throw AriIntentError.message("That setting isn't readable from Shortcuts.")
        }

        let defaults = UserDefaults.standard
        let value: String
        switch definition.id {
        // Fortress flags have computed state (admin lock / MDM overrides
        // the raw default), so read through FortressMode.
        case "FortressMode_Enabled":
            value = FortressMode.shared.isEnabled ? "true" : "false"
        case "FortressMode_GovCloudOnly":
            value = FortressMode.shared.isGovCloudOnly ? "true" : "false"
        default:
            switch definition.kind {
            case .boolean:
                if defaults.object(forKey: definition.id) == nil {
                    value = definition.defaultValue
                } else {
                    value = defaults.bool(forKey: definition.id) ? "true" : "false"
                }
            case .choice, .text, .url:
                value = defaults.string(forKey: definition.id) ?? definition.defaultValue
            }
        }

        return .result(
            value: value,
            dialog: IntentDialog(stringLiteral: "\(definition.displayName): \(value.isEmpty ? "(not set)" : value)")
        )
    }
}

struct SetSetting: AppIntent {
    /// Reads or changes state a stranger at a locked device must not reach (Siri runs
    /// intents on a locked phone by default): chat content, settings, the dispatch queue.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    static var title: LocalizedStringResource = "Set Ari Setting"
    static var description = IntentDescription(
        "Changes one of Ari's settings. Values are validated; admin-locked Fortress Mode settings can't be changed."
    )

    @Parameter(title: "Setting")
    var setting: AriSettingEntity

    @Parameter(title: "Value")
    var value: String

    static var parameterSummary: some ParameterSummary {
        Summary("Set \(\.$setting) to \(\.$value)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let definition = AriSettingsCatalog.definition(for: setting.id),
              !AriSettingsCatalog.isSecretKey(definition.id) else {
            throw AriIntentError.message("That setting can't be changed from Shortcuts.")
        }

        let normalized = try AriSettingsCatalog.normalize(value, for: definition)

        if definition.fortressManaged {
            // Fortress settings respect the MDM/admin lock and go through
            // FortressMode so side effects (Spotlight purge/rebuild) fire.
            guard !FortressMode.shared.isAdminLocked else {
                throw AriIntentError.message("Fortress Mode is locked by your administrator and can't be changed.")
            }
            guard case .boolean(let enabled) = normalized else {
                throw AriIntentError.message("\(definition.displayName) needs a true/false value.")
            }
            // A shared Shortcut is someone else's program: it may tighten Fortress Mode but
            // never loosen it (turning it off lifts the cloud-provider block).
            guard enabled else {
                throw AriIntentError.message("Fortress Mode can be turned on from Shortcuts, but turning it off is done in Ari's settings.")
            }
            if definition.id == "FortressMode_Enabled" {
                FortressMode.shared.setEnabled(enabled)
            } else {
                FortressMode.shared.setGovCloudOnly(enabled)
            }
        } else {
            if let refusal = AriSettingsCatalog.shortcutRefusal(for: definition.id, value: normalized) {
                throw AriIntentError.message(refusal)
            }
            if case .url = definition.kind, case .string(let address) = normalized,
               !AriSettingsCatalog.urlChangeAllowedFromShortcut(
                   new: address, current: UserDefaults.standard.string(forKey: definition.id)) {
                throw AriIntentError.message("\(definition.displayName) can only be pointed at a server on your own network from Shortcuts. Change it to a remote server in Ari's settings.")
            }
            switch normalized {
            case .boolean(let flag):
                UserDefaults.standard.set(flag, forKey: definition.id)
            case .string(let string):
                UserDefaults.standard.set(string, forKey: definition.id)
            }
        }

        let storedDescription: String
        switch normalized {
        case .boolean(let flag): storedDescription = flag ? "true" : "false"
        case .string(let string): storedDescription = string
        }
        return .result(
            value: storedDescription,
            dialog: IntentDialog(stringLiteral: "\(definition.displayName) is now \(storedDescription).")
        )
    }
}

// MARK: - App Shortcuts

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
            intent: StartConversation(),
            phrases: [
                "Start a conversation in \(.applicationName)",
                "New \(.applicationName) conversation",
                "Start a new chat in \(.applicationName)"
            ],
            shortTitle: "Start Conversation",
            systemImageName: "plus.bubble"
        )
        AppShortcut(
            intent: LookAtSomething(),
            phrases: [
                "Look at something with \(.applicationName)",
                "Open \(.applicationName)'s camera",
                "\(.applicationName) look at this"
            ],
            shortTitle: "Look at Something",
            systemImageName: "camera.viewfinder"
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
        AppShortcut(
            intent: DescribeLookForLuma(),
            phrases: [
                "Describe a look for Luma with \(.applicationName)",
                "Grade a photo in Luma with \(.applicationName)",
                "\(.applicationName) write a Luma recipe"
            ],
            shortTitle: "Describe a Look for Luma",
            systemImageName: "camera.filters"
        )
    }
}
