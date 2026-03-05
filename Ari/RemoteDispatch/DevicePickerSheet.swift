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
    let onSend: (String?, QueuedPrompt.ExecutionType, Int, String, String, Bool, QueuedPrompt.VideoSettings?) -> Void
    // (deviceID, executionType, repeatCount, modelProvider, modelID, disableTemplate, videoSettings)

    @State private var selectedDeviceID: String? = nil
    @State private var executionType: QueuedPrompt.ExecutionType = .single
    @State private var repeatCount: Double = 1
    @State private var overrideModelID: String? = nil  // nil = use sender's model
    @State private var overrideProvider: ModelProvider? = nil  // nil = use sender's provider
    @State private var expandTemplate: Bool = true  // true = expand template permutations

    // Video generation settings
    @State private var soraVideoSize = "1280x720"
    @State private var soraVideoDuration = 8
    @State private var grokVideoAspectRatio = "16:9"
    @State private var grokVideoResolution = "720p"
    @State private var grokVideoDuration = 5
    @State private var veoAspectRatio = "16:9"
    @State private var veoResolution = "720p"
    @State private var veoDuration = 8

    // Template detection
    private var isTemplate: Bool {
        expandTemplate && PromptTemplateParser.isTemplatedPrompt(prompt)
    }

    private var templatePermutationCount: Int? {
        guard isTemplate else { return nil }
        let template = PromptTemplateParser.extractTemplate(prompt)
        if let permutations = try? PromptTemplateParser.generatePermutations(template) {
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
            if overrideProv == .ollama || overrideProv == .drawThings {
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
        if provider == .grok && model == "grok-imagine-video" { return "grok" }
        if provider == .gemini && model.starts(with: "veo-") { return "veo" }
        return nil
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
                        // Reset model override when device changes
                        clearOverride()
                    }

                    // Model selection
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text("Model")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Image(systemName: "cpu")
                                    .font(.caption)
                                    .foregroundColor(.accentColor)
                                Text(effectiveModelName)
                                    .font(.caption)
                                    .fontWeight(.medium)
                            }

                            // Show override options when a specific device is selected
                            if selectedDeviceID != nil && (!remoteAvailableModels.isEmpty || !remoteAvailableCloudProviders.isEmpty || !remoteAvailableOllamaModels.isEmpty || !remoteAvailableDrawThingsModels.isEmpty) {
                                Divider()

                                // Default: use sender's model
                                Button(action: { clearOverride() }) {
                                    HStack {
                                        Image(systemName: !hasOverride ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(!hasOverride ? .accentColor : .secondary)
                                            .font(.system(size: 14))
                                        Text("Use sender's model (\(modelName))")
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)

                                // Cloud provider sections
                                ForEach(remoteAvailableCloudProviders, id: \.self) { provider in
                                    let models = modelsForProvider(provider)
                                    if !models.isEmpty {
                                        Text(provider.rawValue)
                                            .font(.caption2)
                                            .fontWeight(.semibold)
                                            .foregroundColor(.secondary)
                                            .padding(.top, 4)

                                        ForEach(models, id: \.self) { model in
                                            Button(action: { selectOverride(provider: provider, model: model) }) {
                                                HStack {
                                                    Image(systemName: isSelected(provider: provider, model: model) ? "checkmark.circle.fill" : "circle")
                                                        .foregroundColor(isSelected(provider: provider, model: model) ? .accentColor : .secondary)
                                                        .font(.system(size: 14))
                                                    Text(ModelSelectionHelper.getDisplayName(for: model, provider: provider))
                                                        .font(.caption)
                                                        .foregroundColor(.primary)
                                                    Spacer()
                                                }
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }

                                // Ollama models section
                                if !remoteAvailableOllamaModels.isEmpty {
                                    Text("Ollama")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.secondary)
                                        .padding(.top, 4)

                                    ForEach(remoteAvailableOllamaModels, id: \.self) { model in
                                        Button(action: { selectOverride(provider: .ollama, model: model) }) {
                                            HStack {
                                                Image(systemName: isSelected(provider: .ollama, model: model) ? "checkmark.circle.fill" : "circle")
                                                    .foregroundColor(isSelected(provider: .ollama, model: model) ? .accentColor : .secondary)
                                                    .font(.system(size: 14))
                                                Text(model)
                                                    .font(.caption)
                                                    .foregroundColor(.primary)
                                                Spacer()
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                // Draw Things models section
                                if !remoteAvailableDrawThingsModels.isEmpty {
                                    Text("Draw Things")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.secondary)
                                        .padding(.top, 4)

                                    ForEach(remoteAvailableDrawThingsModels, id: \.self) { model in
                                        Button(action: { selectOverride(provider: .drawThings, model: model) }) {
                                            HStack {
                                                Image(systemName: isSelected(provider: .drawThings, model: model) ? "checkmark.circle.fill" : "circle")
                                                    .foregroundColor(isSelected(provider: .drawThings, model: model) ? .accentColor : .secondary)
                                                    .font(.system(size: 14))
                                                Text(model)
                                                    .font(.caption)
                                                    .foregroundColor(.primary)
                                                Spacer()
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                // Local models section
                                if !remoteAvailableModels.isEmpty {
                                    Text("Local Models")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.secondary)
                                        .padding(.top, 4)

                                    ForEach(remoteAvailableModels, id: \.self) { model in
                                        Button(action: { selectOverride(provider: .local, model: model) }) {
                                            HStack {
                                                Image(systemName: isSelected(provider: .local, model: model) ? "checkmark.circle.fill" : "circle")
                                                    .foregroundColor(isSelected(provider: .local, model: model) ? .accentColor : .secondary)
                                                    .font(.system(size: 14))
                                                Text(model.replacingOccurrences(of: ".gguf", with: ""))
                                                    .font(.caption)
                                                    .foregroundColor(.primary)
                                                Spacer()
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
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
                                    Picker("Duration", selection: $soraVideoDuration) {
                                        Text("4 seconds").tag(4)
                                        Text("8 seconds").tag(8)
                                        Text("12 seconds").tag(12)
                                    }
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
                                    Picker("Resolution", selection: $grokVideoResolution) {
                                        Text("720p").tag("720p")
                                        Text("480p").tag("480p")
                                    }
                                    Picker("Duration", selection: $grokVideoDuration) {
                                        Text("5 seconds").tag(5)
                                        Text("10 seconds").tag(10)
                                    }
                                case "veo":
                                    Picker("Aspect Ratio", selection: $veoAspectRatio) {
                                        Text("16:9 (Landscape)").tag("16:9")
                                        Text("9:16 (Portrait)").tag("9:16")
                                    }
                                    Picker("Resolution", selection: $veoResolution) {
                                        Text("720p").tag("720p")
                                        Text("1080p").tag("1080p")
                                        Text("4K").tag("4k")
                                    }
                                    Picker("Duration", selection: $veoDuration) {
                                        Text("4 seconds").tag(4)
                                        Text("6 seconds").tag(6)
                                        Text("8 seconds").tag(8)
                                    }
                                default:
                                    EmptyView()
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

                            // Template detection info
                            if PromptTemplateParser.isTemplatedPrompt(prompt) {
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
                        onSend(
                            selectedDeviceID,
                            executionType,
                            Int(repeatCount),
                            effectiveProvider,
                            effectiveModelID,
                            !expandTemplate,  // disableTemplate = opposite of expandTemplate
                            videoSettings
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
}
