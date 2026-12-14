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

// MARK: - Settings hub

/// The hub's categories. One enum for both platforms so the iOS list and the
/// macOS sidebar can't drift apart. "API Settings" had grown into a single
/// scroll of API keys, local-model knobs, privacy switches, device sync and
/// support links; each of those is now its own page.
enum SettingsCategory: String, CaseIterable, Identifiable {
    case cloudProviders
    case selfHosted
    case localModels
    /// Voices, the enhancement models, and the invisible mark.
    ///
    /// Its own page because it was previously appended to the Local Models
    /// case — which never renders: that category short-circuits to
    /// ModelManagementView before `categorySections` is consulted, on both
    /// platforms. Everything in it had been unreachable since it was written.
    case media
    case privacy
    case devices
    /// Miller Suite status and paywall (the paid Ari features).
    case suite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cloudProviders: return String(localized: "Cloud Providers")
        case .selfHosted:     return String(localized: "Self-Hosted & Network")
        case .localModels:    return String(localized: "Local Models")
        case .media:          return String(localized: "Voice & Media")
        case .privacy:        return String(localized: "Privacy & Security")
        case .devices:        return String(localized: "Devices & Dispatch")
        case .suite:          return String(localized: "Miller Suite")
        }
    }

    var subtitle: String {
        switch self {
        case .cloudProviders: return String(localized: "Apple Intelligence, OpenAI, Anthropic, Gemini, Grok, AWS Bedrock")
        case .selfHosted:     return String(localized: "Ollama, Draw Things, ComfyUI, LocalAI, custom endpoints, local inference API")
        case .localModels:    return String(localized: "Download and manage on-device models")
        case .media:          return String(localized: "Spoken replies, on-device pictures, enhancement models, generated-image mark")
        case .privacy:        return String(localized: "Fortress Mode, encryption passphrase, image indexing")
        case .devices:        return String(localized: "Direct Device Link and dispatch priority")
        case .suite:          return String(localized: "One subscription for every app, plus a one-time unlock for Ari")
        }
    }

    var icon: String {
        switch self {
        case .cloudProviders: return "cloud.fill"
        case .selfHosted:     return "server.rack"
        case .localModels:    return "cpu"
        case .media:          return "waveform"
        case .privacy:        return "lock.shield.fill"
        case .devices:        return "antenna.radiowaves.left.and.right"
        case .suite:          return "square.stack.3d.up.fill"
        }
    }

    var tint: Color {
        switch self {
        case .cloudProviders: return .blue
        case .selfHosted:     return .purple
        case .localModels:    return .gray
        case .media:          return .orange
        case .privacy:        return .red
        case .devices:        return .teal
        case .suite:          return .indigo
        }
    }
}

/// One row of the hub: tinted icon tile, title, one-line summary.
struct SettingsCategoryRow: View {
    let category: SettingsCategory

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: category.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(category.tint))
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                Text(category.subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

struct APISettingsView: View {
    var body: some View {
        Group {
            #if os(macOS)
            APISettingsViewMacOS()
            #else
            APISettingsViewiOS()
            #endif
        }
        // Settings holds the local-model pages; this lets the model cap and locked providers present from here.
        .ariSuitePaywallHost()
    }
}

struct APISettingsViewiOS: View {
    @Environment(\.dismiss) var dismiss
    /// Opens straight onto one category page instead of the hub. Nothing in the
    /// app sets it; it lets a hosted test render a page without navigating.
    let initialCategory: SettingsCategory?
    init(initialCategory: SettingsCategory? = nil) { self.initialCategory = initialCategory }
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
    @AppStorage("SelectedBedrockModel") private var selectedBedrockModel: String = "anthropic.claude-sonnet-5-5"
    @AppStorage("BedrockUseFIPS") private var bedrockUseFIPS: Bool = false
    @AppStorage("BedrockAuthMode") private var bedrockAuthMode: String = "iam"

    // Fortress Mode
    @ObservedObject private var fortressMode = FortressMode.shared
    @AppStorage("FortressMode_Enabled") private var fortressModeEnabled: Bool = false
    @AppStorage("FortressMode_GovCloudOnly") private var fortressModeGovCloudOnly: Bool = false

    // Validation state
    @State private var openAIKeyValid: Bool? = nil
    @State private var grokKeyValid: Bool? = nil
    /// Why a key was refused, or why we couldn't tell, keyed by provider.
    @State private var keyIssues: [String: String] = [:]
    /// The full verdict, so the badge can tell "wrong key" from "no credit".
    @State private var keyChecks: [String: APIKeyCheck] = [:]

    /// What colour a key badge should be.
    ///
    /// An account out of credit gets orange, not red: the key is fine and red
    /// beside a key means "this key is wrong", which sends people off to issue
    /// a replacement that fails identically.
    private func badgeColor(_ check: APIKeyCheck?, valid: Bool) -> Color {
        switch check {
        case .valid: return .green
        case .outOfCredit: return .orange
        case .rejected: return .red
        case .unreachable: return .purple
        case nil: return valid ? .green : .red
        }
    }

    private func badgeText(_ check: APIKeyCheck?, valid: Bool, issue: String?) -> String {
        if case .valid = check { return "API key valid" }
        if check == nil, valid { return "API key valid" }
        return issue ?? (valid ? "API key valid" : "API key invalid")
    }

    @State private var anthropicKeyValid: Bool? = nil
    @State private var geminiKeyValid: Bool? = nil
    @State private var bedrockCredsValid: Bool? = nil
    @State private var isValidatingOpenAI = false
    @State private var isValidatingGrok = false
    @State private var isValidatingAnthropic = false
    @State private var isValidatingGemini = false
    @State private var isValidatingBedrock = false

    @AppStorage("SelectedLocalModel") private var selectedLocalModel = "gemma-4-e2b-it-4bit"
    /// Miller Suite: re-renders the gated sections when the entitlement changes.
    @ObservedObject private var ariSuite = AriSuite.shared

    var body: some View {
        NavigationView {
            if let initialCategory {
                categoryPage(initialCategory)
            } else {
                List {
                    ForEach(SettingsCategory.allCases) { category in
                        NavigationLink {
                            categoryPage(category)
                        } label: {
                            SettingsCategoryRow(category: category)
                        }
                    }
                }
                .navigationTitle("Settings")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        #if os(iOS)
        // A sheet on iPad would otherwise open as a split view with an empty
        // detail column.
        .navigationViewStyle(StackNavigationViewStyle())
        #endif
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


    // MARK: - Hub pages

    /// Local Models is the model manager itself, hosted inside the hub's
    /// navigation; every other category is a Form of the sections below.
    @ViewBuilder
    private func categoryPage(_ category: SettingsCategory) -> some View {
        Group {
            if category == .localModels {
                ModelManagementView(embedded: true, selectedLocalModel: $selectedLocalModel)
            } else {
                Form {
                    categorySections(category)
                }
                .navigationTitle(category.title)
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func categorySections(_ category: SettingsCategory) -> some View {
        switch category {
        case .cloudProviders:
            introText
                .font(.footnote)
                .foregroundColor(.secondary)
            AppleIntelligenceSettingsSection()
            openAISection
            grokSection
            anthropicSection
            geminiSection
            bedrockSection
        case .selfHosted:
            ollamaSection
            customEndpointSection
            if ariSuite.isPro {
                drawThingsSection
                comfyUISection
                localAISection
            } else {
                AriLockedPanel(feature: .selfHostedMedia)
            }
            #if os(macOS)
            serverWakeFormSection
            #endif
            localInferenceAPISection
        case .localModels:
            EmptyView()
        case .media:
            MediaModelSettingsView()
        case .privacy:
            fortressModeSection
            passphraseSection
            imagesAndSearchSection
            privacyNoticeSection
        case .devices:
            if ariSuite.isPro {
                directDeviceLinkSection
            } else {
                AriLockedPanel(feature: .remoteDispatch)
            }
        case .suite:
            AriSuiteSettingsPage()
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var introText: some View {
        Text("Use this page to enter your own API Credentials for your own AI Provider Accounts. Ari Helper does not collect any data from you. Using cloud and networked models makes connections to these services directly. Using this feature does not unlock any additional functionality that cannot be achieved with free and open source models through local, Ollama, or Draw Things models.")
    }

    @ViewBuilder
    private var openAISection: some View {
        Section(header:
            HStack {
                Image(systemName: "brain.head.profile")
                    .foregroundColor(.green)
                Text("OpenAI")
                    .font(.headline)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Access GPT-6, GPT-5, and GPT Image models")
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
                            // The provider's own words when there are any: a bare
                            // "invalid" sends people off to re-issue a key that
                            // was never the problem.
                            Text(valid ? "API key valid" : (keyIssues["openAI"] ?? "API key invalid"))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.purple)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingOpenAI = true
                            let check = await CloudModelClient().checkOpenAIKey(openAIKey)
                            openAIKeyValid = check.keyIsGood
                            keyIssues["openAI"] = check.explanation
                            keyChecks["openAI"] = check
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
        
    }

    @ViewBuilder
    private var grokSection: some View {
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
                            // The provider's own words when there are any: a bare
                            // "invalid" sends people off to re-issue a key that
                            // was never the problem.
                            Text(valid ? "API key valid" : (keyIssues["grok"] ?? "API key invalid"))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.purple)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingGrok = true
                            let check = await CloudModelClient().checkGrokKey(grokKey)
                            grokKeyValid = check.keyIsGood
                            keyIssues["grok"] = check.explanation
                            keyChecks["grok"] = check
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
        
    }

    @ViewBuilder
    private var anthropicSection: some View {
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
                            // The provider's own words when there are any: a bare
                            // "invalid" sends people off to re-issue a key that
                            // was never the problem.
                            Text(valid ? "API key valid" : (keyIssues["anthropic"] ?? "API key invalid"))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.purple)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingAnthropic = true
                            let check = await CloudModelClient().checkAnthropicKey(anthropicKey)
                            anthropicKeyValid = check.keyIsGood
                            keyIssues["anthropic"] = check.explanation
                            keyChecks["anthropic"] = check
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
    }

    @ViewBuilder
    private var geminiSection: some View {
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
                            // The provider's own words when there are any: a bare
                            // "invalid" sends people off to re-issue a key that
                            // was never the problem.
                            Text(valid ? "API key valid" : (keyIssues["gemini"] ?? "API key invalid"))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Image(systemName: "questionmark.circle.fill")
                                .foregroundColor(.purple)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
                        }
                    }
                    .onTapGesture {
                        Task {
                            isValidatingGemini = true
                            let check = await CloudModelClient().checkGeminiKey(geminiKey)
                            geminiKeyValid = check.keyIsGood
                            keyIssues["gemini"] = check.explanation
                            keyChecks["gemini"] = check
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
    }

    @ViewBuilder
    private var ollamaSection: some View {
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
        
    }

    @ViewBuilder
    private var customEndpointSection: some View {
        Section(header:
            HStack {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundColor(.purple)
                Text("Custom Endpoints (OpenAI-Compatible)")
                    .font(.headline)
            }
        ) {
            CustomEndpointsSettingsView()
                .padding(.vertical, 4)
        }
        
    }

    @ViewBuilder
    private var drawThingsSection: some View {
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
        
    }

    @ViewBuilder
    private var comfyUISection: some View {
        Section(header:
            HStack {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted").foregroundColor(.orange)
                Text("ComfyUI (Self-Hosted)").font(.headline)
            }
        ) {
            ComfyUISettingsView().padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var localAISection: some View {
        Section(header:
            HStack {
                Image(systemName: "cpu").foregroundColor(.teal)
                Text("LocalAI (Self-Hosted)").font(.headline)
            }
        ) {
            LocalAISettingsView().padding(.vertical, 4)
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var serverWakeFormSection: some View {
        Section(header:
            HStack {
                Image(systemName: "powersleep").foregroundColor(.indigo)
                Text("Wake a Sleeping Server").font(.headline)
            }
        ) {
            ServerWakeSettingsView().padding(.vertical, 4)
        }
    }
    #endif

    @ViewBuilder
    private var fortressModeSection: some View {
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
                Text("Prevents data from being sent to third-party cloud AI providers. Only local models, Ollama, Draw Things, AWS Bedrock (your own account), and custom endpoints, ComfyUI or LocalAI on your own network are allowed.")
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

                    Text("Allowed providers: Local, Ollama, Draw Things, AWS Bedrock, and self-hosted servers on your network")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var imagesAndSearchSection: some View {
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
    }

    @ViewBuilder
    private var bedrockSection: some View {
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
                                    .foregroundColor(.purple)
                                Text("API key entered - tap to validate")
                                    .font(.caption)
                                    .foregroundColor(.purple)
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
                                    .foregroundColor(.purple)
                                Text("Credentials entered - tap to validate")
                                    .font(.caption)
                                    .foregroundColor(.purple)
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
                // The model list comes from Bedrock itself: ask again whenever
                // these settings are shown or the region changes.
                .task { await BedrockModelCatalog.refresh() }
                .onChange(of: selectedBedrockRegion) { _, _ in
                    Task { await BedrockModelCatalog.refresh() }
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
    }

    @ViewBuilder
    private var passphraseSection: some View {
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
    }

    @ViewBuilder
    private var localInferenceAPISection: some View {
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
    }

    @ViewBuilder
    private var directDeviceLinkSection: some View {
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
    }

    @ViewBuilder
    private var privacyNoticeSection: some View {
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
                        .foregroundColor(.purple)
                    Text("API requests are sent to cloud providers")
                        .font(.caption)
                }
            }
            .foregroundColor(.secondary)
            .padding(.vertical, 4)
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
    @ObservedObject private var dispatchGate = DispatchGate.shared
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
    @AppStorage("SelectedBedrockModel") private var selectedBedrockModel: String = "anthropic.claude-sonnet-5-5"
    @AppStorage("BedrockUseFIPS") private var bedrockUseFIPS: Bool = false
    @AppStorage("BedrockAuthMode") private var bedrockAuthMode: String = "iam"

    // Fortress Mode
    @ObservedObject private var fortressMode = FortressMode.shared
    @AppStorage("FortressMode_Enabled") private var fortressModeEnabled: Bool = false
    @AppStorage("FortressMode_GovCloudOnly") private var fortressModeGovCloudOnly: Bool = false

    // Validation state
    @State private var openAIKeyValid: Bool? = nil
    @State private var grokKeyValid: Bool? = nil
    /// Why a key was refused, or why we couldn't tell, keyed by provider.
    @State private var keyIssues: [String: String] = [:]
    /// The full verdict, so the badge can tell "wrong key" from "no credit".
    @State private var keyChecks: [String: APIKeyCheck] = [:]

    /// What colour a key badge should be.
    ///
    /// An account out of credit gets orange, not red: the key is fine and red
    /// beside a key means "this key is wrong", which sends people off to issue
    /// a replacement that fails identically.
    private func badgeColor(_ check: APIKeyCheck?, valid: Bool) -> Color {
        switch check {
        case .valid: return .green
        case .outOfCredit: return .orange
        case .rejected: return .red
        case .unreachable: return .purple
        case nil: return valid ? .green : .red
        }
    }

    private func badgeText(_ check: APIKeyCheck?, valid: Bool, issue: String?) -> String {
        if case .valid = check { return "API key valid" }
        if check == nil, valid { return "API key valid" }
        return issue ?? (valid ? "API key valid" : "API key invalid")
    }

    @State private var anthropicKeyValid: Bool? = nil
    @State private var geminiKeyValid: Bool? = nil
    @State private var bedrockCredsValid: Bool? = nil
    @State private var isValidatingOpenAI = false
    @State private var isValidatingGrok = false
    @State private var isValidatingAnthropic = false
    @State private var isValidatingGemini = false
    @State private var isValidatingBedrock = false

    @AppStorage("SelectedLocalModel") private var selectedLocalModel = "gemma-4-e2b-it-4bit"
    /// Miller Suite: re-renders the gated sections when the entitlement changes.
    @ObservedObject private var ariSuite = AriSuite.shared
    @State private var selectedCategory: SettingsCategory = .cloudProviders

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Divider()
            hubContent
        }
        .frame(minWidth: 840, idealWidth: 940, maxWidth: 1100, minHeight: 540, idealHeight: 680)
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


    // MARK: - Hub layout

    // Split out of `body`: the title bar + sidebar + detail in one expression
    // pushed the type-checker over its budget.
    private var titleBar: some View {
        HStack {
            Text("Settings")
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
    }

    /// Sidebar of categories, detail on the right. Support & Feedback is
    /// deliberately gone from here — it is a top-level menu item.
    private var hubContent: some View {
        HStack(spacing: 0) {
            List(selection: $selectedCategory) {
                ForEach(SettingsCategory.allCases) { category in
                    SettingsCategoryRow(category: category)
                        .tag(category)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 240)

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if selectedCategory == .localModels {
            ModelManagementView(embedded: true, selectedLocalModel: $selectedLocalModel)
        } else {
            ScrollView {
                VStack(spacing: 20) {
                    categorySections(selectedCategory)
                }
                .padding(20)
            }
        }
    }

    // MARK: - Hub pages

    @ViewBuilder
    private func categorySections(_ category: SettingsCategory) -> some View {
        switch category {
        case .cloudProviders:
            Text("Use this page to enter your own API Credentials for your own AI Provider Accounts. Ari Helper does not collect any data from you. Using cloud and networked models makes connections to these services directly. Using this feature does not unlock any additional functionality that cannot be achieved with free and open source models through local, Ollama, or Draw Things models.")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            appleIntelligenceSection
            openAISection
            grokSection
            anthropicSection
            claudeAgentSection
            geminiSection
            bedrockSection
        case .selfHosted:
            ollamaSection
            customEndpointSection
            if ariSuite.isPro {
                drawThingsSection
                comfyUISection
                localAISection
            } else {
                AriLockedPanel(feature: .selfHostedMedia)
            }
            #if os(macOS)
            serverWakeSection
            #endif
            localInferenceAPISection
        case .localModels:
            EmptyView()
        case .media:
            MediaModelSettingsView()
        case .privacy:
            fortressModeSection
            passphraseManagementSection
            imagesAndSearchSection
            privacyNotice
        case .devices:
            if ariSuite.isPro {
                directDeviceLinkSection
            } else {
                AriLockedPanel(feature: .remoteDispatch)
            }
        case .suite:
            AriSuiteSettingsPage()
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
            
            Text("Access GPT-6, GPT-5, and GPT Image models")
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
                        Image(systemName: keyChecks["openAI"]?.symbol ?? (valid ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundColor(badgeColor(keyChecks["openAI"], valid: valid))
                        Text(badgeText(keyChecks["openAI"], valid: valid, issue: keyIssues["openAI"]))
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.purple)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.purple)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingOpenAI = true
                        let check = await CloudModelClient().checkOpenAIKey(openAIKey)
                            openAIKeyValid = check.keyIsGood
                            keyIssues["openAI"] = check.explanation
                            keyChecks["openAI"] = check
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
                        Image(systemName: keyChecks["grok"]?.symbol ?? (valid ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundColor(badgeColor(keyChecks["grok"], valid: valid))
                        Text(badgeText(keyChecks["grok"], valid: valid, issue: keyIssues["grok"]))
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.purple)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.purple)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingGrok = true
                        let check = await CloudModelClient().checkGrokKey(grokKey)
                            grokKeyValid = check.keyIsGood
                            keyIssues["grok"] = check.explanation
                            keyChecks["grok"] = check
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
                        Image(systemName: keyChecks["anthropic"]?.symbol ?? (valid ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundColor(badgeColor(keyChecks["anthropic"], valid: valid))
                        Text(badgeText(keyChecks["anthropic"], valid: valid, issue: keyIssues["anthropic"]))
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.purple)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.purple)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingAnthropic = true
                        let check = await CloudModelClient().checkAnthropicKey(anthropicKey)
                            anthropicKeyValid = check.keyIsGood
                            keyIssues["anthropic"] = check.explanation
                            keyChecks["anthropic"] = check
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
                        Image(systemName: keyChecks["gemini"]?.symbol ?? (valid ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundColor(badgeColor(keyChecks["gemini"], valid: valid))
                        Text(badgeText(keyChecks["gemini"], valid: valid, issue: keyIssues["gemini"]))
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption)
                            .foregroundColor(valid ? .green : .red)
                    } else {
                        Image(systemName: "questionmark.circle.fill")
                            .foregroundColor(.purple)
                        Text("API key entered - tap to validate")
                            .font(.caption)
                            .foregroundColor(.purple)
                    }
                }
                .onTapGesture {
                    Task {
                        isValidatingGemini = true
                        let check = await CloudModelClient().checkGeminiKey(geminiKey)
                            geminiKeyValid = check.keyIsGood
                            keyIssues["gemini"] = check.explanation
                            keyChecks["gemini"] = check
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
            if !availableOllamaModels.isEmpty || ollamaCheckSucceeded {
                ThisMacLoopbackNote(urlString: ollamaURL)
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
    

    // MARK: - Custom OpenAI-Compatible Endpoints Section
    private var customEndpointSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundColor(.purple)
                    .font(.title3)
                Text("Custom Endpoints (OpenAI-Compatible)")
                    .font(.headline)
                Spacer()
            }

            CustomEndpointsSettingsView()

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
            if !availableDrawThingsModels.isEmpty || drawThingsCheckSucceeded {
                ThisMacLoopbackNote(urlString: drawThingsURL)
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

    // MARK: - ComfyUI / LocalAI Sections
    private var comfyUISection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .foregroundColor(.orange)
                    .font(.title3)
                Text("ComfyUI (Self-Hosted)")
                    .font(.headline)
                Spacer()
            }
            ComfyUISettingsView()
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

    #if os(macOS)
    private var serverWakeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "powersleep")
                    .foregroundColor(.indigo)
                    .font(.title3)
                Text("Wake a Sleeping Server")
                    .font(.headline)
                Spacer()
            }
            ServerWakeSettingsView()
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }
    #endif

    private var localAISection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "cpu")
                    .foregroundColor(.teal)
                    .font(.title3)
                Text("LocalAI (Self-Hosted)")
                    .font(.headline)
                Spacer()
            }
            LocalAISettingsView()
        }
        .padding()
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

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

            Text("When your devices are on the same Wi-Fi, they talk to each other directly instead of routing through iCloud: conversations and their attachments arrive in about a second, and dispatched prompts stream as they are written. Private conversations stay encrypted the whole way, and iCloud still carries anything the local link misses.")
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

            Divider()

            HStack {
                Image(systemName: "person.crop.circle.badge.clock")
                    .foregroundColor(.blue)
                    .font(.title3)
                Text("Dispatch Priority")
                    .font(.headline)
                Spacer()
            }

            Text("When this device runs prompts dispatched from your other devices. Judged only from whether you have prompts of your own running and — for the idle mode — how long since any input, never from what you type or click.")
                .font(.caption)
                .foregroundColor(.secondary)

            Picker("Run dispatched prompts", selection: $dispatchGate.mode) {
                ForEach(DispatchPriorityMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.menu)

            Text(dispatchGate.mode.help)
                .font(.caption)
                .foregroundColor(.secondary)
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

            Text("Prevents data from being sent to third-party cloud AI providers. Only local models, Ollama, Draw Things, AWS Bedrock (your own account), and custom endpoints, ComfyUI or LocalAI on your own network are allowed.")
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

                Text("Allowed providers: Local, Ollama, Draw Things, AWS Bedrock, and self-hosted servers on your network")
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
                                .foregroundColor(.purple)
                            Text("API key entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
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
                                .foregroundColor(.purple)
                            Text("Credentials entered - tap to validate")
                                .font(.caption)
                                .foregroundColor(.purple)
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
            // The model list comes from Bedrock itself: ask again whenever
            // these settings are shown or the region changes.
            .task { await BedrockModelCatalog.refresh() }
            .onChange(of: selectedBedrockRegion) { _, _ in
                Task { await BedrockModelCatalog.refresh() }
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
                    .foregroundColor(.purple)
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
        let backend = ChatBackendSelector.foundationModelsBackend()
        let availability = backend?.availability
        VStack(alignment: .leading, spacing: 8) {
            Text("Apple's on-device foundation model (FoundationModels framework). Private by design: prompts never leave this device and no API key is required.")
                .font(.caption)
                .foregroundColor(.secondary)
            // Describe whichever image path is actually in use. On OS 27 the
            // model sees the image itself; on OS 26 it reads a Vision-derived
            // description. Hardcoding either one would misinform half the users.
            if let support = backend?.imageSupport {
                Text(support == .native
                     ? String(localized: "Image attachments: fully supported. Attached images are sent to the on-device model directly — it sees the image itself, and nothing leaves your device.")
                     : (support.userExplanation ?? ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 6) {
                switch availability {
                case .available:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Ready — select \"Apple Intelligence\" from the model menu in chat.")
                        .font(.caption)
                case .unavailable(let reason):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.purple)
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
        // The token spends the user's cloud API credit, so it is marked concealed (clipboard
        // managers skip it), kept off Universal Clipboard, and removed again after 30 s unless
        // something else was copied meanwhile.
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(token, forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let changeCount = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            if NSPasteboard.general.changeCount == changeCount { NSPasteboard.general.clearContents() }
        }
        #else
        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: token]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)])
        #endif
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}
