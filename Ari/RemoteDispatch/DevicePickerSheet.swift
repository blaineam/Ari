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
    let onSend: (String?, QueuedPrompt.ExecutionType, Int, String, String, Bool) -> Void
    // (deviceID, executionType, repeatCount, modelProvider, modelID, disableTemplate)

    @State private var selectedDeviceID: String? = nil
    @State private var executionType: QueuedPrompt.ExecutionType = .single
    @State private var repeatCount: Double = 1
    @State private var overrideModelID: String? = nil  // nil = use sender's model
    @State private var expandTemplate: Bool = true  // true = expand template permutations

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

    /// Available local models on the selected remote device
    private var remoteAvailableModels: [String] {
        guard let deviceID = selectedDeviceID,
              let device = registry.registeredDevices.first(where: { $0.id == deviceID }),
              let models = device.capabilities.availableLocalModels else {
            return []
        }
        return models
    }

    /// The effective model ID to send (override or original)
    private var effectiveModelID: String {
        overrideModelID ?? modelID
    }

    /// The effective provider (if overriding with a local model, provider becomes "Local")
    private var effectiveProvider: String {
        if overrideModelID != nil {
            return ModelProvider.local.rawValue
        }
        return modelProvider
    }

    /// Display name for the effective model
    private var effectiveModelName: String {
        if let override = overrideModelID {
            // Strip .gguf extension for display
            return override.replacingOccurrences(of: ".gguf", with: "")
        }
        return modelName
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
                        overrideModelID = nil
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

                            // Show remote device's available models for override
                            if !remoteAvailableModels.isEmpty {
                                Divider()
                                Text("Remote device models")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)

                                // Option to use sender's model (default)
                                Button(action: { overrideModelID = nil }) {
                                    HStack {
                                        Image(systemName: overrideModelID == nil ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(overrideModelID == nil ? .accentColor : .secondary)
                                            .font(.system(size: 14))
                                        Text("Use sender's model (\(modelName))")
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)

                                // Available remote models
                                ForEach(remoteAvailableModels, id: \.self) { model in
                                    Button(action: { overrideModelID = model }) {
                                        HStack {
                                            Image(systemName: overrideModelID == model ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(overrideModelID == model ? .accentColor : .secondary)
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
                        onSend(
                            selectedDeviceID,
                            executionType,
                            Int(repeatCount),
                            effectiveProvider,
                            effectiveModelID,
                            !expandTemplate  // disableTemplate = opposite of expandTemplate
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
}
