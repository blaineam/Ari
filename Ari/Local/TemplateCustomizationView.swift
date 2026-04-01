//
//  TemplateCustomizationView.swift
//  Ari
//
//  Custom template configuration for local models
//

import SwiftUI

// Wrapper for use from Model Manager with pre-filled model name
struct TemplateCustomizationViewForModel: View {
    let modelName: String
    
    var body: some View {
        TemplateCustomizationView(preSelectedModel: modelName)
    }
}

struct TemplateCustomizationView: View {
    @Environment(\.dismiss) var dismiss
    @State private var selectedModel: String = ""
    
    init(preSelectedModel: String = "") {
        _selectedModel = State(initialValue: preSelectedModel)
    }
    @State private var prefix: String = ""
    @State private var systemPrefix: String = ""
    @State private var systemSuffix: String = ""
    @State private var userPrefix: String = ""
    @State private var userSuffix: String = ""
    @State private var botPrefix: String = ""
    @State private var botSuffix: String = ""
    @State private var stopSequence: String = ""
    @State private var systemPrompt: String = ""
    @State private var imageMarker: String = ""
    @State private var showingTemplatePreview = false
    @State private var selectedTemplate = "ChatML"
    
    // Template presets - SmolVLM hidden until iOS vision is working
    var templatePresets: [String] {
        var presets = [
            "ChatML",
            "DeepSeek R1",
            "DeepSeek",
            "Qwen3",
            "Qwen3 (Thinking)",
            "Qwen3.5",
            "Qwen3.5 (Thinking)",
            "Llama",
            "Mistral",
            "Alpaca",
            "Custom"
        ]
        // Add SmolVLM only when vision is enabled
        if isLocalVisionEnabled {
            presets.insert("SmolVLM", at: 1)
        }
        return presets
    }
    
    var body: some View {
        #if os(iOS)
        NavigationView {
            Form {
                if !selectedModel.isEmpty {
                    Section("Model") {
                        HStack {
                            Text("Model:")
                                .foregroundColor(.secondary)
                            Text(selectedModel)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
                
                Section("Template Preset") {
                    Picker("Template", selection: $selectedTemplate) {
                        ForEach(templatePresets, id: \.self) { preset in
                            Text(preset).tag(preset)
                        }
                    }
                    .onChange(of: selectedTemplate) { _, newValue in
                        loadPreset(newValue)
                    }
                }
                
                Section("System Template") {
                    TextField("System Prefix", text: $systemPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("System Suffix", text: $systemSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("User Template") {
                    TextField("User Prefix", text: $userPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("User Suffix", text: $userSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("Assistant Template") {
                    TextField("Bot Prefix", text: $botPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("Bot Suffix", text: $botSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("Additional Settings") {
                    TextField("Global Prefix", text: $prefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("Stop Sequence", text: $stopSequence)
                        .font(.system(.body, design: .monospaced))
                    TextField("System Prompt", text: $systemPrompt, axis: .vertical)
                        .lineLimit(3...10)
                }

                if isLocalVisionEnabled {
                    Section("Vision/Image Settings") {
                        TextField("Image Marker", text: $imageMarker, axis: .vertical)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(2...5)
                        Text("Use {prompt} as placeholder for user input. Example: <image>\\n{prompt}")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Button("Preview Template") {
                        showingTemplatePreview = true
                    }

                    Button("Reset to Default") {
                        resetToDefault()
                    }
                    .foregroundColor(.orange)
                }
            }
            .navigationTitle("Template Customization")
            .navigationBarItems(
                leading: Button("Cancel") {
                    dismiss()
                },
                trailing: Button("Save") {
                    saveTemplate()
                    dismiss()
                }
            )
            .sheet(isPresented: $showingTemplatePreview) {
                #if os(iOS)
                NavigationView {
                    TemplatePreviewView(
                        prefix: prefix,
                        systemPrefix: systemPrefix,
                        systemSuffix: systemSuffix,
                        userPrefix: userPrefix,
                        userSuffix: userSuffix,
                        botPrefix: botPrefix,
                        botSuffix: botSuffix,
                        stopSequence: stopSequence
                    )
                }
                .navigationViewStyle(StackNavigationViewStyle())
                #else
                TemplatePreviewView(
                    prefix: prefix,
                    systemPrefix: systemPrefix,
                    systemSuffix: systemSuffix,
                    userPrefix: userPrefix,
                    userSuffix: userSuffix,
                    botPrefix: botPrefix,
                    botSuffix: botSuffix,
                    stopSequence: stopSequence
                )
                #endif
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            loadExistingTemplate()
        }
        #else
        VStack(spacing: 0) {
            // Title bar for macOS
            HStack {
                Text("Template Customization")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.plain)
                Button("Save") {
                    saveTemplate()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 15)
            .padding(.top, 15)
            .padding(.bottom, 8)

            ScrollView {
            Form {
                if !selectedModel.isEmpty {
                    Section("Model") {
                        HStack {
                            Text("Model:")
                                .foregroundColor(.secondary)
                            Text(selectedModel)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
                
                Section("Template Preset") {
                    Picker("Template", selection: $selectedTemplate) {
                        ForEach(templatePresets, id: \.self) { preset in
                            Text(preset).tag(preset)
                        }
                    }
                    .onChange(of: selectedTemplate) { _, newValue in
                        loadPreset(newValue)
                    }
                }
                
                Section("System Template") {
                    TextField("System Prefix", text: $systemPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("System Suffix", text: $systemSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("User Template") {
                    TextField("User Prefix", text: $userPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("User Suffix", text: $userSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("Assistant Template") {
                    TextField("Bot Prefix", text: $botPrefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("Bot Suffix", text: $botSuffix)
                        .font(.system(.body, design: .monospaced))
                }
                
                Section("Additional Settings") {
                    TextField("Global Prefix", text: $prefix)
                        .font(.system(.body, design: .monospaced))
                    TextField("Stop Sequence", text: $stopSequence)
                        .font(.system(.body, design: .monospaced))
                    TextField("System Prompt", text: $systemPrompt, axis: .vertical)
                        .lineLimit(3...10)
                }

                if isLocalVisionEnabled {
                    Section("Vision/Image Settings") {
                        TextField("Image Marker", text: $imageMarker, axis: .vertical)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(2...5)
                        Text("Use {prompt} as placeholder for user input. Example: <image>\\n{prompt}")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Button("Preview Template") {
                        showingTemplatePreview = true
                    }

                    Button("Reset to Default") {
                        resetToDefault()
                    }
                    .foregroundColor(.orange)
                }
            }
            .padding(.horizontal, 15)
            } // ScrollView
            .sheet(isPresented: $showingTemplatePreview) {
                TemplatePreviewView(
                    prefix: prefix,
                    systemPrefix: systemPrefix,
                    systemSuffix: systemSuffix,
                    userPrefix: userPrefix,
                    userSuffix: userSuffix,
                    botPrefix: botPrefix,
                    botSuffix: botSuffix,
                    stopSequence: stopSequence
                )
            }
        }
        .frame(minWidth: 600, idealWidth: 650, minHeight: 600, idealHeight: 700)
        .onAppear {
            loadExistingTemplate()
        }
        #endif
    }
    
    private func loadPreset(_ preset: String) {
        switch preset {
        case "ChatML":
            systemPrefix = "<|im_start|>system\n"
            systemSuffix = "<|im_end|>\n"
            userPrefix = "<|im_start|>user\n"
            userSuffix = "<|im_end|>\n"
            botPrefix = "<|im_start|>assistant\n"
            botSuffix = "<|im_end|>\n"
            stopSequence = "<|im_end|>"
            prefix = ""
            imageMarker = ""

        case "SmolVLM":
            // IDEFICS-3 format used by SmolVLM
            systemPrefix = ""
            systemSuffix = ""
            userPrefix = "<|im_start|>User: "
            userSuffix = "<end_of_utterance>\n"
            botPrefix = "<|im_start|>Assistant:"
            botSuffix = "<end_of_utterance>\n"
            stopSequence = "<end_of_utterance>"
            prefix = ""
            imageMarker = "<image>{prompt}"

        case "DeepSeek R1":
            systemPrefix = "<｜begin▁of▁sentence｜>"
            systemSuffix = "\n\n"
            userPrefix = "<｜User｜>"
            userSuffix = "\n\n"
            botPrefix = "<｜Assistant｜><｜thinking｜>\n"
            botSuffix = "<｜/thinking｜>\n\n"
            stopSequence = "<｜end▁of▁sentence｜>"
            prefix = ""
            
        case "DeepSeek":
            systemPrefix = "<｜begin▁of▁sentence｜>"
            systemSuffix = "\n\n"
            userPrefix = "User: "
            userSuffix = "\n\n"
            botPrefix = "Assistant:"
            botSuffix = "\n\n"
            stopSequence = "<｜end▁of▁sentence｜>"
            prefix = ""
            
        case "Qwen3":
            systemPrefix = "<|im_start|>system\n"
            systemSuffix = "<|im_end|>\n"
            userPrefix = "<|im_start|>user\n"
            userSuffix = " /no_think<|im_end|>\n"
            botPrefix = "<|im_start|>assistant\n"
            botSuffix = ""
            stopSequence = "<|im_end|>"
            prefix = ""
            
        case "Qwen3 (Thinking)":
            systemPrefix = "<|im_start|>system\n"
            systemSuffix = "<|im_end|>\n"
            userPrefix = "<|im_start|>user\n"
            userSuffix = " /think<|im_end|>\n"
            botPrefix = "<|im_start|>assistant\n"
            botSuffix = ""
            stopSequence = "<|im_end|>"
            prefix = ""

        case "Qwen3.5":
            systemPrefix = "<|im_start|>system\n"
            systemSuffix = "<|im_end|>\n"
            userPrefix = "<|im_start|>user\n"
            userSuffix = " /no_think<|im_end|>\n"
            botPrefix = "<|im_start|>assistant\n"
            botSuffix = ""
            stopSequence = "<|im_end|>"
            prefix = ""

        case "Qwen3.5 (Thinking)":
            systemPrefix = "<|im_start|>system\n"
            systemSuffix = "<|im_end|>\n"
            userPrefix = "<|im_start|>user\n"
            userSuffix = " /think<|im_end|>\n"
            botPrefix = "<|im_start|>assistant\n"
            botSuffix = ""
            stopSequence = "<|im_end|>"
            prefix = ""

        case "Llama":
            prefix = "[INST] "
            systemPrefix = "<<SYS>>\n"
            systemSuffix = "\n<</SYS>>\n\n"
            userPrefix = ""
            userSuffix = " [/INST]"
            botPrefix = " "
            botSuffix = "</s><s>[INST] "
            stopSequence = "</s>"
            
        case "Mistral":
            systemPrefix = ""
            systemSuffix = ""
            userPrefix = "[INST] "
            userSuffix = " [/INST]"
            botPrefix = ""
            botSuffix = "</s> "
            stopSequence = "</s>"
            prefix = ""
            
        case "Alpaca":
            systemPrefix = ""
            systemSuffix = "\n\n"
            userPrefix = "### Instruction:\n"
            userSuffix = "\n\n"
            botPrefix = "### Response:\n"
            botSuffix = "\n\n"
            stopSequence = "###"
            prefix = ""
            
        default:
            break
        }
    }
    
    private func loadExistingTemplate() {
        guard !selectedModel.isEmpty,
              let data = UserDefaults.standard.data(forKey: "CustomTemplate_\(selectedModel.lowercased())"),
              let template = try? JSONDecoder().decode(CustomTemplate.self, from: data) else {
            // No custom template found, load default
            loadPreset("ChatML")
            return
        }
        
        prefix = template.prefix
        systemPrefix = template.systemPrefix
        systemSuffix = template.systemSuffix
        userPrefix = template.userPrefix
        userSuffix = template.userSuffix
        botPrefix = template.botPrefix
        botSuffix = template.botSuffix
        stopSequence = template.stopSequence ?? ""
        systemPrompt = template.systemPrompt ?? ""
        imageMarker = template.imageMarker ?? ""
        
        // Try to detect which preset matches the loaded template
        if isMatchingTemplate(preset: "ChatML") {
            selectedTemplate = "ChatML"
        } else if isMatchingTemplate(preset: "SmolVLM") {
            selectedTemplate = "SmolVLM"
        } else if isMatchingTemplate(preset: "DeepSeek R1") {
            selectedTemplate = "DeepSeek R1"
        } else if isMatchingTemplate(preset: "DeepSeek") {
            selectedTemplate = "DeepSeek"
        } else if isMatchingTemplate(preset: "Qwen3") {
            selectedTemplate = "Qwen3"
        } else if isMatchingTemplate(preset: "Qwen3 (Thinking)") {
            selectedTemplate = "Qwen3 (Thinking)"
        } else if isMatchingTemplate(preset: "Qwen3.5") {
            selectedTemplate = "Qwen3.5"
        } else if isMatchingTemplate(preset: "Qwen3.5 (Thinking)") {
            selectedTemplate = "Qwen3.5 (Thinking)"
        } else if isMatchingTemplate(preset: "Llama") {
            selectedTemplate = "Llama"
        } else if isMatchingTemplate(preset: "Mistral") {
            selectedTemplate = "Mistral"
        } else if isMatchingTemplate(preset: "Alpaca") {
            selectedTemplate = "Alpaca"
        } else {
            selectedTemplate = "Custom"
        }
    }
    
    private func isMatchingTemplate(preset: String) -> Bool {
        // Store current values
        let currentPrefix = prefix
        let currentSystemPrefix = systemPrefix
        let currentSystemSuffix = systemSuffix
        let currentUserPrefix = userPrefix
        let currentUserSuffix = userSuffix
        let currentBotPrefix = botPrefix
        let currentBotSuffix = botSuffix
        let currentStopSequence = stopSequence
        
        // Load the preset to compare
        loadPreset(preset)
        
        // Check if they match
        let matches = prefix == currentPrefix &&
                     systemPrefix == currentSystemPrefix &&
                     systemSuffix == currentSystemSuffix &&
                     userPrefix == currentUserPrefix &&
                     userSuffix == currentUserSuffix &&
                     botPrefix == currentBotPrefix &&
                     botSuffix == currentBotSuffix &&
                     stopSequence == currentStopSequence
        
        // Restore current values
        prefix = currentPrefix
        systemPrefix = currentSystemPrefix
        systemSuffix = currentSystemSuffix
        userPrefix = currentUserPrefix
        userSuffix = currentUserSuffix
        botPrefix = currentBotPrefix
        botSuffix = currentBotSuffix
        stopSequence = currentStopSequence
        
        return matches
    }
    
    private func saveTemplate() {
        guard !selectedModel.isEmpty else { return }

        let template = CustomTemplate(
            prefix: prefix,
            systemPrefix: systemPrefix,
            systemSuffix: systemSuffix,
            userPrefix: userPrefix,
            userSuffix: userSuffix,
            botPrefix: botPrefix,
            botSuffix: botSuffix,
            stopSequence: stopSequence.isEmpty ? nil : stopSequence,
            systemPrompt: systemPrompt.isEmpty ? nil : systemPrompt,
            imageMarker: imageMarker.isEmpty ? nil : imageMarker
        )

        if let data = try? JSONEncoder().encode(template) {
            UserDefaults.standard.set(data, forKey: "CustomTemplate_\(selectedModel.lowercased())")
        }
    }
    
    private func resetToDefault() {
        // Remove custom template for this model
        if !selectedModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "CustomTemplate_\(selectedModel.lowercased())")
        }

        // Reset all fields
        prefix = ""
        systemPrefix = ""
        systemSuffix = ""
        userPrefix = ""
        userSuffix = ""
        botPrefix = ""
        botSuffix = ""
        stopSequence = ""
        systemPrompt = ""
        imageMarker = ""
        selectedTemplate = "ChatML"
        loadPreset("ChatML")
    }
}

struct TemplatePreviewView: View {
    let prefix: String
    let systemPrefix: String
    let systemSuffix: String
    let userPrefix: String
    let userSuffix: String
    let botPrefix: String
    let botSuffix: String
    let stopSequence: String
    
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Template Preview")
                    .font(.headline)
                Spacer()
                #if os(macOS)
                Button("Done") {
                    dismiss()
                }
                #endif
            }
            
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("This is how your conversation will be formatted:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    Text(generatePreview())
                        .font(.system(.body, design: .monospaced))
                        .padding()
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(8)
                        .textSelection(.enabled)
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 600, idealWidth: 700, maxWidth: 800, minHeight: 400, idealHeight: 500, maxHeight: 600)
        #else
        .navigationTitle("Preview")
        .navigationBarItems(trailing: Button("Done") {
            dismiss()
        })
        #endif
    }
    
    private func generatePreview() -> String {
        var preview = prefix
        
        // System message
        if !systemPrefix.isEmpty || !systemSuffix.isEmpty {
            preview += systemPrefix
            preview += "You are a helpful assistant."
            preview += systemSuffix
        }
        
        // User message
        preview += userPrefix
        preview += "Hello, how are you?"
        preview += userSuffix
        
        // Bot response
        preview += botPrefix
        preview += "I'm doing well, thank you! How can I help you today?"
        preview += botSuffix
        
        // Stop sequence indicator
        if !stopSequence.isEmpty {
            preview += "\n[Stop sequence: \(stopSequence)]"
        }
        
        return preview
    }
}

// MARK: - Template Auto-Assignment

struct TemplateAutoAssignment {
    /// Automatically assigns the appropriate template for a model based on its name
    /// Called after downloading a model
    static func assignTemplateIfNeeded(forModel modelName: String) {
        let lowercasedName = modelName.lowercased()

        // Check if a template already exists
        let key = "CustomTemplate_\(lowercasedName)"
        if UserDefaults.standard.data(forKey: key) != nil {
            // Template already exists, don't overwrite
            return
        }

        // Determine which template to use based on model name
        var template: CustomTemplate?

        if lowercasedName.contains("smolvlm") {
            // SmolVLM uses IDEFICS-3 format
            template = CustomTemplate(
                prefix: "",
                systemPrefix: "",
                systemSuffix: "",
                userPrefix: "<|im_start|>User: ",
                userSuffix: "<end_of_utterance>\n",
                botPrefix: "<|im_start|>Assistant:",
                botSuffix: "<end_of_utterance>\n",
                stopSequence: "<end_of_utterance>",
                systemPrompt: nil,
                imageMarker: "<image>{prompt}"
            )
            print("📝 Auto-assigned SmolVLM template for: \(modelName)")
        } else if lowercasedName.contains("deepseek-r1") || lowercasedName.contains("deepseek_r1") {
            // DeepSeek R1 with thinking
            template = CustomTemplate(
                prefix: "",
                systemPrefix: "<｜begin▁of▁sentence｜>",
                systemSuffix: "\n\n",
                userPrefix: "<｜User｜>",
                userSuffix: "\n\n",
                botPrefix: "<｜Assistant｜><｜thinking｜>\n",
                botSuffix: "<｜/thinking｜>\n\n",
                stopSequence: "<｜end▁of▁sentence｜>",
                systemPrompt: nil,
                imageMarker: nil
            )
            print("📝 Auto-assigned DeepSeek R1 template for: \(modelName)")
        } else if lowercasedName.contains("qwen") && lowercasedName.contains("think") {
            // Qwen with thinking
            template = CustomTemplate(
                prefix: "",
                systemPrefix: "<|im_start|>system\n",
                systemSuffix: "<|im_end|>\n",
                userPrefix: "<|im_start|>user\n",
                userSuffix: " /think<|im_end|>\n",
                botPrefix: "<|im_start|>assistant\n",
                botSuffix: "",
                stopSequence: "<|im_end|>",
                systemPrompt: nil,
                imageMarker: nil
            )
            print("📝 Auto-assigned Qwen3 Thinking template for: \(modelName)")
        }
        // Other models use ChatML by default which is handled by LLM.swift

        // Save the template if one was determined
        if let template = template,
           let data = try? JSONEncoder().encode(template) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

#Preview {
    TemplateCustomizationView()
}
