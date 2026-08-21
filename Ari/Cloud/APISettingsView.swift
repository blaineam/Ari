//
//  APISettingsView.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import SwiftUI
import MillerKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct APISettingsView: View {
    var body: some View {
        #if os(macOS)
        APISettingsViewMacOS()
        #else
        APISettingsViewiOS()
        #endif
    }
}

struct APISettingsViewiOS: View {
    @Environment(\.dismiss) var dismiss
    @State private var openAIKey = ""
    @State private var grokKey = ""
    @State private var anthropicKey = ""
    @State private var geminiKey = ""
    @AppStorage("Ollama_Base_URL") private var ollamaURL = "http://localhost:11434"
    @AppStorage("SelectedOllamaModel") private var selectedOllamaModel = ""

    @State private var showOpenAIKey = false
    @State private var showGrokKey = false
    @State private var showAnthropicKey = false
    @State private var showGeminiKey = false
    @State private var availableOllamaModels: [String] = []
    @State private var availableDrawThingsModels: [String] = []
    @State private var selectedDrawThingsModel = ""
    @State private var isLoadingOllamaModels = false
    @State private var isLoadingDrawThingsModels = false
    @State private var ollamaCheckError: String? = nil
    @State private var ollamaCheckSucceeded: Bool = false
    @State private var drawThingsCheckError: String? = nil
    @State private var drawThingsCheckSucceeded: Bool = false

    // Custom OpenAI-compatible endpoint (LM Studio, vLLM, llama.cpp, LiteLLM, …)
    @AppStorage(CustomEndpointSettings.baseURLKey) private var customEndpointURL = ""
    @AppStorage(CustomEndpointSettings.selectedModelKey) private var selectedCustomEndpointModel = ""
    @AppStorage(CustomEndpointSettings.labelKey) private var customEndpointLabel = ""
    @AppStorage(CustomEndpointSettings.nativeToolsKey) private var customEndpointNativeTools = true
    @State private var customEndpointKey = ""
    @State private var showCustomEndpointKey = false
    @State private var availableCustomEndpointModels: [String] = []
    @State private var isLoadingCustomEndpointModels = false
    @State private var customEndpointCheckError: String? = nil
    @State private var customEndpointCheckSucceeded: Bool = false

    // AWS Bedrock
    @State private var bedrockAccessKeyID = ""
    @State private var bedrockSecretAccessKey = ""
    @State private var bedrockSessionToken = ""
    @State private var bedrockAPIKey = ""
    @State private var showBedrockAccessKey = false
    @State private var showBedrockSecretKey = false
    @State private var showBedrockAPIKey = false
    @AppStorage("SelectedBedrockRegion") private var selectedBedrockRegion: String = "us-east-1"
    @AppStorage("SelectedBedrockModel") private var selectedBedrockModel: String = "anthropic.claude-sonnet-4-6-v1:0"
    @AppStorage("BedrockUseFIPS") private var bedrockUseFIPS: Bool = false
    @AppStorage("BedrockAuthMode") private var bedrockAuthMode: String = "iam"

    // Fortress Mode
    @ObservedObject private var fortressMode = FortressMode.shared
    @AppStorage("FortressMode_Enabled") private var fortressModeEnabled: Bool = false
    @AppStorage("FortressMode_GovCloudOnly") private var fortressModeGovCloudOnly: Bool = false

    // Validation state
    @State private var openAIKeyValid: Bool? = nil
    @State private var grokKeyValid: Bool? = nil
    @State private var anthropicKeyValid: Bool? = nil
    @State private var geminiKeyValid: Bool? = nil
    @State private var bedrockCredsValid: Bool? = nil
    @State private var isValidatingOpenAI = false
    @State private var isValidatingGrok = false
    @State private var isValidatingAnthropic = false
    @State private var isValidatingGemini = false
    @State private var isValidatingBedrock = false

    var body: some View {
        NavigationView {
            Form {
                Text("Use this page to enter your own API Credentials for your own AI Provider Accounts. Ari Helper does not collect any data from you. Using cloud and networked models makes connections to these services directly. Using this feature does not unlock any additional functionality that cannot be achieved with free and open source models through local, Ollama, or Draw Things models.")
                AppleIntelligenceSettingsSection()
                Section(header:
                    HStack {
                        Image(systemName: "brain.head.profile")
                            .foregroundColor(.green)
                        Text("OpenAI")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Access GPT-5, GPT Image, and Sora models")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundColor(.green)
                                .frame(width: 20)
                            
                            if showOpenAIKey {
                                TextField("Enter your API key", text: $openAIKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            } else {
                                SecureField("Enter your API key", text: $openAIKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }
                            
                            Button(action: { showOpenAIKey.toggle() }) {
                                Image(systemName: showOpenAIKey ? "eye.slash.fill" : "eye.fill")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        
                        if !openAIKey.isEmpty {
                            HStack {
                                if isValidatingOpenAI {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Text("Validating...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else if let valid = openAIKeyValid {
                                    Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundColor(valid ? .green : .red)
                                    Text(valid ? "API key valid" : "API key invalid")
                                        .font(.caption)
                                        .foregroundColor(valid ? .green : .red)
                                } else {
                                    Image(systemName: "questionmark.circle.fill")
                                        .foregroundColor(.yellow)
                                    Text("API key entered - tap to validate")
                                        .font(.caption)
                                        .foregroundColor(.yellow)
                                }
                            }
                            .onTapGesture {
                                Task {
                                    isValidatingOpenAI = true
                                    openAIKeyValid = await CloudModelClient().validateOpenAIKey(openAIKey)
                                    isValidatingOpenAI = false
                                }
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://platform.openai.com/api-keys") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.green)
                                Text("Get API Key")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                
                Section(header: 
                    HStack {
                        Image(systemName: "bolt.fill")
                            .foregroundColor(.purple)
                        Text("Grok (X.AI)")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Access Grok models with SuperGrok (subscription) or a console API key")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        GrokSuperGrokAuthSection()

                        Divider()

                        Text("Console API key (optional fallback)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundColor(.purple)
                                .frame(width: 20)
                            
                            if showGrokKey {
                                TextField("Enter your API key", text: $grokKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            } else {
                                SecureField("Enter your API key", text: $grokKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }
                            
                            Button(action: { showGrokKey.toggle() }) {
                                Image(systemName: showGrokKey ? "eye.slash.fill" : "eye.fill")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        
                        if !grokKey.isEmpty {
                            HStack {
                                if isValidatingGrok {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Text("Validating...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else if let valid = grokKeyValid {
                                    Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundColor(valid ? .green : .red)
                                    Text(valid ? "API key valid" : "API key invalid")
                                        .font(.caption)
                                        .foregroundColor(valid ? .green : .red)
                                } else {
                                    Image(systemName: "questionmark.circle.fill")
                                        .foregroundColor(.yellow)
                                    Text("API key entered - tap to validate")
                                        .font(.caption)
                                        .foregroundColor(.yellow)
                                }
                            }
                            .onTapGesture {
                                Task {
                                    isValidatingGrok = true
                                    grokKeyValid = await CloudModelClient().validateGrokKey(grokKey)
                                    isValidatingGrok = false
                                }
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://console.x.ai") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.purple)
                                Text("Get API Key")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                
                Section(header: 
                    HStack {
                        Image(systemName: "person.crop.circle.fill")
                            .foregroundColor(.orange)
                        Text("Anthropic")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Access Claude models for thoughtful conversations")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundColor(.orange)
                                .frame(width: 20)
                            
                            if showAnthropicKey {
                                TextField("Enter your API key", text: $anthropicKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            } else {
                                SecureField("Enter your API key", text: $anthropicKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }
                            
                            Button(action: { showAnthropicKey.toggle() }) {
                                Image(systemName: showAnthropicKey ? "eye.slash.fill" : "eye.fill")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        
                        if !anthropicKey.isEmpty {
                            HStack {
                                if isValidatingAnthropic {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Text("Validating...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else if let valid = anthropicKeyValid {
                                    Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundColor(valid ? .green : .red)
                                    Text(valid ? "API key valid" : "API key invalid")
                                        .font(.caption)
                                        .foregroundColor(valid ? .green : .red)
                                } else {
                                    Image(systemName: "questionmark.circle.fill")
                                        .foregroundColor(.yellow)
                                    Text("API key entered - tap to validate")
                                        .font(.caption)
                                        .foregroundColor(.yellow)
                                }
                            }
                            .onTapGesture {
                                Task {
                                    isValidatingAnthropic = true
                                    anthropicKeyValid = await CloudModelClient().validateAnthropicKey(anthropicKey)
                                    isValidatingAnthropic = false
                                }
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://console.anthropic.com/account/keys") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.orange)
                                Text("Get API Key")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }

                Section(header:
                    HStack {
                        Image(systemName: "sparkles")
                            .foregroundColor(.blue)
                        Text("Google Gemini")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Access Gemini models with multimodal capabilities")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundColor(.blue)
                                .frame(width: 20)

                            if showGeminiKey {
                                TextField("Enter your API key", text: $geminiKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            } else {
                                SecureField("Enter your API key", text: $geminiKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }

                            Button(action: { showGeminiKey.toggle() }) {
                                Image(systemName: showGeminiKey ? "eye.slash.fill" : "eye.fill")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }

                        if !geminiKey.isEmpty {
                            HStack {
                                if isValidatingGemini {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Text("Validating...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else if let valid = geminiKeyValid {
                                    Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundColor(valid ? .green : .red)
                                    Text(valid ? "API key valid" : "API key invalid")
                                        .font(.caption)
                                        .foregroundColor(valid ? .green : .red)
                                } else {
                                    Image(systemName: "questionmark.circle.fill")
                                        .foregroundColor(.yellow)
                                    Text("API key entered - tap to validate")
                                        .font(.caption)
                                        .foregroundColor(.yellow)
                                }
                            }
                            .onTapGesture {
                                Task {
                                    isValidatingGemini = true
                                    geminiKeyValid = await CloudModelClient().validateGeminiKey(geminiKey)
                                    isValidatingGemini = false
                                }
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://aistudio.google.com/apikey") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.blue)
                                Text("Get API Key")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }

                Section(header:
                    HStack {
                        Image(systemName: "server.rack")
                            .foregroundColor(.blue)
                        Text("Ollama")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Connect to self-hosted models running locally")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Image(systemName: "network")
                                .foregroundColor(.blue)
                                .frame(width: 20)
                            
                            TextField("http://localhost:11434", text: $ollamaURL)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                #if os(iOS)
                                .autocapitalization(.none)
                                #endif
                                .disableAutocorrection(true)
                        }
                        
                        if isLoadingOllamaModels {
                            HStack {
                                ProgressView()
                                    .scaleEffect(0.8)
                                Text("Checking connection...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else if !availableOllamaModels.isEmpty {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected - \(availableOllamaModels.count) models available")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        } else if ollamaCheckSucceeded {
                            HStack(alignment: .top) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected — no models found. Run `ollama pull <model>` on your server to add one.")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        } else if let err = ollamaCheckError {
                            HStack(alignment: .top) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }

                        Button(action: {
                            Task {
                                await fetchOllamaModels()
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text("Validate Connection")
                                Spacer()
                            }
                            .foregroundColor(.accentColor)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        
                        Button(action: {
                            if let url = URL(string: "https://ollama.com/download") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.blue)
                                Text("Install Ollama")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                
                Section(header:
                    HStack {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .foregroundColor(.purple)
                        Text("Custom Endpoint (OpenAI-Compatible)")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Point Ari at any server that speaks the OpenAI API — LM Studio, vLLM, llama.cpp, LiteLLM, LocalAI, Jan, or your own gateway.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        HStack {
                            Image(systemName: "network")
                                .foregroundColor(.purple)
                                .frame(width: 20)

                            TextField("http://192.168.1.42:1234/v1", text: $customEndpointURL)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                #if os(iOS)
                                .autocapitalization(.none)
                                .keyboardType(.URL)
                                #endif
                                .disableAutocorrection(true)
                        }

                        Text("A LAN address, a `.local` name or a plain hostname all work over http. Anything outside your own network needs https.")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        HStack {
                            Image(systemName: "tag")
                                .foregroundColor(.purple)
                                .frame(width: 20)

                            TextField("Name (optional, e.g. Mac Studio)", text: $customEndpointLabel)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                #if os(iOS)
                                .autocapitalization(.none)
                                #endif
                                .disableAutocorrection(true)
                        }

                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundColor(.purple)
                                .frame(width: 20)

                            if showCustomEndpointKey {
                                TextField("API key (optional)", text: $customEndpointKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    #if os(iOS)
                                    .autocapitalization(.none)
                                    #endif
                                    .disableAutocorrection(true)
                            } else {
                                SecureField("API key (optional)", text: $customEndpointKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }

                            Button(action: { showCustomEndpointKey.toggle() }) {
                                Image(systemName: showCustomEndpointKey ? "eye.slash" : "eye")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }

                        Text("LM Studio needs no key. vLLM, LiteLLM and hosted gateways usually do.")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        if isLoadingCustomEndpointModels {
                            HStack {
                                ProgressView()
                                    .scaleEffect(0.8)
                                Text("Checking connection...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else if !availableCustomEndpointModels.isEmpty {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected - \(availableCustomEndpointModels.count) models available")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        } else if customEndpointCheckSucceeded {
                            HStack(alignment: .top) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected — no models loaded. Load a model on the server, then validate again.")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        } else if let err = customEndpointCheckError {
                            HStack(alignment: .top) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }

                        Button(action: {
                            Task { await fetchCustomEndpointModels() }
                        }) {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text("Validate Connection")
                                Spacer()
                            }
                            .foregroundColor(.accentColor)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())

                        if !availableCustomEndpointModels.isEmpty {
                            Picker("Model", selection: $selectedCustomEndpointModel) {
                                ForEach(availableCustomEndpointModels, id: \.self) { model in
                                    Text(model).tag(model)
                                }
                            }
                            #if os(iOS)
                            .pickerStyle(.menu)
                            #endif
                        } else {
                            HStack {
                                Image(systemName: "cpu")
                                    .foregroundColor(.purple)
                                    .frame(width: 20)
                                TextField("Model id (e.g. qwen3-4b-mlx)", text: $selectedCustomEndpointModel)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    #if os(iOS)
                                    .autocapitalization(.none)
                                    #endif
                                    .disableAutocorrection(true)
                            }
                        }

                        Toggle("Native tool calling", isOn: $customEndpointNativeTools)
                            .font(.subheadline)
                        Text("Sends tool schemas in the request's `tools` field. Turn this off for a server that accepts tools but answers badly — Ari falls back to parsing tool calls out of the model's text.")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        if !customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(alignment: .top) {
                                Image(systemName: OpenAICompatibleURL.isPrivate(customEndpointURL) ? "lock.shield.fill" : "exclamationmark.shield.fill")
                                    .foregroundColor(OpenAICompatibleURL.isPrivate(customEndpointURL) ? .green : .orange)
                                Text(OpenAICompatibleURL.isPrivate(customEndpointURL)
                                     ? "On your own network — allowed under Fortress Mode."
                                     : "Off your own network — treated as a third-party service and blocked under Fortress Mode.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://lmstudio.ai") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.purple)
                                Text("Get LM Studio")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                
                Section(header:
                    HStack {
                        Image(systemName: "paintbrush.fill")
                            .foregroundColor(.pink)
                        Text("Draw Things (Self-Hosted)")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Connect to local Draw Things server for image generation")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Image(systemName: "server.rack")
                                .foregroundColor(.pink)
                                .frame(width: 20)
                            
                            TextField("http://127.0.0.1:7888", text: Binding(
                                get: { UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "http://127.0.0.1:7888" },
                                set: { UserDefaults.standard.set($0, forKey: "DrawThings_Server_URL") }
                            ))
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            #if os(iOS)
                            .autocapitalization(.none)
                            #endif
                            .disableAutocorrection(true)
                        }
                        
                        if isLoadingDrawThingsModels {
                            HStack {
                                ProgressView()
                                    .scaleEffect(0.8)
                                Text("Checking connection...")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else if !availableDrawThingsModels.isEmpty {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected - \(availableDrawThingsModels.count) models available")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        } else if drawThingsCheckSucceeded {
                            HStack(alignment: .top) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                // The server answering with an empty catalog is
                                // almost never an empty models folder — it's
                                // either --model-browser being off or the server
                                // lacking permission to list the folder.
                                Text("Connected, but the server listed no models. Start gRPCServerCLI with --model-browser, and if its models live in another app's container, give it Full Disk Access (re-add it after a Draw Things update — the grant is tied to the binary).")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                        } else if let err = drawThingsCheckError {
                            HStack(alignment: .top) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }

                        Button(action: {
                            Task {
                                await fetchDrawThingsModels()
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text("Validate Connection")
                                Spacer()
                            }
                            .foregroundColor(.accentColor)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(isLoadingDrawThingsModels)
                        
                        Button(action: {
                            if let url = URL(string: "https://github.com/drawthingsai/draw-things-community") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.pink)
                                Text("Get Draw Things")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }
                
                // MARK: - Fortress Mode
                Section(header:
                    HStack {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundColor(.red)
                        Text("Fortress Mode")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Prevents data from being sent to third-party cloud AI providers. Only local models, Ollama, Draw Things, AWS Bedrock (your own account), and a custom OpenAI-compatible endpoint on your own network are allowed.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Toggle(isOn: Binding(
                            get: { fortressMode.isEnabled },
                            set: { fortressMode.setEnabled($0) }
                        )) {
                            HStack {
                                Image(systemName: fortressMode.isEnabled ? "lock.shield.fill" : "lock.shield")
                                    .foregroundColor(fortressMode.isEnabled ? .red : .gray)
                                Text("Enable Fortress Mode")
                            }
                        }
                        .disabled(fortressMode.isAdminLocked)

                        if fortressMode.isAdminLocked {
                            HStack {
                                Image(systemName: "exclamationmark.lock.fill")
                                    .foregroundColor(.red)
                                Text("Locked by system administrator")
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }

                        if fortressMode.isEnabled {
                            Toggle(isOn: Binding(
                                get: { fortressMode.isGovCloudOnly },
                                set: { fortressMode.setGovCloudOnly($0) }
                            )) {
                                HStack {
                                    Image(systemName: "building.columns.fill")
                                        .foregroundColor(.blue)
                                    Text("GovCloud regions only")
                                }
                            }
                            .disabled(fortressMode.isAdminLocked)

                            Text("Allowed providers: Local, Ollama, Draw Things, AWS Bedrock")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }

                    }
                    .padding(.vertical, 4)
                }

                // MARK: - Images & Search (visual Spotlight indexing + sensitive-content guard)
                Section(header:
                    HStack {
                        Image(systemName: "photo.on.rectangle.angled")
                            .foregroundColor(.purple)
                        Text("Images & Search")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        VisualIndexingSettingsRows()
                        Divider()
                        SensitiveContentSettingsRows()
                    }
                    .padding(.vertical, 4)
                }

                // MARK: - AWS Bedrock
                Section(header:
                    HStack {
                        Image(systemName: "cloud.fill")
                            .foregroundColor(.orange)
                        Text("AWS Bedrock")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Access AI models through your own AWS account. Supports GovCloud regions for data compliance requirements.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        // Auth Mode Picker
                        Picker("Authentication", selection: $bedrockAuthMode) {
                            Text("IAM Credentials").tag("iam")
                            Text("API Key (Bearer Token)").tag("bearer")
                        }
                        .pickerStyle(SegmentedPickerStyle())

                        if bedrockAuthMode == "bearer" {
                            // Bearer Token API Key
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                if showBedrockAPIKey {
                                    TextField("Bedrock API Key", text: $bedrockAPIKey)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                } else {
                                    SecureField("Bedrock API Key", text: $bedrockAPIKey)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                }
                                Button(action: { showBedrockAPIKey.toggle() }) {
                                    Image(systemName: showBedrockAPIKey ? "eye.slash.fill" : "eye.fill")
                                        .foregroundColor(.accentColor)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }

                            Text("Use a long-term Bedrock API key. No separate AWS credentials needed.")
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            if !bedrockAPIKey.isEmpty {
                                HStack {
                                    if isValidatingBedrock {
                                        ProgressView()
                                            .scaleEffect(0.7)
                                        Text("Validating...")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    } else if let valid = bedrockCredsValid {
                                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                            .foregroundColor(valid ? .green : .red)
                                        Text(valid ? "API key valid" : "API key invalid")
                                            .font(.caption)
                                            .foregroundColor(valid ? .green : .red)
                                    } else {
                                        Image(systemName: "questionmark.circle.fill")
                                            .foregroundColor(.yellow)
                                        Text("API key entered - tap to validate")
                                            .font(.caption)
                                            .foregroundColor(.yellow)
                                    }
                                }
                                .onTapGesture {
                                    Task {
                                        isValidatingBedrock = true
                                        let region = AWSBedrockRegion(rawValue: selectedBedrockRegion) ?? .usEast1
                                        bedrockCredsValid = await CloudModelClient().validateBedrockBearerToken(bedrockAPIKey, region: region)
                                        isValidatingBedrock = false
                                    }
                                }
                            }
                        } else {
                            // Access Key ID
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                if showBedrockAccessKey {
                                    TextField("AWS Access Key ID", text: $bedrockAccessKeyID)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                } else {
                                    SecureField("AWS Access Key ID", text: $bedrockAccessKeyID)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                }
                                Button(action: { showBedrockAccessKey.toggle() }) {
                                    Image(systemName: showBedrockAccessKey ? "eye.slash.fill" : "eye.fill")
                                        .foregroundColor(.accentColor)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }

                            // Secret Access Key
                            HStack {
                                Image(systemName: "key.horizontal.fill")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                if showBedrockSecretKey {
                                    TextField("AWS Secret Access Key", text: $bedrockSecretAccessKey)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                } else {
                                    SecureField("AWS Secret Access Key", text: $bedrockSecretAccessKey)
                                        .textFieldStyle(RoundedBorderTextFieldStyle())
                                }
                                Button(action: { showBedrockSecretKey.toggle() }) {
                                    Image(systemName: showBedrockSecretKey ? "eye.slash.fill" : "eye.fill")
                                        .foregroundColor(.accentColor)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }

                            // Session Token (optional)
                            HStack {
                                Image(systemName: "clock.badge.checkmark.fill")
                                    .foregroundColor(.orange)
                                    .frame(width: 20)
                                SecureField("Session Token (optional, for temp credentials)", text: $bedrockSessionToken)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                            }

                            if !bedrockAccessKeyID.isEmpty && !bedrockSecretAccessKey.isEmpty {
                                HStack {
                                    if isValidatingBedrock {
                                        ProgressView()
                                            .scaleEffect(0.7)
                                        Text("Validating...")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    } else if let valid = bedrockCredsValid {
                                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                            .foregroundColor(valid ? .green : .red)
                                        Text(valid ? "AWS credentials valid" : "AWS credentials invalid")
                                            .font(.caption)
                                            .foregroundColor(valid ? .green : .red)
                                    } else {
                                        Image(systemName: "questionmark.circle.fill")
                                            .foregroundColor(.yellow)
                                        Text("Credentials entered - tap to validate")
                                            .font(.caption)
                                            .foregroundColor(.yellow)
                                    }
                                }
                                .onTapGesture {
                                    Task {
                                        isValidatingBedrock = true
                                        let creds = AWSCredentials(
                                            accessKeyID: bedrockAccessKeyID,
                                            secretAccessKey: bedrockSecretAccessKey,
                                            sessionToken: bedrockSessionToken.isEmpty ? nil : bedrockSessionToken
                                        )
                                        let region = AWSBedrockRegion(rawValue: selectedBedrockRegion) ?? .usEast1
                                        bedrockCredsValid = await CloudModelClient().validateBedrockCredentials(creds, region: region)
                                        isValidatingBedrock = false
                                    }
                                }
                            }
                        }

                        // Region picker
                        HStack {
                            Image(systemName: "globe")
                                .foregroundColor(.orange)
                                .frame(width: 20)
                            Picker("Region", selection: $selectedBedrockRegion) {
                                let allowedRegions = fortressMode.isEnabled
                                    ? FortressMode.shared.allowedBedrockRegions()
                                    : AWSBedrockRegion.allCases
                                ForEach(allowedRegions, id: \.rawValue) { region in
                                    Text("\(region.displayName) (\(region.rawValue))")
                                        .tag(region.rawValue)
                                }
                            }
                        }

                        // FIPS toggle
                        Toggle(isOn: $bedrockUseFIPS) {
                            HStack {
                                Image(systemName: "lock.shield.fill")
                                    .foregroundColor(.orange)
                                VStack(alignment: .leading) {
                                    Text("Use FIPS endpoints")
                                    Text("Required for some compliance frameworks")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        Button(action: {
                            if let url = URL(string: "https://console.aws.amazon.com/bedrock/") {
                                #if os(iOS)
                                UIApplication.shared.open(url)
                                #else
                                NSWorkspace.shared.open(url)
                                #endif
                            }
                        }) {
                            HStack {
                                Image(systemName: "arrow.up.right.square.fill")
                                    .foregroundColor(.orange)
                                Text("Open AWS Bedrock Console")
                                    .foregroundColor(.accentColor)
                                Spacer()
                            }
                            .font(.caption)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.vertical, 4)
                }

                Section(header:
                    HStack {
                        Image(systemName: "key.radiowaves.forward.fill")
                            .foregroundColor(.indigo)
                        Text("Encryption Passphrase")
                            .font(.headline)
                    }
                ) {
                    NavigationLink(destination: PassphraseManagementView()) {
                        HStack {
                            Image(systemName: "lock.shield.fill")
                                .foregroundColor(.indigo)
                            VStack(alignment: .leading) {
                                Text("Manage Encryption Passphrase")
                                    .font(.body)
                                Text("View, update, or backup your passphrase")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section(header:
                    HStack {
                        Image(systemName: "terminal.fill")
                            .foregroundColor(.teal)
                        Text("Local Inference API")
                            .font(.headline)
                    }
                ) {
                    LocalInferenceAPISettingsSection()
                }

                Section(header:
                    HStack {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .foregroundColor(.blue)
                        Text("Direct Device Link")
                            .font(.headline)
                    }
                ) {
                    Toggle(isOn: Binding(
                        get: {
                            UserDefaults.standard.object(forKey: LANPeerTransport.enabledDefaultsKey) == nil
                                || UserDefaults.standard.bool(forKey: LANPeerTransport.enabledDefaultsKey)
                        },
                        set: { enabled in
                            UserDefaults.standard.set(enabled, forKey: LANPeerTransport.enabledDefaultsKey)
                            if enabled {
                                LANPeerTransport.shared.start()
                            } else {
                                LANPeerTransport.shared.stop()
                            }
                        }
                    )) {
                        Text("Connect directly over the local network")
                    }
                    Text("On the same Wi-Fi, remote dispatch reaches your other devices directly instead of routing through iCloud — responses stream in milliseconds rather than seconds. Encrypted with a key only your own devices hold.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header:
                    HStack {
                        Image(systemName: "lock.shield.fill")
                            .foregroundColor(.gray)
                        Text("Privacy & Security")
                            .font(.headline)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "lock.fill")
                                .foregroundColor(.green)
                            Text("Your API keys are stored securely")
                                .font(.caption)
                        }

                        HStack {
                            Image(systemName: "shield.fill")
                                .foregroundColor(.accentColor)
                            Text("Encrypted in device keychain")
                                .font(.caption)
                        }

                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.yellow)
                            Text("API requests are sent to cloud providers")
                                .font(.caption)
                        }
                    }
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
                }

                SupportSection(app: .ari)
                LoveThisAppSection(app: .ari)
            }
            .navigationTitle("API Settings")
            #if os(iOS)
            .navigationBarItems(trailing: Button("Done") {
                dismiss()
            })
            #else
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            #endif
        }
        .onAppear {
            loadKeysFromKeychain()
        }
        .onChange(of: openAIKey) { _, newValue in
            saveToKeychain(KeychainManager.openAIAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            openAIKeyValid = nil
        }
        .onChange(of: grokKey) { _, newValue in
            saveToKeychain(KeychainManager.grokAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            grokKeyValid = nil
        }
        .onChange(of: anthropicKey) { _, newValue in
            saveToKeychain(KeychainManager.anthropicAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            anthropicKeyValid = nil
        }
        .onChange(of: geminiKey) { _, newValue in
            saveToKeychain(KeychainManager.geminiAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            geminiKeyValid = nil
        }
        .onChange(of: customEndpointKey) { _, newValue in
            saveToKeychain(KeychainManager.openAICompatibleAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            CustomEndpointSettings.invalidateAPIKeyCache()
            customEndpointCheckSucceeded = false
            customEndpointCheckError = nil
        }
        .onChange(of: bedrockAccessKeyID) { _, newValue in
            saveToKeychain(KeychainManager.bedrockAccessKeyID, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockSecretAccessKey) { _, newValue in
            saveToKeychain(KeychainManager.bedrockSecretAccessKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockSessionToken) { _, newValue in
            saveToKeychain(KeychainManager.bedrockSessionToken, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockAPIKey) { _, newValue in
            saveToKeychain(KeychainManager.bedrockAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
    }

    private func loadKeysFromKeychain() {
        // Load from iCloud Keychain
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) {
            openAIKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.grokAPIKey) {
            grokKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey) {
            anthropicKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) {
            geminiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAccessKeyID) {
            bedrockAccessKeyID = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSecretAccessKey) {
            bedrockSecretAccessKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSessionToken) {
            bedrockSessionToken = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAPIKey) {
            bedrockAPIKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAICompatibleAPIKey) {
            customEndpointKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func saveToKeychain(_ key: String, _ value: String) {
        if value.isEmpty {
            KeychainManager.shared.delete(forKey: key)
        } else {
            KeychainManager.shared.setString(value, forKey: key)
        }
    }

    private func fetchOllamaModels() async {
        // Prevent multiple simultaneous calls
        if isLoadingOllamaModels {
            print("Ollama model fetch already in progress, ignoring request")
            return
        }

        await MainActor.run {
            isLoadingOllamaModels = true
            ollamaCheckError = nil
            ollamaCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let models = try await client.fetchOllamaModelsThrowing(baseURL: ollamaURL)
            await MainActor.run {
                availableOllamaModels = models
                ollamaCheckSucceeded = true
                ollamaCheckError = nil
                if !models.isEmpty && selectedOllamaModel.isEmpty {
                    selectedOllamaModel = models[0]
                }
                isLoadingOllamaModels = false
            }
        } catch {
            await MainActor.run {
                availableOllamaModels = []
                ollamaCheckSucceeded = false
                ollamaCheckError = error.localizedDescription
                isLoadingOllamaModels = false
            }
        }
    }


    private func fetchCustomEndpointModels() async {
        if isLoadingCustomEndpointModels { return }
        guard !customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await MainActor.run {
                availableCustomEndpointModels = []
                customEndpointCheckSucceeded = false
                customEndpointCheckError = nil
            }
            return
        }

        await MainActor.run {
            isLoadingCustomEndpointModels = true
            customEndpointCheckError = nil
            customEndpointCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let models = try await client.fetchOpenAICompatibleModelsThrowing(
                baseURL: customEndpointURL,
                apiKey: customEndpointKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            await MainActor.run {
                availableCustomEndpointModels = models
                CustomEndpointSettings.cachedModels = models
                customEndpointCheckSucceeded = true
                customEndpointCheckError = nil
                // Adopt a model when none is chosen, or when the chosen one is
                // no longer served — LM Studio users swap loaded models often.
                if !models.isEmpty,
                   selectedCustomEndpointModel.isEmpty || !models.contains(selectedCustomEndpointModel) {
                    selectedCustomEndpointModel = models[0]
                }
                isLoadingCustomEndpointModels = false
            }
        } catch {
            await MainActor.run {
                availableCustomEndpointModels = []
                customEndpointCheckSucceeded = false
                customEndpointCheckError = error.localizedDescription
                isLoadingCustomEndpointModels = false
            }
        }
    }

    private func fetchDrawThingsModels() async {
        // Prevent multiple simultaneous calls
        if isLoadingDrawThingsModels {
            print("DrawThings model fetch already in progress, ignoring request")
            return
        }

        await MainActor.run {
            isLoadingDrawThingsModels = true
            drawThingsCheckError = nil
            drawThingsCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let catalog = try await client.fetchDrawThingsCatalog()
            await MainActor.run {
                availableDrawThingsModels = catalog.models.map(\.name)
                drawThingsCheckSucceeded = true
                drawThingsCheckError = nil
                DrawThingsSelection.apply(catalog)
                isLoadingDrawThingsModels = false
            }
        } catch {
            await MainActor.run {
                availableDrawThingsModels = []
                drawThingsCheckSucceeded = false
                drawThingsCheckError = error.localizedDescription
                isLoadingDrawThingsModels = false
            }
        }
    }
}

/// Keeps the stored Draw Things model selection valid and expressed as a file
/// name. Older builds stored the display name, which the server can't resolve.
enum DrawThingsSelection {
    static func apply(_ catalog: DrawThingsCatalog) {
        let defaults = UserDefaults.standard
        let stored = defaults.string(forKey: "SelectedDrawThingsModel") ?? ""
        let resolved = catalog.resolve(stored) ?? catalog.models.first
        guard let resolved else { return }
        if resolved.file != stored {
            defaults.set(resolved.file, forKey: "SelectedDrawThingsModel")
        }
        // Kept in sync so both settings screens agree on one identifier.
        defaults.set(resolved.file, forKey: "DrawThings_Model")
    }
}
//
//  APISettingsViewMacOS.swift
//  Ari
//
//  macOS-specific API Settings View with proper UI
//

import SwiftUI

#if os(macOS)
import AppKit

struct APISettingsViewMacOS: View {
    @Environment(\.dismiss) var dismiss
    @State private var openAIKey = ""
    @State private var grokKey = ""
    @State private var anthropicKey = ""
    @State private var geminiKey = ""
    @AppStorage("Ollama_Base_URL") private var ollamaURL = "http://localhost:11434"
    @AppStorage("SelectedOllamaModel") private var selectedOllamaModel = ""
    @AppStorage("DrawThings_Server_URL") private var drawThingsURL = "http://127.0.0.1:7888"
    @AppStorage("DrawThings_Model") private var selectedDrawThingsModel = ""

    @State private var showOpenAIKey = false
    @State private var showGrokKey = false
    @State private var showAnthropicKey = false
    @State private var showGeminiKey = false
    @State private var availableOllamaModels: [String] = []
    @State private var availableDrawThingsModels: [String] = []
    @State private var isLoadingOllamaModels = false
    @State private var isLoadingDrawThingsModels = false
    @State private var ollamaCheckError: String? = nil
    @State private var ollamaCheckSucceeded: Bool = false
    @State private var drawThingsCheckError: String? = nil
    @State private var drawThingsCheckSucceeded: Bool = false

    // Custom OpenAI-compatible endpoint (LM Studio, vLLM, llama.cpp, LiteLLM, …)
    @AppStorage(CustomEndpointSettings.baseURLKey) private var customEndpointURL = ""
    @AppStorage(CustomEndpointSettings.selectedModelKey) private var selectedCustomEndpointModel = ""
    @AppStorage(CustomEndpointSettings.labelKey) private var customEndpointLabel = ""
    @AppStorage(CustomEndpointSettings.nativeToolsKey) private var customEndpointNativeTools = true
    @State private var customEndpointKey = ""
    @State private var showCustomEndpointKey = false
    @State private var availableCustomEndpointModels: [String] = []
    @State private var isLoadingCustomEndpointModels = false
    @State private var customEndpointCheckError: String? = nil
    @State private var customEndpointCheckSucceeded: Bool = false

    // AWS Bedrock
    @State private var bedrockAccessKeyID = ""
    @State private var bedrockSecretAccessKey = ""
    @State private var bedrockSessionToken = ""
    @State private var bedrockAPIKey = ""
    @State private var showBedrockAccessKey = false
    @State private var showBedrockSecretKey = false
    @State private var showBedrockAPIKey = false
    @AppStorage("SelectedBedrockRegion") private var selectedBedrockRegion: String = "us-east-1"
    @AppStorage("SelectedBedrockModel") private var selectedBedrockModel: String = "anthropic.claude-sonnet-4-6-v1:0"
    @AppStorage("BedrockUseFIPS") private var bedrockUseFIPS: Bool = false
    @AppStorage("BedrockAuthMode") private var bedrockAuthMode: String = "iam"

    // Fortress Mode
    @ObservedObject private var fortressMode = FortressMode.shared
    @AppStorage("FortressMode_Enabled") private var fortressModeEnabled: Bool = false
    @AppStorage("FortressMode_GovCloudOnly") private var fortressModeGovCloudOnly: Bool = false

    // Validation state
    @State private var openAIKeyValid: Bool? = nil
    @State private var grokKeyValid: Bool? = nil
    @State private var anthropicKeyValid: Bool? = nil
    @State private var geminiKeyValid: Bool? = nil
    @State private var bedrockCredsValid: Bool? = nil
    @State private var isValidatingOpenAI = false
    @State private var isValidatingGrok = false
    @State private var isValidatingAnthropic = false
    @State private var isValidatingGemini = false
    @State private var isValidatingBedrock = false

    var body: some View {
        VStack(spacing: 0) {
            // Custom title bar
            HStack {
                Text("API Settings")
                    .font(.title2)
                    .fontWeight(.semibold)
                
                Spacer()
                
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // Main content with proper scrolling
            ScrollView {
                VStack(spacing: 20) {
                    fortressModeSection
                    imagesAndSearchSection
                    appleIntelligenceSection
                    openAISection
                    grokSection
                    anthropicSection
                    claudeAgentSection
                    geminiSection
                    bedrockSection
                    ollamaSection
                    customEndpointSection
                    drawThingsSection
                    passphraseManagementSection
                    localInferenceAPISection
                    directDeviceLinkSection
                    privacyNotice
                    supportAndFeedbackSection
                }
                .padding(20)
            }
        }
        .frame(minWidth: 600, idealWidth: 700, maxWidth: 800, minHeight: 500, idealHeight: 650)
        .task {
            await loadAvailableModels()
        }
        .onAppear {
            loadKeysFromKeychain()
        }
        .onChange(of: openAIKey) { _, newValue in
            saveToKeychain(KeychainManager.openAIAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            openAIKeyValid = nil
        }
        .onChange(of: grokKey) { _, newValue in
            saveToKeychain(KeychainManager.grokAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            grokKeyValid = nil
        }
        .onChange(of: anthropicKey) { _, newValue in
            saveToKeychain(KeychainManager.anthropicAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            anthropicKeyValid = nil
        }
        .onChange(of: geminiKey) { _, newValue in
            saveToKeychain(KeychainManager.geminiAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            geminiKeyValid = nil
        }
        .onChange(of: customEndpointKey) { _, newValue in
            saveToKeychain(KeychainManager.openAICompatibleAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            CustomEndpointSettings.invalidateAPIKeyCache()
            customEndpointCheckSucceeded = false
            customEndpointCheckError = nil
        }
        .onChange(of: bedrockAccessKeyID) { _, newValue in
            saveToKeychain(KeychainManager.bedrockAccessKeyID, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockSecretAccessKey) { _, newValue in
            saveToKeychain(KeychainManager.bedrockSecretAccessKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockSessionToken) { _, newValue in
            saveToKeychain(KeychainManager.bedrockSessionToken, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
        .onChange(of: bedrockAPIKey) { _, newValue in
            saveToKeychain(KeychainManager.bedrockAPIKey, newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            bedrockCredsValid = nil
        }
    }

    private func loadKeysFromKeychain() {
        // Load from iCloud Keychain
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) {
            openAIKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.grokAPIKey) {
            grokKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey) {
            anthropicKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) {
            geminiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAccessKeyID) {
            bedrockAccessKeyID = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSecretAccessKey) {
            bedrockSecretAccessKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSessionToken) {
            bedrockSessionToken = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAPIKey) {
            bedrockAPIKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAICompatibleAPIKey) {
            customEndpointKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func saveToKeychain(_ key: String, _ value: String) {
        if value.isEmpty {
            KeychainManager.shared.delete(forKey: key)
        } else {
            KeychainManager.shared.setString(value, forKey: key)
        }
    }

    // MARK: - Apple Intelligence Section

    private var appleIntelligenceSection: some View {
        Group {
            if ChatBackendSelector.supportsFoundationModels {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: "apple.intelligence")
                            .font(.title3)
                        Text("Apple Intelligence")
                            .font(.headline)
                    }
                    AppleIntelligenceStatusRow()
                }
                .padding(16)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(12)
            }
        }
    }

    // MARK: - OpenAI Section
    private var openAISection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "brain.head.profile")
                    .foregroundColor(.green)
                    .font(.title3)
                Text("OpenAI")
                    .font(.headline)
                Spacer()
            }
            
            Text("Access GPT-5, GPT Image, and Sora models")
                .font(.caption)
                .foregroundColor(.secondary)
            
            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.green)
                    .frame(width: 20)
                
                Group {
                    if showOpenAIKey {
                        TextField("Enter your API key", text: $openAIKey)
                    } else {
                        SecureField("Enter your API key", text: $openAIKey)
                    }
                }
                .textFieldStyle(.roundedBorder)
                
                Button(action: { showOpenAIKey.toggle() }) {
                    Image(systemName: showOpenAIKey ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
            
            if !openAIKey.isEmpty {
                HStack {
                    if isValidatingOpenAI {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Validating...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if let valid = openAIKeyValid {
                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(valid ? .green : .red)
                        Text(valid ? "API key valid" : "API key invalid")
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.yellow)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingOpenAI = true
                        openAIKeyValid = await CloudModelClient().validateOpenAIKey(openAIKey)
                        isValidatingOpenAI = false
                    }
                }
            }

            Button(action: {
                if let url = URL(string: "https://platform.openai.com/api-keys") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.green)
                    Text("Get API Key")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    
    // MARK: - Grok Section
    private var grokSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "bolt.fill")
                    .foregroundColor(.purple)
                    .font(.title3)
                Text("Grok (X.AI)")
                    .font(.headline)
                Spacer()
            }
            
            Text("Access Grok models with SuperGrok (subscription) or a console API key")
                .font(.caption)
                .foregroundColor(.secondary)

            GrokSuperGrokAuthSection()

            Divider()

            Text("Console API key (optional fallback)")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            
            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.purple)
                    .frame(width: 20)
                
                Group {
                    if showGrokKey {
                        TextField("Enter your API key", text: $grokKey)
                    } else {
                        SecureField("Enter your API key", text: $grokKey)
                    }
                }
                .textFieldStyle(.roundedBorder)
                
                Button(action: { showGrokKey.toggle() }) {
                    Image(systemName: showGrokKey ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
            
            if !grokKey.isEmpty {
                HStack {
                    if isValidatingGrok {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Validating...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if let valid = grokKeyValid {
                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(valid ? .green : .red)
                        Text(valid ? "API key valid" : "API key invalid")
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.yellow)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingGrok = true
                        grokKeyValid = await CloudModelClient().validateGrokKey(grokKey)
                        isValidatingGrok = false
                    }
                }
            }

            Button(action: {
                if let url = URL(string: "https://console.x.ai") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.purple)
                    Text("Get API Key")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    
    // MARK: - Anthropic Section
    private var anthropicSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "atom")
                    .foregroundColor(.orange)
                    .font(.title3)
                Text("Anthropic (Claude)")
                    .font(.headline)
                Spacer()
            }
            
            Text("Access Claude 4 Opus, Claude 4 Sonnet, Claude 3.5, and other models")
                .font(.caption)
                .foregroundColor(.secondary)
            
            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.orange)
                    .frame(width: 20)
                
                Group {
                    if showAnthropicKey {
                        TextField("Enter your API key", text: $anthropicKey)
                    } else {
                        SecureField("Enter your API key", text: $anthropicKey)
                    }
                }
                .textFieldStyle(.roundedBorder)
                
                Button(action: { showAnthropicKey.toggle() }) {
                    Image(systemName: showAnthropicKey ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }
            
            if !anthropicKey.isEmpty {
                HStack {
                    if isValidatingAnthropic {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Validating...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if let valid = anthropicKeyValid {
                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(valid ? .green : .red)
                        Text(valid ? "API key valid" : "API key invalid")
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.yellow)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingAnthropic = true
                        anthropicKeyValid = await CloudModelClient().validateAnthropicKey(anthropicKey)
                        isValidatingAnthropic = false
                    }
                }
            }

            Button(action: {
                if let url = URL(string: "https://console.anthropic.com/account/keys") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.orange)
                    Text("Get API Key")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Gemini Section
    private var geminiSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "sparkles")
                    .foregroundColor(.blue)
                    .font(.title3)
                Text("Google Gemini")
                    .font(.headline)
                Spacer()
            }

            Text("Access Gemini models with multimodal capabilities")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.blue)
                    .frame(width: 20)

                Group {
                    if showGeminiKey {
                        TextField("Enter your API key", text: $geminiKey)
                    } else {
                        SecureField("Enter your API key", text: $geminiKey)
                    }
                }
                .textFieldStyle(.roundedBorder)

                Button(action: { showGeminiKey.toggle() }) {
                    Image(systemName: showGeminiKey ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }

            if !geminiKey.isEmpty {
                HStack {
                    if isValidatingGemini {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Validating...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if let valid = geminiKeyValid {
                        Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(valid ? .green : .red)
                        Text(valid ? "API key valid" : "API key invalid")
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.yellow)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingGemini = true
                        geminiKeyValid = await CloudModelClient().validateGeminiKey(geminiKey)
                        isValidatingGemini = false
                    }
                }
            }

            Button(action: {
                if let url = URL(string: "https://aistudio.google.com/apikey") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.blue)
                    Text("Get API Key")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Ollama Section
    private var ollamaSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "server.rack")
                    .foregroundColor(.blue)
                    .font(.title3)
                Text("Ollama (Local Server)")
                    .font(.headline)
                Spacer()
            }
            
            Text("Run open-source models locally with Ollama")
                .font(.caption)
                .foregroundColor(.secondary)
            
            HStack {
                Image(systemName: "link.circle.fill")
                    .foregroundColor(.blue)
                    .frame(width: 20)
                
                TextField("Base URL", text: $ollamaURL)
                    .textFieldStyle(.roundedBorder)
                
                if isLoadingOllamaModels {
                    ProgressView()
                        .scaleEffect(0.7)
                } else {
                    Button("Validate Connection") {
                        Task { await fetchOllamaModels() }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if !availableOllamaModels.isEmpty {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected - \(availableOllamaModels.count) models available")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            } else if ollamaCheckSucceeded {
                HStack(alignment: .top) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected — no models found. Run `ollama pull <model>` on your server to add one.")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            } else if let err = ollamaCheckError {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            Button(action: {
                if let url = URL(string: "https://ollama.ai") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.blue)
                    Text("Get Ollama")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    

    // MARK: - Custom OpenAI-Compatible Endpoint Section
    private var customEndpointSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundColor(.purple)
                    .font(.title3)
                Text("Custom Endpoint (OpenAI-Compatible)")
                    .font(.headline)
                Spacer()
            }

            Text("Point Ari at any server that speaks the OpenAI API — LM Studio, vLLM, llama.cpp, LiteLLM, LocalAI, Jan, or your own gateway.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "link.circle.fill")
                    .foregroundColor(.purple)
                    .frame(width: 20)

                TextField("http://192.168.1.42:1234/v1", text: $customEndpointURL)
                    .textFieldStyle(.roundedBorder)

                if isLoadingCustomEndpointModels {
                    ProgressView()
                        .scaleEffect(0.7)
                } else {
                    Button("Validate Connection") {
                        Task { await fetchCustomEndpointModels() }
                    }
                    .buttonStyle(.bordered)
                }
            }

            Text("A LAN address, a .local name or a plain hostname all work over http. Anything outside your own network needs https.")
                .font(.caption2)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "tag")
                    .foregroundColor(.purple)
                    .frame(width: 20)
                TextField("Name (optional, e.g. Mac Studio)", text: $customEndpointLabel)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.purple)
                    .frame(width: 20)
                if showCustomEndpointKey {
                    TextField("API key (optional)", text: $customEndpointKey)
                        .textFieldStyle(.roundedBorder)
                } else {
                    SecureField("API key (optional)", text: $customEndpointKey)
                        .textFieldStyle(.roundedBorder)
                }
                Button(action: { showCustomEndpointKey.toggle() }) {
                    Image(systemName: showCustomEndpointKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.plain)
            }

            Text("LM Studio needs no key. vLLM, LiteLLM and hosted gateways usually do.")
                .font(.caption2)
                .foregroundColor(.secondary)

            if !availableCustomEndpointModels.isEmpty {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected - \(availableCustomEndpointModels.count) models available")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                Picker("Model", selection: $selectedCustomEndpointModel) {
                    ForEach(availableCustomEndpointModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .pickerStyle(.menu)
            } else if customEndpointCheckSucceeded {
                HStack(alignment: .top) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected — no models loaded. Load a model on the server, then validate again.")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            } else if let err = customEndpointCheckError {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            if availableCustomEndpointModels.isEmpty {
                HStack {
                    Image(systemName: "cpu")
                        .foregroundColor(.purple)
                        .frame(width: 20)
                    TextField("Model id (e.g. qwen3-4b-mlx)", text: $selectedCustomEndpointModel)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Toggle("Native tool calling", isOn: $customEndpointNativeTools)
                .font(.subheadline)
            Text("Sends tool schemas in the request's tools field. Turn this off for a server that accepts tools but answers badly — Ari falls back to parsing tool calls out of the model's text.")
                .font(.caption2)
                .foregroundColor(.secondary)

            if !customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(alignment: .top) {
                    Image(systemName: OpenAICompatibleURL.isPrivate(customEndpointURL) ? "lock.shield.fill" : "exclamationmark.shield.fill")
                        .foregroundColor(OpenAICompatibleURL.isPrivate(customEndpointURL) ? .green : .orange)
                    Text(OpenAICompatibleURL.isPrivate(customEndpointURL)
                         ? "On your own network — allowed under Fortress Mode."
                         : "Off your own network — treated as a third-party service and blocked under Fortress Mode.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Button(action: {
                if let url = URL(string: "https://lmstudio.ai") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.purple)
                    Text("Get LM Studio")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    
    // MARK: - Draw Things Section
    private var drawThingsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "paintbrush.fill")
                    .foregroundColor(.pink)
                    .font(.title3)
                Text("Draw Things (Image Generation)")
                    .font(.headline)
                Spacer()
            }
            
            Text("Generate images locally with Draw Things")
                .font(.caption)
                .foregroundColor(.secondary)
            
            HStack {
                Image(systemName: "link.circle.fill")
                    .foregroundColor(.pink)
                    .frame(width: 20)
                
                TextField("Server URL", text: $drawThingsURL)
                    .textFieldStyle(.roundedBorder)
                
                if isLoadingDrawThingsModels {
                    ProgressView()
                        .scaleEffect(0.7)
                } else {
                    Button("Validate Connection") {
                        Task { await fetchDrawThingsModels() }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if !availableDrawThingsModels.isEmpty {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected - \(availableDrawThingsModels.count) models available")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            } else if drawThingsCheckSucceeded {
                HStack(alignment: .top) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Connected — no models found. Add models in Draw Things to use them here.")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            } else if let err = drawThingsCheckError {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            Button(action: {
                if let url = URL(string: "https://drawthings.ai") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.pink)
                    Text("Get Draw Things")
                        .foregroundColor(.accentColor)
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    
    // MARK: - Passphrase Management Section
    @State private var showPassphraseManagement = false

    // MARK: - Local Inference API Section
    // MARK: - Claude Agent Section
    private var claudeAgentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "terminal.fill")
                    .foregroundColor(.teal)
                    .font(.title3)
                Text("Claude Agent")
                    .font(.headline)
                Spacer()
            }

            Text("Runs chat through Claude Code, the command line tool, so an existing Claude subscription pays for turns instead of a metered API key. Needs Claude Code installed and signed in on this Mac — Ari won't install it for you.")
                .font(.caption)
                .foregroundColor(.secondary)

            ClaudeAgentSettingsSection()
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

    private var localInferenceAPISection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "terminal.fill")
                    .foregroundColor(.teal)
                    .font(.title3)
                Text("Local Inference API")
                    .font(.headline)
                Spacer()
            }

            Text("Serves a loopback-only HTTP API so developer tools on this Mac can run prompts through any model Ari can reach. Off by default; every request needs the access token below.")
                .font(.caption)
                .foregroundColor(.secondary)

            LocalInferenceAPISettingsSection()
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

    // MARK: - Direct Device Link Section
    private var directDeviceLinkSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundColor(.blue)
                    .font(.title3)
                Text("Direct Device Link")
                    .font(.headline)
                Spacer()
            }

            Text("When your devices are on the same Wi-Fi, remote dispatch talks to them directly instead of routing through iCloud — responses stream in milliseconds rather than seconds. Connections are encrypted with a key only your own devices hold. Turn this off to use iCloud exclusively.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle(isOn: Binding(
                get: {
                    UserDefaults.standard.object(forKey: LANPeerTransport.enabledDefaultsKey) == nil
                        || UserDefaults.standard.bool(forKey: LANPeerTransport.enabledDefaultsKey)
                },
                set: { enabled in
                    UserDefaults.standard.set(enabled, forKey: LANPeerTransport.enabledDefaultsKey)
                    if enabled {
                        LANPeerTransport.shared.start()
                    } else {
                        LANPeerTransport.shared.stop()
                    }
                }
            )) {
                Text("Connect directly over the local network")
            }
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

    // MARK: - Fortress Mode Section
    private var fortressModeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundColor(.red)
                    .font(.title3)
                Text("Fortress Mode")
                    .font(.headline)
                Spacer()
            }

            Text("Prevents data from being sent to third-party cloud AI providers. Only local models, Ollama, Draw Things, AWS Bedrock (your own account), and a custom OpenAI-compatible endpoint on your own network are allowed.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle(isOn: Binding(
                get: { fortressMode.isEnabled },
                set: { fortressMode.setEnabled($0) }
            )) {
                HStack {
                    Image(systemName: fortressMode.isEnabled ? "lock.shield.fill" : "lock.shield")
                        .foregroundColor(fortressMode.isEnabled ? .red : .gray)
                    Text("Enable Fortress Mode")
                }
            }
            .disabled(fortressMode.isAdminLocked)

            if fortressMode.isAdminLocked {
                HStack {
                    Image(systemName: "exclamationmark.lock.fill")
                        .foregroundColor(.red)
                    Text("Locked by system administrator")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            if fortressMode.isEnabled {
                Toggle(isOn: Binding(
                    get: { fortressMode.isGovCloudOnly },
                    set: { fortressMode.setGovCloudOnly($0) }
                )) {
                    HStack {
                        Image(systemName: "building.columns.fill")
                            .foregroundColor(.blue)
                        Text("GovCloud regions only (Bedrock)")
                    }
                }
                .disabled(fortressMode.isAdminLocked)

                Text("Allowed providers: Local, Ollama, Draw Things, AWS Bedrock")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Images & Search Section (visual Spotlight indexing + sensitive-content guard)
    private var imagesAndSearchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "photo.on.rectangle.angled")
                    .foregroundColor(.purple)
                    .font(.title3)
                Text("Images & Search")
                    .font(.headline)
                Spacer()
            }

            VisualIndexingSettingsRows()
            Divider()
            SensitiveContentSettingsRows()
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - AWS Bedrock Section
    private var bedrockSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "cloud.fill")
                    .foregroundColor(.orange)
                    .font(.title3)
                Text("AWS Bedrock")
                    .font(.headline)
                Spacer()
            }

            Text("Access AI models through your own AWS account. Supports commercial and GovCloud regions for data compliance.")
                .font(.caption)
                .foregroundColor(.secondary)

            // Auth Mode Picker
            Picker("Authentication", selection: $bedrockAuthMode) {
                Text("IAM Credentials").tag("iam")
                Text("API Key (Bearer Token)").tag("bearer")
            }
            .pickerStyle(SegmentedPickerStyle())

            if bedrockAuthMode == "bearer" {
                // Bearer Token API Key
                HStack {
                    Image(systemName: "key.fill")
                        .foregroundColor(.orange)
                        .frame(width: 20)
                    Group {
                        if showBedrockAPIKey {
                            TextField("Bedrock API Key", text: $bedrockAPIKey)
                        } else {
                            SecureField("Bedrock API Key", text: $bedrockAPIKey)
                        }
                    }
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                    Button(action: { showBedrockAPIKey.toggle() }) {
                        Image(systemName: showBedrockAPIKey ? "eye.slash.fill" : "eye.fill")
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }

                Text("Use a long-term Bedrock API key. No separate AWS credentials needed.")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                if !bedrockAPIKey.isEmpty {
                    HStack {
                        if isValidatingBedrock {
                            ProgressView()
                                .scaleEffect(0.7)
                            Text("Validating...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else if let valid = bedrockCredsValid {
                            Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(valid ? .green : .red)
                            Text(valid ? "API key valid" : "API key invalid")
                                .font(.caption)
                                .foregroundColor(valid ? .green : .red)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.yellow)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.yellow)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingBedrock = true
                            let region = AWSBedrockRegion(rawValue: selectedBedrockRegion) ?? .usEast1
                            bedrockCredsValid = await CloudModelClient().validateBedrockBearerToken(bedrockAPIKey, region: region)
                            isValidatingBedrock = false
                        }
                    }
                }
            } else {
                // Access Key ID
                HStack {
                    Image(systemName: "key.fill")
                        .foregroundColor(.orange)
                        .frame(width: 20)
                    Group {
                        if showBedrockAccessKey {
                            TextField("AWS Access Key ID", text: $bedrockAccessKeyID)
                        } else {
                            SecureField("AWS Access Key ID", text: $bedrockAccessKeyID)
                        }
                    }
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                    Button(action: { showBedrockAccessKey.toggle() }) {
                        Image(systemName: showBedrockAccessKey ? "eye.slash.fill" : "eye.fill")
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }

                // Secret Access Key
                HStack {
                    Image(systemName: "key.horizontal.fill")
                        .foregroundColor(.orange)
                        .frame(width: 20)
                    Group {
                        if showBedrockSecretKey {
                            TextField("AWS Secret Access Key", text: $bedrockSecretAccessKey)
                        } else {
                            SecureField("AWS Secret Access Key", text: $bedrockSecretAccessKey)
                        }
                    }
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                    Button(action: { showBedrockSecretKey.toggle() }) {
                        Image(systemName: showBedrockSecretKey ? "eye.slash.fill" : "eye.fill")
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }

                // Session Token
                HStack {
                    Image(systemName: "clock.badge.checkmark.fill")
                        .foregroundColor(.orange)
                        .frame(width: 20)
                    SecureField("Session Token (optional, for temp credentials)", text: $bedrockSessionToken)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }

                if !bedrockAccessKeyID.isEmpty && !bedrockSecretAccessKey.isEmpty {
                    HStack {
                        if isValidatingBedrock {
                            ProgressView()
                                .scaleEffect(0.7)
                            Text("Validating...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else if let valid = bedrockCredsValid {
                            Image(systemName: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(valid ? .green : .red)
                            Text(valid ? "AWS credentials valid" : "AWS credentials invalid")
                                .font(.caption)
                                .foregroundColor(valid ? .green : .red)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.yellow)
                            Text("Credentials entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.yellow)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingBedrock = true
                            let creds = AWSCredentials(
                                accessKeyID: bedrockAccessKeyID,
                                secretAccessKey: bedrockSecretAccessKey,
                                sessionToken: bedrockSessionToken.isEmpty ? nil : bedrockSessionToken
                            )
                            let region = AWSBedrockRegion(rawValue: selectedBedrockRegion) ?? .usEast1
                            bedrockCredsValid = await CloudModelClient().validateBedrockCredentials(creds, region: region)
                            isValidatingBedrock = false
                        }
                    }
                }
            }

            // Region picker
            HStack {
                Image(systemName: "globe")
                    .foregroundColor(.orange)
                    .frame(width: 20)
                Picker("Region", selection: $selectedBedrockRegion) {
                    let allowedRegions = fortressMode.isEnabled
                        ? FortressMode.shared.allowedBedrockRegions()
                        : AWSBedrockRegion.allCases
                    ForEach(allowedRegions, id: \.rawValue) { region in
                        Text("\(region.displayName) (\(region.rawValue))")
                            .tag(region.rawValue)
                    }
                }
            }

            // FIPS toggle
            Toggle(isOn: $bedrockUseFIPS) {
                HStack {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(.orange)
                    VStack(alignment: .leading) {
                        Text("Use FIPS endpoints")
                        Text("Required for some compliance frameworks")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Button(action: {
                NSWorkspace.shared.open(URL(string: "https://console.aws.amazon.com/bedrock/")!)
            }) {
                HStack {
                    Image(systemName: "arrow.up.right.square.fill")
                        .foregroundColor(.orange)
                    Text("Open AWS Bedrock Console")
                        .foregroundColor(.accentColor)
                    Spacer()
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private var passphraseManagementSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "key.radiowaves.forward.fill")
                    .foregroundColor(.indigo)
                    .font(.title3)
                Text("Encryption Passphrase")
                    .font(.headline)
                Spacer()
            }

            Text("Manage the passphrase used to encrypt private conversations")
                .font(.caption)
                .foregroundColor(.secondary)

            Button(action: {
                showPassphraseManagement = true
            }) {
                HStack {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(.indigo)
                    Text("Manage Passphrase")
                        .foregroundColor(.accentColor)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showPassphraseManagement) {
                PassphraseManagementView()
            }
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Privacy Notice
    private var privacyNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.yellow)
                Text("Privacy Notice")
                    .font(.headline)
            }

            Text("API requests are sent to cloud providers and are subject to their terms of service and privacy policies. Local models (Ollama, Draw Things) keep your data on your device.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Support & Feedback
    // The Mac settings screen is a ScrollView of hand-rolled cards, not a Form,
    // so the `Section`-based MillerKit API would collapse to nothing here. The
    // row-based variants are the container-agnostic ones.
    private var supportAndFeedbackSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "lifepreserver")
                    .foregroundColor(.accentColor)
                Text("Feedback & Support")
                    .font(.headline)
            }

            SupportRows(app: .ari)

            Divider()

            LoveThisAppRows(app: .ari)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Helper Functions
    private func loadAvailableModels() async {
        await fetchOllamaModels()
        await fetchCustomEndpointModels()
        await fetchDrawThingsModels()
    }

    private func fetchOllamaModels() async {
        guard !isLoadingOllamaModels else { return }

        await MainActor.run {
            isLoadingOllamaModels = true
            ollamaCheckError = nil
            ollamaCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let models = try await client.fetchOllamaModelsThrowing(baseURL: ollamaURL)
            await MainActor.run {
                availableOllamaModels = models
                ollamaCheckSucceeded = true
                ollamaCheckError = nil
                if !models.isEmpty && selectedOllamaModel.isEmpty {
                    selectedOllamaModel = models[0]
                }
                isLoadingOllamaModels = false
            }
        } catch {
            await MainActor.run {
                availableOllamaModels = []
                ollamaCheckSucceeded = false
                ollamaCheckError = error.localizedDescription
                isLoadingOllamaModels = false
            }
        }
    }
    

    private func fetchCustomEndpointModels() async {
        if isLoadingCustomEndpointModels { return }
        guard !customEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await MainActor.run {
                availableCustomEndpointModels = []
                customEndpointCheckSucceeded = false
                customEndpointCheckError = nil
            }
            return
        }

        await MainActor.run {
            isLoadingCustomEndpointModels = true
            customEndpointCheckError = nil
            customEndpointCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let models = try await client.fetchOpenAICompatibleModelsThrowing(
                baseURL: customEndpointURL,
                apiKey: customEndpointKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            await MainActor.run {
                availableCustomEndpointModels = models
                CustomEndpointSettings.cachedModels = models
                customEndpointCheckSucceeded = true
                customEndpointCheckError = nil
                // Adopt a model when none is chosen, or when the chosen one is
                // no longer served — LM Studio users swap loaded models often.
                if !models.isEmpty,
                   selectedCustomEndpointModel.isEmpty || !models.contains(selectedCustomEndpointModel) {
                    selectedCustomEndpointModel = models[0]
                }
                isLoadingCustomEndpointModels = false
            }
        } catch {
            await MainActor.run {
                availableCustomEndpointModels = []
                customEndpointCheckSucceeded = false
                customEndpointCheckError = error.localizedDescription
                isLoadingCustomEndpointModels = false
            }
        }
    }

    private func fetchDrawThingsModels() async {
        guard !isLoadingDrawThingsModels else { return }

        await MainActor.run {
            isLoadingDrawThingsModels = true
            drawThingsCheckError = nil
            drawThingsCheckSucceeded = false
        }

        let client = CloudModelClient()
        do {
            let catalog = try await client.fetchDrawThingsCatalog()
            await MainActor.run {
                availableDrawThingsModels = catalog.models.map(\.name)
                drawThingsCheckSucceeded = true
                drawThingsCheckError = nil
                DrawThingsSelection.apply(catalog)
                selectedDrawThingsModel = UserDefaults.standard.string(forKey: "DrawThings_Model") ?? ""
                isLoadingDrawThingsModels = false
            }
        } catch {
            await MainActor.run {
                availableDrawThingsModels = []
                drawThingsCheckSucceeded = false
                drawThingsCheckError = error.localizedDescription
                isLoadingDrawThingsModels = false
            }
        }
    }
}
#endif // os(macOS)


// MARK: - Apple Intelligence status (shared between iOS and macOS settings)

/// Availability status for the system on-device foundation model.
/// No credentials needed — everything runs on-device.
struct AppleIntelligenceStatusRow: View {
    var body: some View {
        let availability = ChatBackendSelector.foundationModelsBackend()?.availability
        VStack(alignment: .leading, spacing: 8) {
            Text("Apple's on-device foundation model (FoundationModels framework). Private by design: prompts never leave this device and no API key is required.")
                .font(.caption)
                .foregroundColor(.secondary)
            // Image input is genuinely reduced on this SDK, not absent. Stating
            // the mechanism here means the capability isn't oversold in the one
            // place users go to understand what a provider can do.
            Text("Image attachments: supported via on-device analysis. This model can't see images directly, so attached images are read with Apple's Vision framework — text, tables, lists, barcodes and subject matter — and described to the model. Nothing leaves your device.")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                switch availability {
                case .available:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Ready — select \"Apple Intelligence\" from the model menu in chat.")
                        .font(.caption)
                case .unavailable(let reason):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.yellow)
                    Text(reason.userMessage)
                        .font(.caption)
                case nil:
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                    Text("Not supported by this version of the operating system.")
                        .font(.caption)
                }
            }
        }
    }
}

/// Form section wrapper used by the iOS settings form.
struct AppleIntelligenceSettingsSection: View {
    var body: some View {
        if ChatBackendSelector.supportsFoundationModels {
            Section(header:
                HStack {
                    Image(systemName: "apple.intelligence")
                    Text("Apple Intelligence")
                        .font(.headline)
                }
            ) {
                AppleIntelligenceStatusRow()
            }
        }
    }
}

// MARK: - Local Inference API

/// Settings UI for the loopback inference API (LocalInferenceServer).
///
/// Deliberately blunt about what enabling this does: it turns Ari into a local
/// API server that other processes on this Mac can drive, spending the user's
/// API credits. Off by default; the token is required on every request.
struct LocalInferenceAPISettingsSection: View {
    @ObservedObject private var server = LocalInferenceServer.shared
    @AppStorage(LocalInferenceServer.enabledDefaultsKey) private var enabled: Bool = false
    @AppStorage(LocalInferenceServer.portDefaultsKey) private var port: Int = Int(LocalInferenceServer.defaultPort)
    @State private var showToken = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable local inference API")
                    Text("Lets developer tools on this device run prompts through any model Ari can reach.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: enabled) { _, isOn in
                if isOn {
                    server.ensureToken()
                    try? server.start(port: UInt16(port))
                } else {
                    server.stop()
                }
            }

            if enabled {
                HStack(spacing: 6) {
                    Circle()
                        .fill(server.isRunning ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(server.isRunning
                         ? "Listening on 127.0.0.1:\(String(server.boundPort))"
                         : "Starting…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let error = server.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.red)
                }

                // Token row
                VStack(alignment: .leading, spacing: 4) {
                    Text("Access token")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack {
                        Text(showToken ? (server.currentToken ?? "—") : "••••••••••••••••")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(showToken ? "Hide" : "Show") { showToken.toggle() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        Button(copied ? "Copied" : "Copy") {
                            copyToken()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    Button("Regenerate token") {
                        _ = server.regenerateToken()
                        showToken = false
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                    .foregroundColor(.orange)
                }

                Text("Every request must send `Authorization: Bearer <token>`. The API is reachable only from this device (127.0.0.1) and never from the network.")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Text("Tool calling is prompt-based: Ari has no native function-calling, so tool schemas are rendered into the prompt and calls parsed from the model's text. Reliability varies by model — small on-device models often cannot follow it.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
        .onAppear { server.startIfEnabled() }
    }

    private func copyToken() {
        guard let token = server.currentToken else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        #else
        UIPasteboard.general.string = token
        #endif
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}
