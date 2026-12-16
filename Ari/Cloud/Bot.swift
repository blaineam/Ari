//
//  Bot.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import SwiftUI
import Combine
#if !SCREENSHOT_BUILD
import MLX
#endif

private extension String {
    func append(toFile path: String) throws {
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            if let data = self.data(using: .utf8) { handle.write(data) }
            handle.closeFile()
        } else {
            try self.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Image Compression Utilities
#if os(iOS)
extension UIImage {
    /// JPEG data with the image's orientation BAKED INTO THE PIXELS.
    ///
    /// `jpegData(compressionQuality:)` encodes the underlying buffer as-is and
    /// records the rotation in an EXIF orientation tag. A photo taken in
    /// portrait is commonly stored as landscape pixels plus "rotate 90°", so any
    /// consumer that ignores EXIF — which includes image-generation backends
    /// like Draw Things doing image-to-image — receives a sideways picture.
    /// Redrawing through a renderer applies the transform for real, so the
    /// bytes we send match what the user saw when they attached it.
    func jpegDataUpright(compressionQuality: CGFloat) -> Data? {
        guard imageOrientation != .up else {
            return jpegData(compressionQuality: compressionQuality)
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let upright = renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
        return upright.jpegData(compressionQuality: compressionQuality)
    }

    func compressedForAPI() -> Data? {
        // Resize to max 2048x2048 while maintaining aspect ratio
        let resized = self.resized(to: CGSize(width: 2048, height: 2048))
        // Compress to JPEG with 0.7 quality
        return resized.jpegData(compressionQuality: 0.7)
    }

    /// Fit within `targetSize` PIXELS, keeping the aspect ratio and never upscaling.
    ///
    /// This used to work in points and render with the default renderer format,
    /// whose scale is the screen's. On a 3x phone every image was therefore
    /// drawn into a canvas three times larger in each direction than asked for:
    /// a 4096 px photo came out 6144 px wide, "compressed for API" into something
    /// bigger than the original, and a small picture was tripled.
    func resized(to targetSize: CGSize) -> UIImage {
        let pixelSize = CGSize(width: size.width * scale, height: size.height * scale)

        let widthRatio  = targetSize.width  / pixelSize.width
        let heightRatio = targetSize.height / pixelSize.height

        // Use the smaller ratio to maintain aspect ratio
        let scaleFactor = min(widthRatio, heightRatio)

        // Don't upscale images
        let finalScale = min(scaleFactor, 1.0)

        let scaledSize = CGSize(width: (pixelSize.width * finalScale).rounded(),
                                height: (pixelSize.height * finalScale).rounded())

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1   // the canvas is measured in pixels
        let renderer = UIGraphicsImageRenderer(size: scaledSize, format: format)
        return renderer.image { _ in
            self.draw(in: CGRect(origin: .zero, size: scaledSize))
        }
    }
}
#else
extension NSImage {
    /// NSImage carries no orientation flag — its representation is already
    /// upright — so this exists purely so call sites can be platform-uniform.
    func jpegDataUpright(compressionQuality: CGFloat) -> Data? {
        guard let tiff = tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .jpeg,
                                     properties: [.compressionFactor: compressionQuality])
    }

    func compressedForAPI() -> Data? {
        // Resize to max 2048x2048 while maintaining aspect ratio
        let resized = self.resized(to: CGSize(width: 2048, height: 2048))

        // Convert to JPEG with 0.7 quality
        guard let tiffData = resized.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData) else { return nil }

        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func resized(to targetSize: CGSize) -> NSImage {
        let size = self.size

        let widthRatio  = targetSize.width  / size.width
        let heightRatio = targetSize.height / size.height

        // Use the smaller ratio to maintain aspect ratio
        let scaleFactor = min(widthRatio, heightRatio)

        // Don't upscale images
        let finalScale = min(scaleFactor, 1.0)

        let scaledSize = CGSize(width: size.width * finalScale, height: size.height * finalScale)

        let resizedImage = NSImage(size: scaledSize)
        resizedImage.lockFocus()

        NSGraphicsContext.current?.imageInterpolation = .high
        self.draw(in: CGRect(origin: .zero, size: scaledSize))

        resizedImage.unlockFocus()
        return resizedImage
    }
}
#endif

class Bot: LLM {
    @Published var error: String? = nil
    @Published var working = false
    var speechMode = false

    // Track the provider and model actually used for the last response
    var lastUsedProvider: ModelProvider = .local
    var lastUsedModel: String = ""

    // Store the actual local model name (e.g., "gemma-3-4b-it-4bit")
    private var localModelName: String = "Local Model"

    /// Returns true if this Bot has a local LLM model loaded (not just a cloud model)
    /// Used for graceful termination handling to avoid Metal cleanup crashes
    var hasLocalModel: Bool {
        return modelPath.isEmpty == false
    }

    // MARK: - Provider Concurrency Control
    // Track which providers are currently being used across all conversations
    // This prevents parallel requests to the same resource-limited provider
    private static let providerLock = NSLock()
    private static var busyProviders = [ModelProvider: UUID]() // Provider -> Conversation ID

    static func canUseProvider(_ provider: ModelProvider) -> Bool {
        providerLock.lock()
        defer { providerLock.unlock() }

        // Cloud providers can handle unlimited parallel requests.
        // Apple Intelligence requests are queued by the system daemon, so it
        // doesn't need app-side serialization either.
        switch provider {
        case .openai, .anthropic, .grok, .gemini, .bedrock, .appleIntelligence:
            return true
        case .local, .ollama, .openAICompatible, .drawThings, .comfyUI, .localAI, .claudeAgent:
            // Resource-limited providers: only allow one at a time.
            // A custom OpenAI-compatible endpoint is usually one machine with
            // one model resident (LM Studio, llama.cpp), so it queues too.
            // Claude Agent spawns a CLI process per turn and resumes a shared
            // session, so it belongs here rather than with the HTTP providers.
            return busyProviders[provider] == nil
        }
    }

    static func getConversationUsingProvider(_ provider: ModelProvider) -> UUID? {
        providerLock.lock()
        defer { providerLock.unlock() }
        return busyProviders[provider]
    }

    static func markProviderBusy(_ provider: ModelProvider, conversationID: UUID) {
        providerLock.lock()
        defer { providerLock.unlock() }

        // Only track resource-limited providers
        switch provider {
        case .local, .ollama, .openAICompatible, .drawThings, .comfyUI, .localAI, .claudeAgent:
            busyProviders[provider] = conversationID
        case .openai, .anthropic, .grok, .gemini, .bedrock, .appleIntelligence:
            break // Cloud + system-managed providers don't need tracking
        }
    }

    static func markProviderAvailable(_ provider: ModelProvider) {
        providerLock.lock()
        defer { providerLock.unlock() }

        busyProviders.removeValue(forKey: provider)
    }

    // CRITICAL: Instance-specific settings to prevent cross-conversation contamination
    // These settings are LOCKED at Bot creation and won't be affected by global changes
    @Published private var instanceUseSelectedModel: Bool?
    @Published private var instanceSelectedProvider: ModelProvider?
    @Published private var instanceSelectedOpenAIModel: String?
    @Published private var instanceSelectedGrokModel: String?
    @Published private var instanceSelectedAnthropicModel: String?
    @Published private var instanceSelectedClaudeAgentModel: String?
    @Published private var instanceSelectedOllamaModel: String?
    @Published private var instanceSelectedCustomEndpointModel: String?
    @Published private var instanceAutoSelectOpenAI: Bool?
    @Published private var instanceAutoSelectGrok: Bool?
    @Published private var instanceAutoSelectAnthropic: Bool?
    @Published private var instanceAutoSelectGemini: Bool?
    @Published private var instanceSelectedGeminiModel: String?
    @Published private var instanceSelectedBedrockModel: String?

    // AppStorage for global defaults (only used when no instance override exists)
    @AppStorage("UseSelectedModel") private var appStorageUseSelectedModel: Bool = false
    @AppStorage("SelectedCloudProvider") private var appStorageSelectedProvider: ModelProvider = .local
    @AppStorage("SelectedOpenAIModel") private var appStorageSelectedOpenAIModel: String = "gpt-5.5"
    @AppStorage("SelectedGrokModel") private var appStorageSelectedGrokModel: String = "grok-4.5"
    @AppStorage("SelectedAnthropicModel") private var appStorageSelectedAnthropicModel: String = "claude-sonnet-5"
    // CLI aliases, not API ids — the CLI resolves them against whatever the
    // subscription currently entitles. See CloudModelClient.claudeAgentModels.
    @AppStorage("SelectedClaudeAgentModel") private var appStorageSelectedClaudeAgentModel: String = "sonnet"
    @AppStorage("SelectedGeminiModel") private var appStorageSelectedGeminiModel: String = ModelSelectionHelper.geminiDefaultChatModel
    @AppStorage("SelectedOllamaModel") private var appStorageSelectedOllamaModel: String = "llama3.2"
    @AppStorage(CustomEndpointSettings.selectedModelKey) private var appStorageSelectedCustomEndpointModel: String = ""
    @AppStorage("AutoSelectOpenAI") private var appStorageAutoSelectOpenAI: Bool = false
    @AppStorage("AutoSelectGrok") private var appStorageAutoSelectGrok: Bool = false
    @AppStorage("AutoSelectAnthropic") private var appStorageAutoSelectAnthropic: Bool = false
    @AppStorage("AutoSelectGemini") private var appStorageAutoSelectGemini: Bool = false
    @AppStorage("SelectedBedrockModel") private var appStorageSelectedBedrockModel: String = "anthropic.claude-sonnet-5-5"
    @AppStorage("SelectedBedrockRegion") private var appStorageSelectedBedrockRegion: String = "us-east-1"
    @AppStorage("BedrockUseFIPS") private var appStorageBedrockUseFIPS: Bool = false

    // Computed properties that respect instance overrides (ISOLATED STATE)
    var useSelectedModel: Bool {
        get { instanceUseSelectedModel ?? appStorageUseSelectedModel }
        set {
            if instanceUseSelectedModel != nil {
                instanceUseSelectedModel = newValue
            } else {
                appStorageUseSelectedModel = newValue
            }
        }
    }

    var selectedCloudProvider: ModelProvider {
        get { instanceSelectedProvider ?? appStorageSelectedProvider }
        set {
            if instanceSelectedProvider != nil {
                instanceSelectedProvider = newValue
            } else {
                appStorageSelectedProvider = newValue
            }
        }
    }

    var selectedOpenAIModel: String {
        get { instanceSelectedOpenAIModel ?? appStorageSelectedOpenAIModel }
        set {
            if instanceSelectedOpenAIModel != nil {
                instanceSelectedOpenAIModel = newValue
            } else {
                appStorageSelectedOpenAIModel = newValue
            }
        }
    }

    var selectedGrokModel: String {
        get { instanceSelectedGrokModel ?? appStorageSelectedGrokModel }
        set {
            if instanceSelectedGrokModel != nil {
                instanceSelectedGrokModel = newValue
            } else {
                appStorageSelectedGrokModel = newValue
            }
        }
    }

    var selectedAnthropicModel: String {
        get { instanceSelectedAnthropicModel ?? appStorageSelectedAnthropicModel }
        set {
            if instanceSelectedAnthropicModel != nil {
                instanceSelectedAnthropicModel = newValue
            } else {
                appStorageSelectedAnthropicModel = newValue
            }
        }
    }

    var selectedClaudeAgentModel: String {
        get { instanceSelectedClaudeAgentModel ?? appStorageSelectedClaudeAgentModel }
        set {
            if instanceSelectedClaudeAgentModel != nil {
                instanceSelectedClaudeAgentModel = newValue
            } else {
                appStorageSelectedClaudeAgentModel = newValue
            }
        }
    }

    var selectedOllamaModel: String {
        get { instanceSelectedOllamaModel ?? appStorageSelectedOllamaModel }
        set {
            if instanceSelectedOllamaModel != nil {
                instanceSelectedOllamaModel = newValue
            } else {
                appStorageSelectedOllamaModel = newValue
            }
        }
    }

    var selectedCustomEndpointModel: String {
        get { instanceSelectedCustomEndpointModel ?? appStorageSelectedCustomEndpointModel }
        set {
            if instanceSelectedCustomEndpointModel != nil {
                instanceSelectedCustomEndpointModel = newValue
            } else {
                appStorageSelectedCustomEndpointModel = newValue
            }
        }
    }

    var autoSelectOpenAI: Bool {
        get { instanceAutoSelectOpenAI ?? appStorageAutoSelectOpenAI }
        set {
            if instanceAutoSelectOpenAI != nil {
                instanceAutoSelectOpenAI = newValue
            } else {
                appStorageAutoSelectOpenAI = newValue
            }
        }
    }

    var autoSelectGrok: Bool {
        get { instanceAutoSelectGrok ?? appStorageAutoSelectGrok }
        set {
            if instanceAutoSelectGrok != nil {
                instanceAutoSelectGrok = newValue
            } else {
                appStorageAutoSelectGrok = newValue
            }
        }
    }

    var autoSelectAnthropic: Bool {
        get { instanceAutoSelectAnthropic ?? appStorageAutoSelectAnthropic }
        set {
            if instanceAutoSelectAnthropic != nil {
                instanceAutoSelectAnthropic = newValue
            } else {
                appStorageAutoSelectAnthropic = newValue
            }
        }
    }

    var selectedGeminiModel: String {
        get { instanceSelectedGeminiModel ?? appStorageSelectedGeminiModel }
        set {
            if instanceSelectedGeminiModel != nil {
                instanceSelectedGeminiModel = newValue
            } else {
                appStorageSelectedGeminiModel = newValue
            }
        }
    }

    var autoSelectGemini: Bool {
        get { instanceAutoSelectGemini ?? appStorageAutoSelectGemini }
        set {
            if instanceAutoSelectGemini != nil {
                instanceAutoSelectGemini = newValue
            } else {
                appStorageAutoSelectGemini = newValue
            }
        }
    }

    var selectedBedrockModel: String {
        get { instanceSelectedBedrockModel ?? appStorageSelectedBedrockModel }
        set {
            if instanceSelectedBedrockModel != nil {
                instanceSelectedBedrockModel = newValue
            } else {
                appStorageSelectedBedrockModel = newValue
            }
        }
    }

    var selectedBedrockRegion: AWSBedrockRegion {
        AWSBedrockRegion(rawValue: appStorageSelectedBedrockRegion) ?? .usEast1
    }

    var bedrockUseFIPS: Bool {
        appStorageBedrockUseFIPS
    }

    let selectedModelClient = CloudModelClient()

    // Migrate old Gemini model names to new valid ones
    private func migrateGeminiModelName() {
        let chat = ModelSelectionHelper.geminiDefaultChatModel
        let oldToNewMapping: [String: String] = [
            "gemini-3-pro-preview": "gemini-3.1-pro-preview",
            "gemini-3-pro": "gemini-3.1-pro-preview",
            "gemini-3-flash": chat,
            "gemini-3-flash-preview": chat,
            "gemini-3-nano": "gemini-3.1-flash-lite",
            "gemini-2.0-flash-exp": chat,
            "gemini-1.5-pro": "gemini-3.1-pro-preview",
            "gemini-1.5-pro-latest": "gemini-3.1-pro-preview",
            "gemini-1.5-flash": chat,
            "gemini-1.5-flash-latest": chat,
            "gemini-1.5-flash-8b": "gemini-3.1-flash-lite",
            // Gemini 2.5 line is deprecated (API shutdown 2026-10-16)
            "gemini-2.5-pro": "gemini-3.1-pro-preview",
            "gemini-2.5-flash": chat,
            "gemini-2.5-flash-lite": "gemini-3.1-flash-lite",
            "gemini-2.5-flash-image": "gemini-3.1-flash-image",
            // 3.5 Flash and 3.7 Flash are no longer selectable: Google routes
            // them to 3.6 Flash and 3.8 Flash at the same price (2026-10-22).
            "gemini-3.5-flash": "gemini-3.6-flash",
            "gemini-3.7-flash": "gemini-3.8-flash",
            // Image line went GA (Imagen 4 shuts down 2026-08-17)
            "gemini-3-pro-image-preview": "gemini-3-pro-image",
            "imagen-4": "gemini-3.1-flash-image",
            "imagen-3.0-generate-001": "gemini-3.1-flash-image",
            "imagen-3.0-fast-generate-001": "gemini-3.1-flash-image",
            // Veo 3.1 previews were shut down 2026-10-22; Omni Flash replaces them
            "veo-3.1": ModelSelectionHelper.geminiDefaultVideoModel,
            "veo-3.1-generate-preview": ModelSelectionHelper.geminiDefaultVideoModel,
            "veo-3.1-fast-generate-preview": ModelSelectionHelper.geminiDefaultVideoModel,
            "veo-3.1-lite-generate-preview": ModelSelectionHelper.geminiDefaultVideoModel
        ]

        // Migrate instance model
        if let currentModel = self.instanceSelectedGeminiModel,
           let newModel = oldToNewMapping[currentModel] {
            print("🔄 Migrating Gemini model: \(currentModel) → \(newModel)")
            self.instanceSelectedGeminiModel = newModel
        }

        // Migrate app storage (global) model
        if let newModel = oldToNewMapping[self.appStorageSelectedGeminiModel] {
            print("🔄 Migrating global Gemini model: \(self.appStorageSelectedGeminiModel) → \(newModel)")
            self.appStorageSelectedGeminiModel = newModel
        }
    }

    init(_ path: String?, _ isVerbose: Bool? = true, _ modelUrl: URL? = nil, _ isThinking: Bool? = false, history: [Chat] = [], forceCloudModel: Bool? = nil) {
        super.init(from: path ?? "", history: history)
        // Don't set an error for cloud models (path is nil/empty for cloud)
        // The error property is only relevant for local model loading failures

        // Extract and store the local model name from the path
        if let path = path, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            // Get directory name for MLX models (e.g., "gemma-3-4b-it-4bit")
            self.localModelName = url.lastPathComponent
        }

        // CRITICAL: LOCK IN CURRENT SETTINGS AT BOT CREATION TIME
        // This creates a snapshot of the current state that won't be affected by global changes
        // This is ESSENTIAL for background queue isolation!
        if let forceCloud = forceCloudModel {
            // If explicitly told to use cloud or local, set instance-specific override
            self.instanceUseSelectedModel = forceCloud
        } else {
            // Capture current global state as instance override
            self.instanceUseSelectedModel = self.appStorageUseSelectedModel
        }

        // LOCK ALL OTHER SETTINGS to prevent global changes from affecting this Bot
        self.instanceSelectedProvider = self.appStorageSelectedProvider
        self.instanceSelectedOpenAIModel = self.appStorageSelectedOpenAIModel
        self.instanceSelectedGrokModel = self.appStorageSelectedGrokModel
        self.instanceSelectedAnthropicModel = self.appStorageSelectedAnthropicModel
        self.instanceSelectedClaudeAgentModel = self.appStorageSelectedClaudeAgentModel
        self.instanceSelectedGeminiModel = self.appStorageSelectedGeminiModel
        self.instanceSelectedOllamaModel = self.appStorageSelectedOllamaModel
        self.instanceSelectedCustomEndpointModel = self.appStorageSelectedCustomEndpointModel
        self.instanceAutoSelectOpenAI = self.appStorageAutoSelectOpenAI
        self.instanceAutoSelectGrok = self.appStorageAutoSelectGrok
        self.instanceAutoSelectAnthropic = self.appStorageAutoSelectAnthropic
        self.instanceAutoSelectGemini = self.appStorageAutoSelectGemini
        self.instanceSelectedBedrockModel = self.appStorageSelectedBedrockModel

        // Migrate old Gemini model names to new ones
        self.migrateGeminiModelName()

        print("🤖 Bot initialized with LOCKED settings:")
        print("   - useSelectedModel: \(self.useSelectedModel)")
        print("   - provider: \(self.selectedCloudProvider.rawValue)")
        print("   - autoSelectOpenAI: \(self.autoSelectOpenAI)")
        print("   - autoSelectGrok: \(self.autoSelectGrok)")
        print("   - autoSelectAnthropic: \(self.autoSelectAnthropic)")
        print("   - autoSelectGemini: \(self.autoSelectGemini)")

        // Set up response bindings after initialization
        setupResponseBindings()

        // Initialize response from current model
        // Use Task to avoid publishing during view updates
        Task { @MainActor in
            self.updateResponseFromCurrentModel()
        }

        // Register with tracker for graceful termination handling (macOS)
        ActiveBotTracker.shared.activeBot = self
    }

    /// Apply override settings from remote dispatch (bypasses AppStorage snapshot)
    /// Used when the sender specifies a different model than the executing device's global settings
    func applyOverrideSettings(provider: ModelProvider, model: String?) {
        self.instanceSelectedProvider = provider
        self.instanceUseSelectedModel = (provider != .local)

        if let model = model {
            switch provider {
            case .openai: self.instanceSelectedOpenAIModel = model
            case .grok: self.instanceSelectedGrokModel = model
            case .anthropic: self.instanceSelectedAnthropicModel = model
            case .gemini: self.instanceSelectedGeminiModel = model
            case .ollama: self.instanceSelectedOllamaModel = model
            case .openAICompatible: self.instanceSelectedCustomEndpointModel = model
            case .bedrock: self.instanceSelectedBedrockModel = model
            case .claudeAgent: self.instanceSelectedClaudeAgentModel = model
            case .local, .appleIntelligence, .drawThings, .comfyUI, .localAI: break
            }
        }

        print("🤖 Bot override applied: provider=\(provider.rawValue), model=\(model ?? "default")")
    }

    deinit {
        // Cancel subscriptions
        cloudOutputCancellable?.cancel()
        localOutputCancellable?.cancel()

        // Ensure cleanup happens before deallocation
        cleanup()
    }
    
    /// Free tier: a saved cloud or server provider cannot be used without Ari Pro or Miller Suite. Falls back to
    /// the on-device model for this Bot (the saved selection and keys are not touched) and says so.
    @MainActor
    private func applyFreeTierProviderLimit() async {
        guard useSelectedModel, selectedCloudProvider.requiresAriPaidTier else { return }
        if await AriSuite.shared.isEntitled() { return }
        let blocked = selectedCloudProvider
        useSelectedModel = false
        selectedCloudProvider = .local
        AriSuite.shared.announceProviderFallback(from: blocked)
    }

    @MainActor
    func respond(to input: String, isUsingSpeech: Bool = false, conversationID: UUID? = nil) async {
        await applyFreeTierProviderLimit()
        // Determine which provider will be used
        let providerToUse: ModelProvider = useSelectedModel ? selectedCloudProvider : .local

        // Mark provider as busy (if conversation ID provided)
        if let convID = conversationID {
            Bot.markProviderBusy(providerToUse, conversationID: convID)
        }

        // Ensure provider is marked available when done
        defer {
            Bot.markProviderAvailable(providerToUse)
        }

        await selectedModelClient.clearOutput()
        working = true
        speechMode = isUsingSpeech

        if useSelectedModel {
            // Fortress Mode check - block disallowed providers
            if FortressMode.shared.isEnabled && !FortressMode.shared.isProviderAllowed(selectedCloudProvider) {
                await selectedModelClient.setOutput(to: FortressMode.shared.blockedMessage(for: selectedCloudProvider))
                working = false
                return
            }

            do {
                let apiKey: String
                var response: String

                // Get code session system prompt for all providers (tools, workspace info, etc.)
                // Cross-platform — iOS gets a native-tools-only catalog (no shell/LSP)
                // with a strong mobile banner so models don't refuse for lack of terminal.
                // Grok/OpenAI receive native API tool schemas when a code session
                // is active so agentic models (especially Grok 4.5) can use real
                // function calling instead of prompt-scraped JSON.
                // Cross-session memory is always eligible for injection (global
                // notes), and code sessions also get workspace-scoped memory.
                let codeSessionActive = CodeSessionManager.shared.isActive
                let codeSessionSystemPrompt: String = {
                    // Subagent turns inject a compact role prompt + restricted tool schema
                    if let override = CodeSessionManager.shared.subagentSystemPromptOverride {
                        return override
                    }
                    if codeSessionActive {
                        let native = CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider)
                        return CodeSessionManager.shared.getSystemPromptAddition(preferNativeTools: native)
                    }
                    // Normal chat: inject global memory when enabled
                    let store = SessionMemoryStore.shared
                    guard store.isEnabled, store.injectIntoAllChats else { return "" }
                    return store.promptAddition(workspacePaths: [])
                }()
                let nativeCodeSessionTools: [[String: Any]] = {
                    if let override = CodeSessionManager.shared.subagentNativeToolsOverride {
                        return CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider)
                            ? override : []
                    }
                    guard codeSessionActive,
                          CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider) else { return [] }
                    return CodeSessionNativeTools.openAICompatibleToolDefinitions()
                }()

                switch selectedCloudProvider {
                case .openai:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    var modelToUse = autoSelectOpenAI ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .openai) : selectedOpenAIModel
                    if modelToUse.hasPrefix("gpt-image-") { modelToUse = "gpt-5.5" }
                    lastUsedProvider = .openai
                    lastUsedModel = modelToUse
                    response = try await selectedModelClient.makeOpenAIRequestStreaming(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt,
                        tools: nativeCodeSessionTools
                    )

                case .grok:
                    guard let key = GrokCredentialResolver.bearerTokenSync(), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please sign in with SuperGrok or set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    var modelToUse = autoSelectGrok ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .grok) : selectedGrokModel
                    if modelToUse.hasPrefix("grok-imagine-") { modelToUse = ModelSelectionHelper.grokDefaultChatModel }
                    lastUsedProvider = .grok
                    lastUsedModel = modelToUse
                    response = try await selectedModelClient.makeGrokRequestStreaming(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt,
                        tools: nativeCodeSessionTools
                    )

                case .anthropic:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let modelToUse = autoSelectAnthropic ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .anthropic) : selectedAnthropicModel
                    lastUsedProvider = .anthropic
                    lastUsedModel = modelToUse
                    response = try await selectedModelClient.makeAnthropicRequestStreaming(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt
                    )

                case .claudeAgent:
                    #if os(macOS)
                    guard ClaudeCodeCLI.isAvailable else {
                        await selectedModelClient.setOutput(to: ClaudeAgentError.helperNotInstalled.errorDescription ?? "Claude Agent isn't set up.")
                        working = false
                        return
                    }
                    lastUsedProvider = .claudeAgent
                    lastUsedModel = selectedClaudeAgentModel
                    response = try await selectedModelClient.makeClaudeAgentRequestStreaming(
                        prompt: input,
                        model: selectedClaudeAgentModel,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt,
                        conversationID: conversationID
                    )
                    #else
                    await selectedModelClient.setOutput(to: ClaudeAgentError.unsupportedPlatform.errorDescription ?? "")
                    working = false
                    return
                    #endif

                case .gemini:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Gemini API key")
                        working = false
                        return
                    }
                    apiKey = key
                    var modelToUse = autoSelectGemini ? ModelSelectionHelper.selectOptimalModel(for: input, provider: .gemini) : selectedGeminiModel
                    if ModelSelectionHelper.isGeminiMediaModel(modelToUse) { modelToUse = ModelSelectionHelper.geminiDefaultChatModel }
                    lastUsedProvider = .gemini
                    lastUsedModel = modelToUse
                    response = try await selectedModelClient.makeGeminiRequestStreaming(
                        prompt: input,
                        model: modelToUse,
                        apiKey: apiKey,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt
                    )

                case .ollama:
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    lastUsedProvider = .ollama
                    lastUsedModel = selectedOllamaModel
                    response = try await selectedModelClient.makeOllamaRequestStreaming(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt
                    )

                case .openAICompatible:
                    guard CustomEndpointSettings.isConfigured else {
                        await selectedModelClient.setOutput(to: "Add your OpenAI-compatible server URL in Settings → Self-Hosted & Network (for example http://192.168.1.42:1234/v1 for LM Studio).")
                        working = false
                        return
                    }
                    lastUsedProvider = .openAICompatible
                    lastUsedModel = selectedCustomEndpointModel
                    response = try await selectedModelClient.makeCustomOpenAIRequestStreaming(
                        prompt: input,
                        model: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.model ?? selectedCustomEndpointModel,
                        baseURL: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.endpoint.baseURL ?? CustomEndpointSettings.baseURL,
                        apiKey: CustomEndpointRegistry.resolve(selectedCustomEndpointModel).map { CustomEndpointRegistry.apiKey(for: $0.endpoint) } ?? CustomEndpointSettings.apiKey,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt,
                        tools: nativeCodeSessionTools
                    )
                    // LM Studio answers an unknown or stale model id with whatever
                    // it has loaded instead of erroring, so record what actually replied.
                    if let served = selectedModelClient.lastServedModel, !served.isEmpty {
                        lastUsedModel = served
                    }

                case .bedrock:
                    guard BedrockAuth.hasCredentials else {
                        await selectedModelClient.setOutput(to: "Please configure your AWS Bedrock credentials in Settings → Cloud Providers")
                        working = false
                        return
                    }
                    let region = selectedBedrockRegion
                    if FortressMode.shared.isEnabled && !FortressMode.shared.isRegionAllowed(region) {
                        await selectedModelClient.setOutput(to: "**Fortress Mode (GovCloud-only) is active.**\n\nThe selected region \(region.displayName) is not a GovCloud region. Please select a GovCloud region in Settings → Cloud Providers.")
                        working = false
                        return
                    }
                    lastUsedProvider = .bedrock
                    lastUsedModel = selectedBedrockModel
                    response = try await selectedModelClient.makeBedrockRequestStreaming(
                        prompt: input,
                        model: selectedBedrockModel,
                        credentials: BedrockAuth.mode == .iamCredentials ? AWSCredentials.fromKeychain() : nil,
                        region: region,
                        history: history,
                        systemPrompt: codeSessionSystemPrompt,
                        useFIPS: bedrockUseFIPS,
                        bearerToken: BedrockAuth.mode == .bearerToken ? BedrockAuth.bearerToken : nil
                    )

                case .appleIntelligence:
                    // Apple's on-device foundation model (FoundationModels framework).
                    // Falls back to the local engine automatically when unavailable.
                    lastUsedProvider = .appleIntelligence
                    lastUsedModel = "Apple Intelligence"
                    response = try await respondWithAppleIntelligence(to: input)

                case .local:
                    // User explicitly selected local model - use it
                    lastUsedProvider = .local
                    lastUsedModel = self.localModelName
                    await super.respond(to: input)
                    working = false
                    return

                case .drawThings, .comfyUI, .localAI:
                    // Image and video servers, not text
                    await selectedModelClient.setOutput(to: selectedCloudProvider == .drawThings
                        ? "Draw Things is only for image generation. Please select a text model."
                        : "\(selectedCloudProvider.rawValue) is only for image and video generation. Please select a text model.")
                    working = false
                    return
                }

                // Check if response is unhelpful and replace with prompt guide
                if isUnhelpfulOutput(response) {
                    response = getPromptGuide(for: input)
                }

                await selectedModelClient.setOutput(to: response)

                // Update history for cloud models
                // Sanitize before persisting — `input` may carry the macOS
                // Code Session tool-definitions prompt prepended by ChatView
                // (see handleTextGeneration). Keeping history clean prevents
                // the synthetic prompt from being fed to local models on other
                // devices when the conversation syncs.
                history.append(Chat(role: .user, content: LLM.sanitizeHistoryContent(input)))
                history.append(Chat(role: .bot, content: response))
            } catch {
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
            }
        } else {
            // Use local model
            lastUsedProvider = .local
            lastUsedModel = self.localModelName
            // Wait for model to finish loading before checking availability
            print("🤖 BOT: Awaiting model load for local model...")
            await awaitModelLoad()
            print("🤖 BOT: Model load complete. isModelLoaded=\(isModelLoaded), modelPath=\(modelPath.prefix(40))")
            if let loadError = modelLoadError {
                // Pre-load size check failed — model too large for this device
                setOutput(to: loadError)
                self.response = loadError
            } else if modelPath.isEmpty || !isModelLoaded {
                let modelName = localModelName.isEmpty ? "local model" : localModelName
                let isDownloading = !localModelName.isEmpty && MLXModelDownloader.shared.activeDownloads[localModelName] != nil
                let errorMsg = isDownloading
                    ? "**\(modelName) is downloading…**\n\nThe model is still downloading to your device — this can take a few minutes on first launch. Try again once it finishes; you can track progress in **Settings → Model Management**."
                    : "**\(modelName) is not available.**\n\nThe model files are not downloaded. Go to **Settings → Model Management** to download a model, or switch to a cloud provider."
                setOutput(to: errorMsg)
                self.response = errorMsg
            } else if await isMemoryTooTightForGeneration() {
                let modelName = localModelName.isEmpty ? "local model" : localModelName
                let snap = Memory.snapshot()
                let activeMB = snap.activeMemory / 1024 / 1024
                let errorMsg = "⚠️ **Not enough memory to run \(modelName).**\n\nThe model is using **\(activeMB) MB** of GPU memory, leaving too little headroom for generation. Try:\n• Switching to a smaller model (e.g. gemma-4-e2b-it-4bit)\n• Closing other apps\n• Restarting Ari"
                print("⚠️ BOT: Memory too tight for generation — active=\(activeMB)MB")
                setOutput(to: errorMsg)
                self.response = errorMsg
            } else {
                await super.respond(to: input)
            }
        }

        // Track successful bot response for app store rating
        AppStoreRatingManager.shared.incrementSignificantActionCount()

        // Request app store rating if appropriate (after successful interaction)
        AppStoreRatingManager.shared.requestReviewIfAppropriate()

        working = false
    }
    
    #if os(iOS)
    @MainActor
    func respond(to input: String, with image: UIImage?, isUsingSpeech: Bool = false) async {
        await respond(to: input, with: image != nil ? [image!] : [], isUsingSpeech: isUsingSpeech)
    }

    @MainActor
    func respond(to input: String, with images: [UIImage], isUsingSpeech: Bool = false, conversationID: UUID? = nil) async {
        await applyFreeTierProviderLimit()
        print("🤖 BOT: respond() called - useSelectedModel: \(useSelectedModel), provider: \(selectedCloudProvider.rawValue)")
        print("🤖 BOT: Input length: \(input.count), images: \(images.count), isUsingSpeech: \(isUsingSpeech)")

        // Determine which provider will be used
        let providerToUse: ModelProvider = useSelectedModel ? selectedCloudProvider : .local

        // Mark provider as busy (if conversation ID provided)
        if let convID = conversationID {
            Bot.markProviderBusy(providerToUse, conversationID: convID)
        }

        // Ensure provider is marked available when done
        defer {
            Bot.markProviderAvailable(providerToUse)
        }

        await selectedModelClient.clearOutput()
        working = true
        speechMode = isUsingSpeech

        if useSelectedModel {
            // Fortress Mode check - block disallowed providers
            if FortressMode.shared.isEnabled && !FortressMode.shared.isProviderAllowed(selectedCloudProvider) {
                await selectedModelClient.setOutput(to: FortressMode.shared.blockedMessage(for: selectedCloudProvider))
                working = false
                return
            }

            do {
                let apiKey: String
                var response: String

                // Convert images to compressed data array (max 2048x2048, quality 0.7)
                let imageDataArray = images.compactMap { $0.compressedForAPI() }
                print("🤖 BOT: Converted \(imageDataArray.count) images to data")

                // Get code session system prompt for all providers — cross-platform.
                let imageCodeSessionActive = CodeSessionManager.shared.isActive
                let imageCodeSessionPrompt: String = {
                    if let override = CodeSessionManager.shared.subagentSystemPromptOverride {
                        return override
                    }
                    if imageCodeSessionActive {
                        let native = CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider)
                        return CodeSessionManager.shared.getSystemPromptAddition(preferNativeTools: native)
                    }
                    let store = SessionMemoryStore.shared
                    guard store.isEnabled, store.injectIntoAllChats else { return "" }
                    return store.promptAddition(workspacePaths: [])
                }()
                let imageNativeTools: [[String: Any]] = {
                    if let override = CodeSessionManager.shared.subagentNativeToolsOverride {
                        return CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider) ? override : []
                    }
                    guard imageCodeSessionActive,
                          CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider) else { return [] }
                    return CodeSessionNativeTools.openAICompatibleToolDefinitions()
                }()

                switch selectedCloudProvider {
                case .openai:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let openAIChatModel = selectedOpenAIModel.hasPrefix("gpt-image-") ? "gpt-5.5" : selectedOpenAIModel
                    lastUsedProvider = .openai
                    lastUsedModel = openAIChatModel
                    response = try await selectedModelClient.makeOpenAIRequestStreaming(
                        prompt: input,
                        model: openAIChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt,
                        tools: imageNativeTools
                    )

                case .grok:
                    print("🤖 BOT: Making Grok API request with model: \(selectedGrokModel)")
                    guard let key = GrokCredentialResolver.bearerTokenSync(), !key.isEmpty else {
                        print("🤖 BOT: ERROR - No Grok SuperGrok session or API key found")
                        await selectedModelClient.setOutput(to: "Please sign in with SuperGrok or set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let grokChatModel = selectedGrokModel.hasPrefix("grok-imagine-") ? ModelSelectionHelper.grokDefaultChatModel : selectedGrokModel
                    lastUsedProvider = .grok
                    lastUsedModel = grokChatModel
                    print("🤖 BOT: Calling makeGrokRequestStreaming")
                    response = try await selectedModelClient.makeGrokRequestStreaming(
                        prompt: input,
                        model: grokChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt,
                        tools: imageNativeTools
                    )
                    print("🤖 BOT: Grok API response received - length: \(response.count)")

                case .anthropic:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    lastUsedProvider = .anthropic
                    lastUsedModel = selectedAnthropicModel
                    response = try await selectedModelClient.makeAnthropicRequestStreaming(
                        prompt: input,
                        model: selectedAnthropicModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt
                    )

                case .claudeAgent:
                    #if os(macOS)
                    guard ClaudeCodeCLI.isAvailable else {
                        await selectedModelClient.setOutput(to: ClaudeAgentError.helperNotInstalled.errorDescription ?? "Claude Agent isn't set up.")
                        working = false
                        return
                    }
                    lastUsedProvider = .claudeAgent
                    lastUsedModel = selectedClaudeAgentModel
                    response = try await selectedModelClient.makeClaudeAgentRequestStreaming(
                        prompt: input,
                        model: selectedClaudeAgentModel,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt,
                        conversationID: conversationID
                    )
                    #else
                    await selectedModelClient.setOutput(to: ClaudeAgentError.unsupportedPlatform.errorDescription ?? "")
                    working = false
                    return
                    #endif

                case .gemini:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Gemini API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let geminiChatModel = ModelSelectionHelper.isGeminiMediaModel(selectedGeminiModel) ? ModelSelectionHelper.geminiDefaultChatModel : selectedGeminiModel
                    lastUsedProvider = .gemini
                    lastUsedModel = geminiChatModel
                    response = try await selectedModelClient.makeGeminiRequestStreaming(
                        prompt: input,
                        model: geminiChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt
                    )
                    print("🤖 BOT: Gemini API response received - length: \(response.count)")

                case .ollama:
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    lastUsedProvider = .ollama
                    lastUsedModel = selectedOllamaModel
                    response = try await selectedModelClient.makeOllamaRequestStreaming(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt
                    )

                case .openAICompatible:
                    guard CustomEndpointSettings.isConfigured else {
                        await selectedModelClient.setOutput(to: "Add your OpenAI-compatible server URL in Settings → Self-Hosted & Network (for example http://192.168.1.42:1234/v1 for LM Studio).")
                        working = false
                        return
                    }
                    lastUsedProvider = .openAICompatible
                    lastUsedModel = selectedCustomEndpointModel
                    response = try await selectedModelClient.makeCustomOpenAIRequestStreaming(
                        prompt: input,
                        model: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.model ?? selectedCustomEndpointModel,
                        baseURL: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.endpoint.baseURL ?? CustomEndpointSettings.baseURL,
                        apiKey: CustomEndpointRegistry.resolve(selectedCustomEndpointModel).map { CustomEndpointRegistry.apiKey(for: $0.endpoint) } ?? CustomEndpointSettings.apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: imageCodeSessionPrompt,
                        tools: imageNativeTools
                    )
                    // LM Studio answers an unknown or stale model id with whatever
                    // it has loaded instead of erroring, so record what actually replied.
                    if let served = selectedModelClient.lastServedModel, !served.isEmpty {
                        lastUsedModel = served
                    }

                case .bedrock:
                    guard BedrockAuth.hasCredentials else {
                        await selectedModelClient.setOutput(to: "Please configure your AWS Bedrock credentials in Settings → Cloud Providers")
                        working = false
                        return
                    }
                    lastUsedProvider = .bedrock
                    lastUsedModel = selectedBedrockModel
                    response = try await selectedModelClient.makeBedrockRequestStreaming(
                        prompt: input,
                        model: selectedBedrockModel,
                        credentials: BedrockAuth.mode == .iamCredentials ? AWSCredentials.fromKeychain() : nil,
                        region: selectedBedrockRegion,
                        history: history,
                        systemPrompt: imageCodeSessionPrompt,
                        useFIPS: bedrockUseFIPS,
                        bearerToken: BedrockAuth.mode == .bearerToken ? BedrockAuth.bearerToken : nil
                    )

                case .appleIntelligence:
                    // Apple's on-device foundation model (FoundationModels framework).
                    // The OS 26 SDK has no image-input API, so attachments are
                    // described on-device with Vision and passed as text — see
                    // VisionImageContext.swift. Falls back to the local engine
                    // automatically when Apple Intelligence is unavailable.
                    lastUsedProvider = .appleIntelligence
                    lastUsedModel = "Apple Intelligence"
                    response = try await respondWithAppleIntelligence(to: input, images: imageDataArray)

                case .local:
                    // User explicitly selected local model - use it
                    lastUsedProvider = .local
                    lastUsedModel = self.localModelName
                    await super.respond(to: input)
                    working = false
                    return

                case .drawThings, .comfyUI, .localAI:
                    // Image and video servers, not text
                    await selectedModelClient.setOutput(to: selectedCloudProvider == .drawThings
                        ? "Draw Things is only for image generation. Please select a text model."
                        : "\(selectedCloudProvider.rawValue) is only for image and video generation. Please select a text model.")
                    working = false
                    return
                }

                print("🤖 BOT: Setting output to response (length: \(response.count))")

                // Check if response is unhelpful and replace with prompt guide
                if isUnhelpfulOutput(response) {
                    response = getPromptGuide(for: input)
                }

                await selectedModelClient.setOutput(to: response)
                print("🤖 BOT: selectedModelClient.output is now: \(selectedModelClient.output.count) chars")

                // Update history for cloud models
                // Sanitize before persisting — `input` may carry the macOS
                // Code Session tool-definitions prompt prepended by ChatView
                // (see handleTextGeneration). Keeping history clean prevents
                // the synthetic prompt from being fed to local models on other
                // devices when the conversation syncs.
                // imageDataArray is also stashed so future turns' history
                // loops can re-emit the image bytes as vision content.
                history.append(Chat(
                    role: .user,
                    content: LLM.sanitizeHistoryContent(input),
                    imageDataArray: imageDataArray.isEmpty ? nil : imageDataArray
                ))
                history.append(Chat(role: .bot, content: response))
                print("🤖 BOT: Updated history - total entries: \(history.count)")
            } catch {
                print("🤖 BOT: ERROR caught - \(error.localizedDescription)")
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
            }
        } else {
            // Use local model with image support
            lastUsedProvider = .local
            lastUsedModel = self.localModelName
            // Wait for model to finish loading before checking availability
            await awaitModelLoad()
            if let loadError = modelLoadError {
                setOutput(to: loadError)
                self.response = loadError
            } else if modelPath.isEmpty || !isModelLoaded {
                let modelName = localModelName.isEmpty ? "local model" : localModelName
                let isDownloading = !localModelName.isEmpty && MLXModelDownloader.shared.activeDownloads[localModelName] != nil
                let errorMsg = isDownloading
                    ? "**\(modelName) is downloading…**\n\nThe model is still downloading to your device — this can take a few minutes on first launch. Try again once it finishes; you can track progress in **Settings → Model Management**."
                    : "**\(modelName) is not available.**\n\nThe model files are not downloaded. Go to **Settings → Model Management** to download a model, or switch to a cloud provider."
                setOutput(to: errorMsg)
                self.response = errorMsg
            } else if await isMemoryTooTightForGeneration() {
                let modelName = localModelName.isEmpty ? "local model" : localModelName
                let snap = Memory.snapshot()
                let activeMB = snap.activeMemory / 1024 / 1024
                let errorMsg = "⚠️ **Not enough memory to run \(modelName).**\n\nThe model is using **\(activeMB) MB** of GPU memory, leaving too little headroom for generation. Try:\n• Switching to a smaller model (e.g. gemma-4-e2b-it-4bit)\n• Closing other apps\n• Restarting Ari"
                setOutput(to: errorMsg)
                self.response = errorMsg
            } else {
                await super.respond(to: input, with: images.first)
            }
        }

        
        // Track successful bot response for app store rating
        AppStoreRatingManager.shared.incrementSignificantActionCount()

        // Request app store rating if appropriate (after successful interaction)
        AppStoreRatingManager.shared.requestReviewIfAppropriate()

        working = false
        print("🤖 BOT: respond() completed - bot.response: \(response.count) chars, selectedModelClient.output: \(selectedModelClient.output.count) chars")
    }
    #endif
    
    #if os(macOS)
    @MainActor
    override func respond(to input: String, with image: NSImage?) async {
        await respond(to: input, with: image != nil ? [image!] : [])
    }

    @MainActor
    func respond(to input: String, with images: [NSImage], conversationID: UUID? = nil) async {
        await applyFreeTierProviderLimit()
        // Older builds wrote the opening text of every prompt and reply to this plaintext file.
        try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/ari_respond_debug.log")
        // Determine which provider will be used
        let providerToUse: ModelProvider = useSelectedModel ? selectedCloudProvider : .local

        // Mark provider as busy (if conversation ID provided)
        if let convID = conversationID {
            Bot.markProviderBusy(providerToUse, conversationID: convID)
        }

        // Ensure provider is marked available when done
        defer {
            Bot.markProviderAvailable(providerToUse)
        }

        await selectedModelClient.clearOutput()
        working = true

        if useSelectedModel {
            // Fortress Mode check - block disallowed providers
            if FortressMode.shared.isEnabled && !FortressMode.shared.isProviderAllowed(selectedCloudProvider) {
                await selectedModelClient.setOutput(to: FortressMode.shared.blockedMessage(for: selectedCloudProvider))
                working = false
                return
            }

            do {
                let apiKey: String
                var response: String

                // Convert NSImages to compressed data array (max 2048x2048, quality 0.7)
                let imageDataArray = images.compactMap { $0.compressedForAPI() }

                // Get code session system prompt for all providers — cross-platform.
                let macCodeSessionActive = CodeSessionManager.shared.isActive
                let macCodeSessionPrompt: String = {
                    if let override = CodeSessionManager.shared.subagentSystemPromptOverride {
                        return override
                    }
                    if macCodeSessionActive {
                        let native = CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider)
                        return CodeSessionManager.shared.getSystemPromptAddition(preferNativeTools: native)
                    }
                    let store = SessionMemoryStore.shared
                    guard store.isEnabled, store.injectIntoAllChats else { return "" }
                    return store.promptAddition(workspacePaths: [])
                }()
                let macNativeTools: [[String: Any]] = {
                    if let override = CodeSessionManager.shared.subagentNativeToolsOverride {
                        return CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider) ? override : []
                    }
                    guard macCodeSessionActive,
                          CodeSessionNativeTools.supportsNativeTools(provider: selectedCloudProvider) else { return [] }
                    return CodeSessionNativeTools.openAICompatibleToolDefinitions()
                }()

                switch selectedCloudProvider {
                case .openai:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your OpenAI API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let openAIChatModel = selectedOpenAIModel.hasPrefix("gpt-image-") ? "gpt-5.5" : selectedOpenAIModel
                    lastUsedProvider = .openai
                    lastUsedModel = openAIChatModel

                    response = try await selectedModelClient.makeOpenAIRequestStreaming(
                        prompt: input,
                        model: openAIChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt,
                        tools: macNativeTools
                    )

                case .grok:
                    guard let key = GrokCredentialResolver.bearerTokenSync(), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please sign in with SuperGrok or set your Grok API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let grokChatModel = selectedGrokModel.hasPrefix("grok-imagine-") ? ModelSelectionHelper.grokDefaultChatModel : selectedGrokModel
                    lastUsedProvider = .grok
                    lastUsedModel = grokChatModel

                    response = try await selectedModelClient.makeGrokRequestStreaming(
                        prompt: input,
                        model: grokChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt,
                        tools: macNativeTools
                    )

                case .anthropic:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Anthropic API key")
                        working = false
                        return
                    }
                    apiKey = key
                    lastUsedProvider = .anthropic
                    lastUsedModel = selectedAnthropicModel

                    response = try await selectedModelClient.makeAnthropicRequestStreaming(
                        prompt: input,
                        model: selectedAnthropicModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt
                    )

                case .claudeAgent:
                    guard ClaudeCodeCLI.isAvailable else {
                        await selectedModelClient.setOutput(to: ClaudeAgentError.helperNotInstalled.errorDescription ?? "Claude Agent isn't set up.")
                        working = false
                        return
                    }
                    lastUsedProvider = .claudeAgent
                    lastUsedModel = selectedClaudeAgentModel
                    response = try await selectedModelClient.makeClaudeAgentRequestStreaming(
                        prompt: input,
                        model: selectedClaudeAgentModel,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt,
                        conversationID: conversationID
                    )

                case .gemini:
                    guard let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty else {
                        await selectedModelClient.setOutput(to: "Please set your Gemini API key")
                        working = false
                        return
                    }
                    apiKey = key
                    let geminiChatModel = ModelSelectionHelper.isGeminiMediaModel(selectedGeminiModel) ? ModelSelectionHelper.geminiDefaultChatModel : selectedGeminiModel
                    lastUsedProvider = .gemini
                    lastUsedModel = geminiChatModel

                    response = try await selectedModelClient.makeGeminiRequestStreaming(
                        prompt: input,
                        model: geminiChatModel,
                        apiKey: apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt
                    )
                    print("🤖 BOT: Gemini API response received - length: \(response.count)")

                case .ollama:
                    let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
                    lastUsedProvider = .ollama
                    lastUsedModel = selectedOllamaModel
                    response = try await selectedModelClient.makeOllamaRequestStreaming(
                        prompt: input,
                        model: selectedOllamaModel,
                        baseURL: baseURL,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt
                    )

                case .openAICompatible:
                    guard CustomEndpointSettings.isConfigured else {
                        await selectedModelClient.setOutput(to: "Add your OpenAI-compatible server URL in Settings → Self-Hosted & Network (for example http://192.168.1.42:1234/v1 for LM Studio).")
                        working = false
                        return
                    }
                    lastUsedProvider = .openAICompatible
                    lastUsedModel = selectedCustomEndpointModel
                    response = try await selectedModelClient.makeCustomOpenAIRequestStreaming(
                        prompt: input,
                        model: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.model ?? selectedCustomEndpointModel,
                        baseURL: CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.endpoint.baseURL ?? CustomEndpointSettings.baseURL,
                        apiKey: CustomEndpointRegistry.resolve(selectedCustomEndpointModel).map { CustomEndpointRegistry.apiKey(for: $0.endpoint) } ?? CustomEndpointSettings.apiKey,
                        history: history,
                        imageDataArray: imageDataArray,
                        systemPrompt: macCodeSessionPrompt,
                        tools: macNativeTools
                    )
                    // LM Studio answers an unknown or stale model id with whatever
                    // it has loaded instead of erroring, so record what actually replied.
                    if let served = selectedModelClient.lastServedModel, !served.isEmpty {
                        lastUsedModel = served
                    }

                case .bedrock:
                    guard BedrockAuth.hasCredentials else {
                        await selectedModelClient.setOutput(to: "Please configure your AWS Bedrock credentials in Settings → Cloud Providers")
                        working = false
                        return
                    }
                    lastUsedProvider = .bedrock
                    lastUsedModel = selectedBedrockModel
                    response = try await selectedModelClient.makeBedrockRequestStreaming(
                        prompt: input,
                        model: selectedBedrockModel,
                        credentials: BedrockAuth.mode == .iamCredentials ? AWSCredentials.fromKeychain() : nil,
                        region: selectedBedrockRegion,
                        history: history,
                        systemPrompt: macCodeSessionPrompt,
                        useFIPS: bedrockUseFIPS,
                        bearerToken: BedrockAuth.mode == .bearerToken ? BedrockAuth.bearerToken : nil
                    )

                case .appleIntelligence:
                    // Apple's on-device foundation model (FoundationModels framework).
                    // The OS 26 SDK has no image-input API, so attachments are
                    // described on-device with Vision and passed as text — see
                    // VisionImageContext.swift. Falls back to the local engine
                    // automatically when Apple Intelligence is unavailable.
                    lastUsedProvider = .appleIntelligence
                    lastUsedModel = "Apple Intelligence"
                    response = try await respondWithAppleIntelligence(to: input, images: imageDataArray)

                case .local:
                    // User explicitly selected local model - use it
                    lastUsedProvider = .local
                    lastUsedModel = self.localModelName
                    await super.respond(to: input)
                    working = false
                    return

                case .drawThings, .comfyUI, .localAI:
                    // Image and video servers, not text
                    await selectedModelClient.setOutput(to: selectedCloudProvider == .drawThings
                        ? "Draw Things is only for image generation. Please select a text model."
                        : "\(selectedCloudProvider.rawValue) is only for image and video generation. Please select a text model.")
                    working = false
                    return
                }

                print("🤖 BOT: Setting output to response (length: \(response.count))")

                // Check if response is unhelpful and replace with prompt guide
                if isUnhelpfulOutput(response) {
                    response = getPromptGuide(for: input)
                }

                await selectedModelClient.setOutput(to: response)
                print("🤖 BOT: selectedModelClient.output is now: \(selectedModelClient.output.count) chars")

                // Update history for cloud models
                // Sanitize before persisting — `input` may carry the macOS
                // Code Session tool-definitions prompt prepended by ChatView
                // (see handleTextGeneration). Keeping history clean prevents
                // the synthetic prompt from being fed to local models on other
                // devices when the conversation syncs.
                //
                // Attach this turn's image bytes to the Chat so subsequent
                // respond() calls' history loops can re-emit them as vision
                // content. Without this the model loses sight of images
                // attached to earlier turns and ends up reasoning purely
                // from text — which is why follow-ups about screenshots
                // appeared to hallucinate.
                history.append(Chat(
                    role: .user,
                    content: LLM.sanitizeHistoryContent(input),
                    imageDataArray: imageDataArray.isEmpty ? nil : imageDataArray
                ))
                history.append(Chat(role: .bot, content: response))
                print("🤖 BOT: Updated history - total entries: \(history.count)")
            } catch {
                print("🤖 BOT: ERROR caught - \(error.localizedDescription)")
                let errorMessage = formatErrorMessage(error, provider: selectedCloudProvider)
                await selectedModelClient.setOutput(to: errorMessage)
            }
        } else {
            // Use local model
            print("🤖 BOT: Using LOCAL model path")
            lastUsedProvider = .local
            lastUsedModel = self.localModelName
            // Wait for model to finish loading before checking availability
            await awaitModelLoad()
            if modelPath.isEmpty || !isModelLoaded {
                let modelName = localModelName.isEmpty ? "local model" : localModelName
                let isDownloading = !localModelName.isEmpty && MLXModelDownloader.shared.activeDownloads[localModelName] != nil
                let errorMsg = isDownloading
                    ? "**\(modelName) is downloading…**\n\nThe model is still downloading to your device — this can take a few minutes on first launch. Try again once it finishes; you can track progress in **Settings → Model Management**."
                    : "**\(modelName) is not available.**\n\nThe model files are not downloaded. Go to **Settings → Model Management** to download a model, or switch to a cloud provider."
                setOutput(to: errorMsg)
                self.response = errorMsg
            } else {
                await super.respond(to: input, with: images.first)
            }
        }


        // Track successful bot response for app store rating
        AppStoreRatingManager.shared.incrementSignificantActionCount()

        // Request app store rating if appropriate (after successful interaction)
        AppStoreRatingManager.shared.requestReviewIfAppropriate()

        working = false
        print("🤖 BOT: respond() completed - bot.response: \(response.count) chars, selectedModelClient.output: \(selectedModelClient.output.count) chars")
    }
    #endif

    @Published private(set) var response: String = ""
    
    private var cloudOutputCancellable: AnyCancellable?
    private var localOutputCancellable: AnyCancellable?
    
    private func setupResponseBindings() {
        // Bind to cloud model output
        // Use debounce to avoid publishing changes during view updates
        cloudOutputCancellable = selectedModelClient.$output
            .debounce(for: .milliseconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] newOutput in
                guard let self = self else { return }
                if self.useSelectedModel {
                    self.response = newOutput
                }
            }

        // Bind to local model output
        // NO debounce for local models - we want real-time streaming updates
        localOutputCancellable = self.$output
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newOutput in
                guard let self = self else { return }
                if !self.useSelectedModel {
                    self.response = newOutput
                }
            }
    }
    
    func updateResponseFromCurrentModel() {
        Task { @MainActor in
            let newResponse: String
            if self.useSelectedModel {
                newResponse = self.selectedModelClient.output
            } else {
                newResponse = self.output
            }

            if self.response != newResponse {
                self.response = newResponse
                print("🤖 Manually updated Bot.response: '\(self.response.prefix(50))...' (was: '\(self.response.prefix(50))...')")
            }
        }
    }
    
    // MARK: - Apple Intelligence (Foundation Models)

    /// Respond using Apple's on-device foundation model via the swappable
    /// ChatModelBackend protocol, streaming deltas into the cloud-output
    /// pipeline so the existing chat UI updates live. When the system model
    /// is unavailable (ineligible device, Apple Intelligence off, model still
    /// downloading) this surfaces the reason and automatically falls back to
    /// Ari's existing local inference engine.
    ///
    /// `images` carries JPEG data for anything the user attached to this turn.
    /// The OS 26 FoundationModels SDK cannot accept images, so the backend
    /// describes them on-device with Vision and passes the description as text.
    /// Both the Apple Intelligence path and the local-engine fallback receive
    /// the attachments, so behaviour is consistent either way.
    @MainActor
    private func respondWithAppleIntelligence(to input: String, images: [Data] = []) async throws -> String {
        guard let foundation = ChatBackendSelector.foundationModelsBackend() else {
            throw ChatBackendError.unavailable(.deviceNotEligible)
        }

        let backendHistory = ChatBackendMessage.from(history)

        switch foundation.availability {
        case .available:
            lastUsedModel = foundation.displayName
            var assembled = ""
            for try await delta in foundation.streamResponse(
                to: input,
                images: images,
                history: backendHistory,
                instructions: AriPersona.instructions
            ) {
                assembled += delta
                await selectedModelClient.setOutput(to: assembled)
            }
            return assembled

        case .unavailable(let reason):
            // Automatic fallback to the existing on-device engine.
            let fallback = LocalEngineBackend()
            guard fallback.availability.isAvailable else {
                throw ChatBackendError.message(
                    "**Apple Intelligence is unavailable.** \(reason.userMessage)\n\n\(ChatBackendUnavailableReason.modelNotDownloaded.userMessage)"
                )
            }
            lastUsedModel = "\(fallback.displayName) (Apple Intelligence fallback)"
            var assembled = "_\(reason.userMessage) Answering with \(fallback.displayName) instead._\n\n"
            await selectedModelClient.setOutput(to: assembled)

            // If the fallback engine can't take images natively, describe them
            // with Vision here rather than letting `streamResponse` drop them
            // on the floor. Attachments must never disappear silently.
            let fallbackInput: String
            if !images.isEmpty, !fallback.imageSupport.acceptsImages {
                fallbackInput = await VisionImagePromptAssembler.compose(
                    prompt: input,
                    images: images,
                    builder: VisionImageContextBuilder()
                )
            } else {
                fallbackInput = input
            }

            for try await delta in fallback.streamResponse(
                to: fallbackInput,
                images: images,
                history: backendHistory,
                instructions: AriPersona.instructions
            ) {
                assembled += delta
                await selectedModelClient.setOutput(to: assembled)
            }
            return assembled
        }
    }

    func formatErrorMessage(_ error: Error, provider: ModelProvider) -> String {
        var message = "❌ An error occurred"
        
        // Add provider context
        switch provider {
        case .openai:
            message += " with OpenAI"
        case .grok:
            message += " with Grok"
        case .anthropic:
            message += " with Anthropic"
        case .claudeAgent:
            message += " with Claude Agent"
        case .gemini:
            message += " with Gemini"
        case .ollama:
            message += " with Ollama"
        case .openAICompatible:
            message += " with \(CustomEndpointSettings.displayLabel)"
        case .drawThings:
            message += " with Draw Things"
        case .comfyUI:
            message += " with ComfyUI"
        case .localAI:
            message += " with LocalAI"
        case .bedrock:
            message += " with AWS Bedrock"
        case .appleIntelligence:
            message += " with Apple Intelligence"
        case .local:
            message += " with local model"
        }

        // Backend errors already carry a complete, user-facing explanation.
        if let backendError = error as? ChatBackendError {
            return "\(message):\n\n\(backendError.errorDescription ?? "Unknown error")"
        }
        
        message += ":\n\n"
        
        // Parse error for specific issues
        let errorDesc = error.localizedDescription.lowercased()
        let errorString = String(describing: error)
        
        // Check for common API errors
        if errorDesc.contains("401") || errorDesc.contains("unauthorized") || errorDesc.contains("api key") {
            message += "**Authentication Failed**\n"
            message += "• Please check your API key in Settings (key icon)\n"
            message += "• Ensure the key has not expired or been revoked"
        } else if errorDesc.contains("429") || errorDesc.contains("rate limit") {
            message += "**Rate Limit Exceeded**\n"
            message += "• You've made too many requests\n"
            message += "• Please wait a moment before trying again"
        } else if errorDesc.contains("400") || errorDesc.contains("bad request") {
            message += "**Invalid Request**\n"
            if errorDesc.contains("max_tokens") || errorDesc.contains("max_completion_tokens") {
                message += "• The model doesn't support the requested token limit\n"
            } else if errorDesc.contains("model") {
                message += "• The selected model may not be available\n"
                message += "• Try selecting a different model"
            } else {
                message += "• The request format or parameters may be incorrect\n"
            }
        } else if errorDesc.contains("404") || errorDesc.contains("not found") {
            message += "**Model or Endpoint Not Found**\n"
            message += "• The selected model may not exist or be available\n"
            message += "• Try selecting a different model"
        } else if errorDesc.contains("500") || errorDesc.contains("502") || errorDesc.contains("503") {
            message += "**Server Error**\n"
            message += "• The API service is experiencing issues\n"
            message += "• Please try again in a few moments"
        } else if errorDesc.contains("timeout") || errorDesc.contains("timed out") {
            message += "**Request Timeout**\n"
            message += "• The request took too long to complete\n"
            message += "• Try a shorter prompt or check your connection"
        } else if errorDesc.contains("connection") || errorDesc.contains("network") {
            message += "**Connection Error**\n"
            message += "• Please check your internet connection\n"
            message += "• The API server may be unreachable"
        } else if errorDesc.contains("json") || errorDesc.contains("decode") {
            message += "**Response Format Error**\n"
            message += "• The API returned an unexpected response\n"
            message += "• This may be a temporary issue"
        } else {
            // Generic error with details
            message += error.localizedDescription
        }
        
        // Add debug info for specific errors
        if errorString.contains("ModelError") {
            message += "\n\n**Debug:** \(errorString)"
        }
        
        return message
    }
}
