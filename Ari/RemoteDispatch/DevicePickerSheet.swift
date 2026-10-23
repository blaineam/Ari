//
//  DevicePickerSheet.swift
//  Ari
//
//  Full sheet for selecting a device and configuring dispatch options
//

import SwiftUI

struct DevicePickerSheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var registry = AriHelpersRegistry.shared

    let prompt: String
    let modelName: String
    let modelProvider: String
    let modelID: String
    let imageCount: Int
    let onSend: (String?, QueuedPrompt.ExecutionType, Int, String, String, Bool, QueuedPrompt.VideoSettings?, QueuedPrompt.ImageSettings?, QueuedPrompt.DrawThingsSettings?, String?) -> Void
    // (deviceID, executionType, repeatCount, modelProvider, modelID, disableTemplate, videoSettings, imageSettings, drawThingsSettings, workspacePath)

    @State private var selectedDeviceID: String? = nil
    @State private var executionType: QueuedPrompt.ExecutionType = .single
    @State private var repeatCount: Double = 1
    @State private var overrideModelID: String? = nil  // nil = use sender's model
    @State private var overrideProvider: ModelProvider? = nil  // nil = use sender's provider
    @State private var expandTemplate: Bool

    /// `initialDeviceID` opens the sheet with that device already chosen: the
    /// per-device model menu and the working-directory picker only exist once a
    /// device is selected, which a hosted test cannot do by tapping.
    init(prompt: String, modelName: String, modelProvider: String, modelID: String, imageCount: Int, initialDeviceID: String? = nil, onSend: @escaping (String?, QueuedPrompt.ExecutionType, Int, String, String, Bool, QueuedPrompt.VideoSettings?, QueuedPrompt.ImageSettings?, QueuedPrompt.DrawThingsSettings?, String?) -> Void) {
        _selectedDeviceID = State(initialValue: initialDeviceID)
        self.prompt = prompt
        self.modelName = modelName
        self.modelProvider = modelProvider
        self.modelID = modelID
        self.imageCount = imageCount
        self.onSend = onSend
        // Default: expand if prompt has explicit "templated:" prefix, OFF if just has syntax
        _expandTemplate = State(initialValue: PromptTemplateParser.isTemplatedPrompt(prompt))
    }

    /// Whether the prompt has explicit "templated:" prefix
    private var hasTemplatedPrefix: Bool {
        PromptTemplateParser.isTemplatedPrompt(prompt)
    }

    /// Whether the prompt looks like it has template syntax ({...} with commas) even without "templated:" prefix
    private var hasTemplateSyntax: Bool {
        if hasTemplatedPrefix { return true }
        // Check for {text,text} pattern — template-like syntax
        let regex = try? NSRegularExpression(pattern: "\\{[^}]*,[^}]*\\}", options: [])
        let range = NSRange(prompt.startIndex..., in: prompt)
        return regex?.firstMatch(in: prompt, options: [], range: range) != nil
    }

    // Video generation settings
    @State private var soraVideoSize = "1280x720"
    @State private var soraVideoDuration = 8
    @State private var grokVideoAspectRatio = "16:9"
    @State private var grokVideoResolution = "720p"
    @State private var grokVideoDuration = 5
    @State private var veoAspectRatio = "16:9"
    @State private var veoResolution = "720p"
    @State private var veoDuration = 8

    // Image generation settings (OpenAI)
    @State private var imageSize = "1024x1024"
    @State private var imageQuality = "standard"

    // Gemini image generation settings
    @State private var geminiAspectRatio = "1:1"
    @State private var geminiImageSize = "1K"
    @State private var geminiPersonGeneration = "ALLOW_ADULT"

    // Grok image generation settings
    @State private var grokAspectRatio = "auto"
    @State private var grokResolution = "1k"

    // Working directory (remote workspace)
    @State private var selectedWorkspacePath: String? = nil

    // Draw Things settings
    @State private var dtSteps: Double = 20
    @State private var dtGuidanceScale: Double = 7.5
    @State private var dtSeed: String = "-1"
    @State private var dtWidth: Double = 512
    @State private var dtHeight: Double = 512
    @State private var dtSampler: Int = 0
    @State private var dtNumFrames: Double = 1

    // Template detection
    private var isTemplate: Bool {
        expandTemplate && hasTemplateSyntax
    }

    private var templatePermutationCount: Int? {
        guard isTemplate else { return nil }
        // For prompts without "templated:" prefix, prepend it for parsing
        let templateText = hasTemplatedPrefix ? PromptTemplateParser.extractTemplate(prompt) : prompt
        if let permutations = try? PromptTemplateParser.generatePermutations(templateText) {
            return permutations.count
        }
        return nil
    }

    private var totalExecutions: Int {
        let base = (isTemplate ? templatePermutationCount : nil) ?? 1
        let multiplier = executionType == .repeat ? Int(repeatCount) : 1
        return base * multiplier
    }

    /// Selected remote device info
    private var selectedDevice: DeviceInfo? {
        guard let deviceID = selectedDeviceID else { return nil }
        return registry.registeredDevices.first(where: { $0.id == deviceID })
    }

    /// Available local models on the selected remote device
    private var remoteAvailableModels: [String] {
        selectedDevice?.capabilities.availableLocalModels ?? []
    }

    /// Available cloud providers on the selected remote device
    private var remoteAvailableCloudProviders: [ModelProvider] {
        guard let providers = selectedDevice?.capabilities.availableCloudProviders else { return [] }
        return providers.compactMap { ModelProvider(rawValue: $0) }
    }

    /// Available Ollama models on the selected remote device
    private var remoteAvailableOllamaModels: [String] {
        selectedDevice?.capabilities.availableOllamaModels ?? []
    }

    /// Models on the selected remote device's OpenAI-compatible endpoint
    private var remoteAvailableCustomEndpointModels: [String] {
        selectedDevice?.capabilities.availableCustomEndpointModels ?? []
    }

    /// That endpoint's friendly name, for the submenu label
    private var remoteCustomEndpointLabel: String {
        selectedDevice?.capabilities.customEndpointLabel ?? "Custom Endpoint"
    }

    /// Available Draw Things models on the selected remote device
    private var remoteAvailableDrawThingsModels: [String] {
        selectedDevice?.capabilities.availableDrawThingsModels ?? []
    }

    /// Whether an override is active (any model or provider override)
    private var hasOverride: Bool {
        overrideModelID != nil || overrideProvider != nil
    }

    /// The effective model ID to send (override or original)
    private var effectiveModelID: String {
        overrideModelID ?? modelID
    }

    /// The effective provider
    private var effectiveProvider: String {
        if let override = overrideProvider {
            return override.rawValue
        }
        return modelProvider
    }

    /// Display name for the effective model
    private var effectiveModelName: String {
        if let overrideModel = overrideModelID, let overrideProv = overrideProvider {
            if overrideProv == .local {
                return overrideModel.replacingOccurrences(of: ".gguf", with: "")
            }
            if overrideProv == .ollama || overrideProv == .openAICompatible || overrideProv == .drawThings {
                return overrideModel
            }
            return ModelSelectionHelper.getDisplayName(for: overrideModel, provider: overrideProv)
        }
        return modelName
    }

    /// Detect if effective model is a video generation model
    private var videoModelType: String? {
        let provider = ModelProvider(rawValue: effectiveProvider)
        let model = effectiveModelID
        if provider == .openai && ["sora-2", "sora-2-pro"].contains(model) { return "sora" }
        if provider == .grok && model.hasPrefix("grok-imagine-video") { return "grok" }
        if provider == .gemini && ModelSelectionHelper.isGeminiVideoModel(model) { return "veo" }
        return nil
    }

    /// Detect if effective model is an image generation model (not video, not Draw Things)
    private var isImageModel: Bool {
        let provider = ModelProvider(rawValue: effectiveProvider)
        let model = effectiveModelID
        if videoModelType != nil { return false }
        if provider == .drawThings { return false }  // Draw Things has its own settings
        // OpenAI image models
        if provider == .openai && model.hasPrefix("gpt-image-") { return true }
        // Grok image models
        if provider == .grok && model.hasPrefix("grok-imagine-image") { return true }
        // Gemini image models
        if provider == .gemini && ModelSelectionHelper.isGeminiImageModel(model) { return true }
        return false
    }

    /// Detect if effective model is a Draw Things model
    private var isDrawThingsModel: Bool {
        ModelProvider(rawValue: effectiveProvider) == .drawThings
    }

    private func selectOverride(provider: ModelProvider, model: String) {
        overrideProvider = provider
        overrideModelID = model
    }

    private func clearOverride() {
        overrideProvider = nil
        overrideModelID = nil
    }

    private func isSelected(provider: ModelProvider, model: String) -> Bool {
        overrideProvider == provider && overrideModelID == model
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    // Prompt preview
                    GroupBox {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Prompt")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(prompt)
                                .lineLimit(3)
                                .font(.body)

                            if imageCount > 0 {
                                HStack(spacing: 6) {
                                    Image(systemName: "photo.fill")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                    Text("\(imageCount) image\(imageCount == 1 ? "" : "s") attached")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // Device selection
                    GroupBox {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Send To")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            DevicePickerView(
                                selectedDeviceID: $selectedDeviceID,
                                showAnyDevice: true,
                                showThisDevice: false
                            )
                        }
                    }
                    .onChange(of: selectedDeviceID) { _, _ in
                        // Reset model override and workspace when device changes
                        clearOverride()
                        selectedWorkspacePath = nil
                    }

                    // Working directory (for code sessions on macOS targets)
                    if let device = selectedDevice, device.platform == .macOS,
                       let projectPaths = device.capabilities.availableProjectPaths, !projectPaths.isEmpty {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder.fill")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                    Text("Working Directory")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Picker("Project", selection: $selectedWorkspacePath) {
                                    Text("None (chat only)").tag(String?.none)
                                    Divider()
                                    ForEach(projectPaths, id: \.self) { path in
                                        // Show last 2 path components for readability
                                        let components = path.components(separatedBy: "/").suffix(2)
                                        Text(components.joined(separator: "/"))
                                            .tag(Optional(path))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if selectedWorkspacePath != nil {
                                    Text("Code session will activate on the Mac with this workspace")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }

                    // Model selection — nested Menu matching the ellipsis model picker pattern
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Model")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            // Show model picker when a specific device is selected and has models
                            if selectedDeviceID != nil && (!remoteAvailableModels.isEmpty || !remoteAvailableCloudProviders.isEmpty || !remoteAvailableOllamaModels.isEmpty || !remoteAvailableCustomEndpointModels.isEmpty || !remoteAvailableDrawThingsModels.isEmpty) {
                                Menu {
                                    // Default: use sender's model
                                    Button(action: { clearOverride() }) {
                                        HStack {
                                            Text("Sender's model (\(modelName))")
                                            if !hasOverride {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }

                                    Divider()

                                    // Cloud provider submenus
                                    ForEach(remoteAvailableCloudProviders, id: \.self) { provider in
                                        let models = modelsForProvider(provider)
                                        if !models.isEmpty {
                                            Menu {
                                                ForEach(models, id: \.self) { model in
                                                    Button(action: { selectOverride(provider: provider, model: model) }) {
                                                        HStack {
                                                            Text(ModelSelectionHelper.getDisplayName(for: model, provider: provider))
                                                            if isSelected(provider: provider, model: model) {
                                                                Image(systemName: "checkmark")
                                                            }
                                                        }
                                                    }
                                                }
                                            } label: {
                                                HStack {
                                                    Label(provider.rawValue, systemImage: "cloud")
                                                    if overrideProvider == provider {
                                                        Image(systemName: "checkmark.circle.fill")
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    // Ollama submenu
                                    if !remoteAvailableOllamaModels.isEmpty {
                                        Menu {
                                            ForEach(remoteAvailableOllamaModels, id: \.self) { model in
                                                Button(action: { selectOverride(provider: .ollama, model: model) }) {
                                                    HStack {
                                                        Text(model)
                                                        if isSelected(provider: .ollama, model: model) {
                                                            Image(systemName: "checkmark")
                                                        }
                                                    }
                                                }
                                            }
                                        } label: {
                                            HStack {
                                                Label("Ollama", systemImage: "server.rack")
                                                if overrideProvider == .ollama {
                                                    Image(systemName: "checkmark.circle.fill")
                                                }
                                            }
                                        }
                                    }

                                    // OpenAI-compatible endpoint submenu
                                    if !remoteAvailableCustomEndpointModels.isEmpty {
                                        Menu {
                                            ForEach(remoteAvailableCustomEndpointModels, id: \.self) { model in
                                                Button(action: { selectOverride(provider: .openAICompatible, model: model) }) {
                                                    HStack {
                                                        // Advertised ids are "<endpointID>::<model>";
                                                        // show only the model half.
                                                        Text(model.components(separatedBy: "::").last ?? model)
                                                        if isSelected(provider: .openAICompatible, model: model) {
                                                            Image(systemName: "checkmark")
                                                        }
                                                    }
                                                }
                                            }
                                        } label: {
                                            HStack {
                                                Label(remoteCustomEndpointLabel, systemImage: "server.rack")
                                                if overrideProvider == .openAICompatible {
                                                    Image(systemName: "checkmark.circle.fill")
                                                }
                                            }
                                        }
                                    }

                                    // Draw Things submenu
                                    if !remoteAvailableDrawThingsModels.isEmpty {
                                        Menu {
                                            ForEach(remoteAvailableDrawThingsModels, id: \.self) { model in
                                                Button(action: { selectOverride(provider: .drawThings, model: model) }) {
                                                    HStack {
                                                        // Remote devices broadcast file names; show
                                                        // something readable but dispatch the file name.
                                                        Text(DrawThingsCatalogParser.prettify(model))
                                                        if isSelected(provider: .drawThings, model: model) {
                                                            Image(systemName: "checkmark")
                                                        }
                                                    }
                                                }
                                            }
                                        } label: {
                                            HStack {
                                                Label("Draw Things", systemImage: "paintbrush")
                                                if overrideProvider == .drawThings {
                                                    Image(systemName: "checkmark.circle.fill")
                                                }
                                            }
                                        }
                                    }

                                    // Local models submenu
                                    if !remoteAvailableModels.isEmpty {
                                        Menu {
                                            ForEach(remoteAvailableModels, id: \.self) { model in
                                                Button(action: { selectOverride(provider: .local, model: model) }) {
                                                    HStack {
                                                        Text(model.replacingOccurrences(of: ".gguf", with: ""))
                                                        if isSelected(provider: .local, model: model) {
                                                            Image(systemName: "checkmark")
                                                        }
                                                    }
                                                }
                                            }
                                        } label: {
                                            HStack {
                                                Label("Local Models", systemImage: "cpu")
                                                if overrideProvider == .local {
                                                    Image(systemName: "checkmark.circle.fill")
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: "cpu")
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                        Text(effectiveModelName)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    .padding(.vertical, 4)
                                    .padding(.horizontal, 8)
                                    .background(Color.secondarySystemBackground)
                                    .cornerRadius(8)
                                }
                            } else {
                                // No override options — just show current model
                                HStack(spacing: 8) {
                                    Image(systemName: "cpu")
                                        .font(.caption)
                                        .foregroundColor(.accentColor)
                                    Text(effectiveModelName)
                                        .font(.caption)
                                        .fontWeight(.medium)
                                    Spacer()
                                }
                            }
                        }
                    }

                    // Video settings (shown when a video model is selected)
                    if let vType = videoModelType {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "film")
                                        .font(.caption)
                                        .foregroundColor(.purple)
                                    Text("Video Settings")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                switch vType {
                                case "sora":
                                    Picker("Video Size", selection: $soraVideoSize) {
                                        Text("720p (1280x720)").tag("1280x720")
                                        Text("1080p (1920x1080)").tag("1920x1080")
                                        Text("Square (1080x1080)").tag("1080x1080")
                                        Text("Portrait (720x1280)").tag("720x1280")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Picker("Duration", selection: $soraVideoDuration) {
                                        Text("4 seconds").tag(4)
                                        Text("8 seconds").tag(8)
                                        Text("12 seconds").tag(12)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                case "grok":
                                    Picker("Aspect Ratio", selection: $grokVideoAspectRatio) {
                                        Text("16:9 (Landscape)").tag("16:9")
                                        Text("9:16 (Portrait)").tag("9:16")
                                        Text("4:3").tag("4:3")
                                        Text("3:4").tag("3:4")
                                        Text("1:1 (Square)").tag("1:1")
                                        Text("3:2").tag("3:2")
                                        Text("2:3").tag("2:3")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Picker("Resolution", selection: $grokVideoResolution) {
                                        Text("720p").tag("720p")
                                        Text("480p").tag("480p")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Picker("Duration", selection: $grokVideoDuration) {
                                        Text("5 seconds").tag(5)
                                        Text("10 seconds").tag(10)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                case "veo":
                                    Picker("Aspect Ratio", selection: $veoAspectRatio) {
                                        Text("16:9 (Landscape)").tag("16:9")
                                        Text("9:16 (Portrait)").tag("9:16")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Picker("Resolution", selection: $veoResolution) {
                                        Text("720p").tag("720p")
                                        Text("1080p").tag("1080p")
                                        Text("4K").tag("4k")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Picker("Duration", selection: $veoDuration) {
                                        Text("4 seconds").tag(4)
                                        Text("6 seconds").tag(6)
                                        Text("8 seconds").tag(8)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                default:
                                    EmptyView()
                                }
                            }
                        }
                    }

                    // Image settings (shown when an image model is selected, not video, not Draw Things)
                    if isImageModel {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "photo.artframe")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                    Text("Image Settings")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                if ModelProvider(rawValue: effectiveProvider) == .gemini {
                                    // Gemini image settings
                                    Picker("Aspect Ratio", selection: $geminiAspectRatio) {
                                        Text("1:1 (Square)").tag("1:1")
                                        Text("3:2 (Landscape)").tag("3:2")
                                        Text("2:3 (Portrait)").tag("2:3")
                                        Text("4:3").tag("4:3")
                                        Text("3:4").tag("3:4")
                                        Text("16:9 (Wide)").tag("16:9")
                                        Text("9:16 (Tall)").tag("9:16")
                                        Text("4:5").tag("4:5")
                                        Text("5:4").tag("5:4")
                                        Text("21:9 (Ultra-wide)").tag("21:9")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Picker("Image Size", selection: $geminiImageSize) {
                                        Text("512px").tag("512")
                                        Text("1K").tag("1K")
                                        Text("2K").tag("2K")
                                        Text("4K").tag("4K")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Picker("People in Images", selection: $geminiPersonGeneration) {
                                        Text("Adults Only").tag("ALLOW_ADULT")
                                        Text("Adults & Children").tag("ALLOW_ALL")
                                        Text("No People").tag("ALLOW_NONE")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else if ModelProvider(rawValue: effectiveProvider) == .grok {
                                    // Grok image settings
                                    Picker("Aspect Ratio", selection: $grokAspectRatio) {
                                        Text("Auto").tag("auto")
                                        Text("1:1 (Square)").tag("1:1")
                                        Text("16:9 (Wide)").tag("16:9")
                                        Text("9:16 (Tall)").tag("9:16")
                                        Text("4:3").tag("4:3")
                                        Text("3:4").tag("3:4")
                                        Text("3:2").tag("3:2")
                                        Text("2:3").tag("2:3")
                                        Text("2:1").tag("2:1")
                                        Text("1:2").tag("1:2")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Picker("Resolution", selection: $grokResolution) {
                                        Text("1K").tag("1k")
                                        Text("2K").tag("2k")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    // OpenAI image settings
                                    Picker("Size", selection: $imageSize) {
                                        Text("Square (1024x1024)").tag("1024x1024")
                                        Text("Landscape (1792x1024)").tag("1792x1024")
                                        Text("Portrait (1024x1792)").tag("1024x1792")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                }
                            }
                        }
                    }

                    // Draw Things settings
                    if isDrawThingsModel {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "paintbrush.pointed")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                    Text("Draw Things Settings")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                // Steps
                                VStack(spacing: 2) {
                                    HStack {
                                        Text("Steps")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text("\(Int(dtSteps))")
                                            .font(.system(.caption, design: .monospaced))
                                            .fontWeight(.medium)
                                    }
                                    Slider(value: $dtSteps, in: 1...150, step: 1)
                                        .tint(.green)
                                }

                                // Guidance Scale (CFG)
                                VStack(spacing: 2) {
                                    HStack {
                                        Text("Guidance Scale")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text(String(format: "%.1f", dtGuidanceScale))
                                            .font(.system(.caption, design: .monospaced))
                                            .fontWeight(.medium)
                                    }
                                    Slider(value: $dtGuidanceScale, in: 1...30, step: 0.5)
                                        .tint(.green)
                                }

                                // Size
                                HStack(spacing: 12) {
                                    VStack(spacing: 2) {
                                        Text("Width")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Picker("Width", selection: $dtWidth) {
                                            Text("256").tag(256.0)
                                            Text("384").tag(384.0)
                                            Text("512").tag(512.0)
                                            Text("640").tag(640.0)
                                            Text("768").tag(768.0)
                                            Text("1024").tag(1024.0)
                                        }
                                        .labelsHidden()
                                        .frame(maxWidth: .infinity)
                                    }
                                    VStack(spacing: 2) {
                                        Text("Height")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Picker("Height", selection: $dtHeight) {
                                            Text("256").tag(256.0)
                                            Text("384").tag(384.0)
                                            Text("512").tag(512.0)
                                            Text("640").tag(640.0)
                                            Text("768").tag(768.0)
                                            Text("1024").tag(1024.0)
                                        }
                                        .labelsHidden()
                                        .frame(maxWidth: .infinity)
                                    }
                                }

                                // Seed
                                HStack {
                                    Text("Seed")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    TextField("-1 = random", text: $dtSeed)
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(maxWidth: 100)
                                        .multilineTextAlignment(.trailing)
                                        #if os(iOS)
                                        .keyboardType(.numbersAndPunctuation)
                                        #endif
                                        .textFieldStyle(.roundedBorder)
                                }

                                // Sampler
                                HStack {
                                    Text("Sampler")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Picker("Sampler", selection: $dtSampler) {
                                        ForEach(DrawThingsSamplerOption.all, id: \.rawValue) { option in
                                            Text(option.name).tag(Int(option.rawValue))
                                        }
                                    }
                                    .labelsHidden()
                                }

                                // Frames — a still image unless the remote model
                                // is a video model, which the sender can't know,
                                // so it stays available and is ignored otherwise.
                                VStack(spacing: 2) {
                                    HStack {
                                        Text("Frames (video models)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text(dtNumFrames <= 1 ? "Still" : "\(Int(dtNumFrames))")
                                            .font(.system(.caption, design: .monospaced))
                                            .fontWeight(.medium)
                                    }
                                    Slider(value: $dtNumFrames, in: 1...81, step: 16)
                                        .tint(.green)
                                }
                            }
                        }
                    }

                    // Execution type
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Execution")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Picker("Type", selection: $executionType) {
                                Text("Single").tag(QueuedPrompt.ExecutionType.single)
                                Text("Repeat").tag(QueuedPrompt.ExecutionType.repeat)
                            }
                            .pickerStyle(.segmented)

                            if executionType == .repeat {
                                VStack(spacing: 4) {
                                    HStack {
                                        Text("Count")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Text("\(Int(repeatCount))")
                                            .font(.system(.body, design: .monospaced))
                                            .fontWeight(.medium)
                                            .foregroundColor(.primary)
                                    }

                                    Slider(value: $repeatCount, in: 1...1000, step: 1)
                                        .tint(.purple)
                                }
                            }

                            // Template detection info — show when prompt has template-like syntax
                            if hasTemplateSyntax {
                                Divider()

                                // Toggle to control template expansion
                                Toggle(isOn: $expandTemplate) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "sparkles")
                                            .font(.caption)
                                            .foregroundColor(expandTemplate ? .orange : .secondary)
                                        Text("Expand template")
                                            .font(.caption)
                                            .foregroundColor(expandTemplate ? .orange : .secondary)
                                    }
                                }
                                .toggleStyle(.switch)
                                .tint(.orange)

                                if expandTemplate, let permCount = templatePermutationCount {
                                    Text("\(permCount) permutations will be expanded")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    if totalExecutions > 1 && totalExecutions != permCount {
                                        Text("Total: \(totalExecutions) executions (\(permCount) x \(Int(repeatCount)))")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }

                                if !expandTemplate {
                                    Text("Template syntax will be sent as-is")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }

                            // Total execution summary for repeats without template
                            if !isTemplate && executionType == .repeat && Int(repeatCount) > 1 {
                                HStack(spacing: 6) {
                                    Image(systemName: "repeat")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                    Text("Will execute \(Int(repeatCount)) times")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.top, 4)
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Send to Remote Ari")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let videoSettings = buildVideoSettings()
                        let imageSettings = buildImageSettings()
                        let drawThingsSettings = buildDrawThingsSettings()
                        onSend(
                            selectedDeviceID,
                            executionType,
                            Int(repeatCount),
                            effectiveProvider,
                            effectiveModelID,
                            !expandTemplate,  // disableTemplate = opposite of expandTemplate
                            videoSettings,
                            imageSettings,
                            drawThingsSettings,
                            selectedWorkspacePath
                        )
                        dismiss()
                    }
                    .disabled(registry.onlineDevices.isEmpty && selectedDeviceID != nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 500)
        #endif
    }

    // MARK: - Helpers

    private func modelsForProvider(_ provider: ModelProvider) -> [String] {
        switch provider {
        case .openai: return ModelSelectionHelper.openAIModels
        case .grok: return ModelSelectionHelper.grokModels
        case .anthropic: return ModelSelectionHelper.anthropicModels
        case .gemini: return ModelSelectionHelper.geminiModels
        case .bedrock: return BedrockModelInfo.availableModels.map { $0.modelID }
        default: return []
        }
    }

    private func buildVideoSettings() -> QueuedPrompt.VideoSettings? {
        guard let vType = videoModelType else { return nil }
        switch vType {
        case "sora":
            return QueuedPrompt.VideoSettings(soraVideoSize: soraVideoSize, soraVideoDuration: soraVideoDuration)
        case "grok":
            return QueuedPrompt.VideoSettings(grokVideoAspectRatio: grokVideoAspectRatio, grokVideoResolution: grokVideoResolution, grokVideoDuration: grokVideoDuration)
        case "veo":
            return QueuedPrompt.VideoSettings(veoAspectRatio: veoAspectRatio, veoResolution: veoResolution, veoDuration: veoDuration)
        default:
            return nil
        }
    }

    private func buildImageSettings() -> QueuedPrompt.ImageSettings? {
        guard isImageModel else { return nil }
        var settings = QueuedPrompt.ImageSettings()
        let provider = ModelProvider(rawValue: effectiveProvider)
        if provider == .gemini {
            settings.geminiAspectRatio = geminiAspectRatio
            settings.geminiImageSize = geminiImageSize
            settings.geminiPersonGeneration = geminiPersonGeneration
        } else if provider == .grok {
            settings.grokAspectRatio = grokAspectRatio
            settings.grokResolution = grokResolution
        } else {
            settings.size = imageSize
        }
        return settings
    }

    private func buildDrawThingsSettings() -> QueuedPrompt.DrawThingsSettings? {
        guard isDrawThingsModel else { return nil }
        var settings = QueuedPrompt.DrawThingsSettings()
        settings.steps = Int(dtSteps)
        settings.guidanceScale = dtGuidanceScale
        if let seedVal = Int(dtSeed), seedVal != -1 {
            settings.seed = seedVal
        }
        settings.width = Int(dtWidth)
        settings.height = Int(dtHeight)
        settings.sampler = dtSampler
        if dtNumFrames > 1 {
            settings.numFrames = Int(dtNumFrames)
        }
        return settings
    }
}
