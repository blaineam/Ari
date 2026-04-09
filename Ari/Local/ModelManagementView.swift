//
//  ModelManagementView.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import SwiftUI

struct ModelManagementView: View {
    @Environment(\.dismiss) var dismiss
    @Binding var selectedLocalModel: String
    @State private var downloadedModels: [(name: String, size: String)] = []
    @ObservedObject private var downloader = MLXModelDownloader.shared // Progress tracked here
    @State private var showingDownloadAlert = false
    @State private var modelToDownload = ""
    @State private var showingCustomURLSheet = false
    @State private var customModelURL = ""
    @State private var customModelName = ""
    @State private var showingTemplateCustomization = false
    @State private var templateModelToCustomize = ""
    @State private var showingParamTuning = false
    @State private var paramTuningModelName = ""
    @State private var showingMmprojPicker = false
    @State private var modelForMmprojAssociation = ""
    @AppStorage("AppIntentsModel") private var appIntentsModel: String = "gemma-4-e2b-it-4bit"
    @ObservedObject private var mmprojManager = LlamaMultimodalManager.shared
    // MLX models from mlx-community on HuggingFace (all repo IDs verified)
    // estimatedMB = approximate weight file size on disk (≈ GPU memory needed at 4-bit)
    struct AvailableModel {
        let name: String
        let repoID: String
        let estimatedMB: Int  // approximate weight file size in MB
        let isBundled: Bool
    }

    let allAvailableModels: [AvailableModel] = [
        // Bundled — already in app bundle, never needs downloading
        AvailableModel(name: "gemma-4-e2b-it-4bit",                                   repoID: "mlx-community/gemma-4-e2b-it-4bit",                                   estimatedMB: 3600, isBundled: true),
        // Small (fits any modern device)
        AvailableModel(name: "SmolVLM-500M-Instruct-bf16",                            repoID: "mlx-community/SmolVLM-500M-Instruct-bf16",                            estimatedMB: 500,  isBundled: false),
        AvailableModel(name: "DeepSeek-R1-Distill-Qwen-1.5B-4bit",                   repoID: "mlx-community/DeepSeek-R1-Distill-Qwen-1.5B-4bit",                   estimatedMB: 900,  isBundled: false),
        AvailableModel(name: "Phi-4-mini-reasoning-4bit",                             repoID: "mlx-community/Phi-4-mini-reasoning-4bit",                             estimatedMB: 2200, isBundled: false),
        AvailableModel(name: "Qwen3-4B-4bit",                                         repoID: "mlx-community/Qwen3-4B-4bit",                                         estimatedMB: 2400, isBundled: false),
        AvailableModel(name: "Qwen3.5-4B-4bit",                                       repoID: "mlx-community/Qwen3.5-4B-4bit",                                       estimatedMB: 2400, isBundled: false),
        AvailableModel(name: "Qwen2.5-VL-3B-Instruct-4bit",                          repoID: "mlx-community/Qwen2.5-VL-3B-Instruct-4bit",                          estimatedMB: 2000, isBundled: false),
        // Gemma 4 E4B — 4.5B effective, multimodal (image+text), 4-bit
        AvailableModel(name: "gemma-4-e4b-it-4bit",                                   repoID: "mlx-community/gemma-4-e4b-it-4bit",                                   estimatedMB: 5200, isBundled: false),
        // Gemma 4 26B MoE — 26B total, 4B active per token, multimodal
        AvailableModel(name: "gemma-4-26b-a4b-it-4bit",                               repoID: "mlx-community/gemma-4-26b-a4b-it-4bit",                               estimatedMB: 5000, isBundled: false),
        // Medium (need 6GB+ device RAM)
        AvailableModel(name: "Qwen2.5-7B-Instruct-4bit",                             repoID: "mlx-community/Qwen2.5-7B-Instruct-4bit",                             estimatedMB: 4200, isBundled: false),
        AvailableModel(name: "Qwen3-8B-4bit",                                         repoID: "mlx-community/Qwen3-8B-4bit",                                         estimatedMB: 4800, isBundled: false),
        AvailableModel(name: "Qwen3.5-9B-4bit",                                       repoID: "mlx-community/Qwen3.5-9B-4bit",                                       estimatedMB: 5400, isBundled: false),
        // Higher quality Gemma 4 (8-bit quantization, need 12GB+ RAM)
        AvailableModel(name: "gemma-4-e4b-it-8bit",                                   repoID: "mlx-community/gemma-4-e4b-it-8bit",                                   estimatedMB: 8500, isBundled: false),
        AvailableModel(name: "gemma-4-26b-a4b-it-8bit",                               repoID: "mlx-community/gemma-4-26b-a4b-it-8bit",                               estimatedMB: 8500, isBundled: false),
        // Large (need 16GB+ RAM)
        AvailableModel(name: "gemma-4-31b-it-4bit",                                   repoID: "mlx-community/gemma-4-31b-it-4bit",                                   estimatedMB: 18000, isBundled: false),
        AvailableModel(name: "Qwen3.5-27B-4bit",                                      repoID: "mlx-community/Qwen3.5-27B-4bit",                                      estimatedMB: 16000, isBundled: false),
        AvailableModel(name: "Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit",       repoID: "mlx-community/Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit",       estimatedMB: 16000, isBundled: false),
    ]

    /// Models that fit within this device's memory limit (with 20% load overhead)
    var deviceCompatibleModels: [AvailableModel] {
        let limit = LLM.deviceModelSizeLimitMB
        return allAvailableModels.filter { Int(Double($0.estimatedMB) * 1.2) <= limit }
    }

    // Legacy computed for backward compat with any remaining tuple references
    var availableModels: [(String, String)] {
        deviceCompatibleModels.map { ($0.name, $0.repoID) }
    }
    
    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            // Custom title bar for macOS
            HStack {
                Text("Model Management")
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
            
            // Main content
            ScrollView {
                VStack(spacing: 16) {
                    downloadedModelsSection
                    availableModelsSection
                    customModelSection
                    // Download progress is shown inline with download buttons

                    // Vision/Multimodal mmproj Section
                    mmprojSection
                }
                .padding()
            }
        }
        .frame(minWidth: 600, idealWidth: 700, maxWidth: 800, minHeight: 500, idealHeight: 600)
        .onAppear {
            loadDownloadedModels()
        }
        .alert("Download Model", isPresented: $showingDownloadAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Download") {
                if let model = availableModels.first(where: { $0.0 == modelToDownload }) {
                    Task {
                        await downloadModel(name: model.0, url: model.1)
                    }
                }
            }
        } message: {
            Text("Download \(modelToDownload)? This may take several minutes and use significant storage space.")
        }
        .sheet(isPresented: $showingCustomURLSheet) {
            PrivacyBlurWrapper {
                customModelSheet
            }
        }
        .sheet(isPresented: $showingTemplateCustomization) {
            PrivacyBlurWrapper {
                TemplateCustomizationViewForModel(modelName: templateModelToCustomize)
            }
        }
        .sheet(isPresented: $showingParamTuning) {
            PrivacyBlurWrapper {
                ModelParamTuningView(modelName: paramTuningModelName)
            }
        }
        #else
        NavigationView {
            List {
                Section("Downloaded Models") {
                    // Show bundled model first
                    HStack {
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Gemma 4 E2B")
                                    .font(.headline)
                                if appIntentsModel == "gemma-4-e2b-it-4bit" {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.purple)
                                        .font(.caption)
                                }
                                if isLocalVisionEnabled && mmprojManager.modelHasVisionSupport("gemma-4-e2b-it-4bit") {
                                    Image(systemName: "eye.circle.fill")
                                        .foregroundColor(.blue)
                                        .font(.caption)
                                }
                            }
                            HStack {
                                Text("~2.5 GB • Bundled (MLX)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if isLocalVisionEnabled, let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") {
                                    Text("• \(mmprojName)")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                }
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .contextMenu {
                        if isLocalVisionEnabled {
                            // Vision/mmproj association menu - hidden when vision disabled
                            if mmprojManager.downloadedMmproj.isEmpty {
                                Button {
                                } label: {
                                    Label("Download an mmproj for vision", systemImage: "info.circle")
                                }
                                .disabled(true)
                            } else {
                                Menu {
                                    ForEach(mmprojManager.downloadedMmproj, id: \.self) { mmprojName in
                                        Button {
                                            mmprojManager.setMmproj(mmprojName, forModel: "gemma-4-e2b-it-4bit")
                                        } label: {
                                            if mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") == mmprojName {
                                                Label(mmprojName, systemImage: "checkmark")
                                            } else {
                                                Text(mmprojName)
                                            }
                                        }
                                    }

                                    if mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") != nil {
                                        Divider()
                                        Button(role: .destructive) {
                                            mmprojManager.removeMmprojAssociation(forModel: "gemma-4-e2b-it-4bit")
                                        } label: {
                                            Label("Remove Vision", systemImage: "eye.slash")
                                        }
                                    }
                                } label: {
                                    if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") {
                                        Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                                    } else {
                                        Label("Set Vision Model", systemImage: "eye.circle")
                                    }
                                }
                            }

                            Divider()
                        }
                        Button {
                            appIntentsModel = "gemma-4-e2b-it-4bit"
                            UserDefaults.standard.set("gemma-4-e2b-it-4bit", forKey: "AppIntentsModel")
                        } label: {
                            if appIntentsModel == "gemma-4-e2b-it-4bit" {
                                Label("Using for Siri & Shortcuts", systemImage: "checkmark")
                            } else {
                                Label("Use for Siri & Shortcuts", systemImage: "rectangle.and.hand.point.up.left.filled")
                            }
                        }
                    }
                    ForEach(downloadedModels, id: \.name) { model in
                        HStack {
                            VStack(alignment: .leading) {
                                HStack {
                                    Text(model.name.replacingOccurrences(of: ".gguf", with: ""))
                                        .font(.headline)
                                    if appIntentsModel == model.name {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.purple)
                                            .font(.caption)
                                    }
                                    if isLocalVisionEnabled && mmprojManager.modelHasVisionSupport(model.name) {
                                        Image(systemName: "eye.circle.fill")
                                            .foregroundColor(.blue)
                                            .font(.caption)
                                    }
                                }
                                HStack {
                                    Text(model.size)
                                        .font(.caption)
                                        .foregroundColor(.secondary)

                                    if isLocalVisionEnabled, let mmprojName = mmprojManager.getMmprojName(forModel: model.name) {
                                        Text("• \(mmprojName)")
                                            .font(.caption)
                                            .foregroundColor(.blue)
                                    }
                                }
                            }
                            Spacer()
                        }
                        .contextMenu {
                            if isLocalVisionEnabled {
                                // Vision/mmproj association menu - hidden when vision disabled
                                if mmprojManager.downloadedMmproj.isEmpty {
                                    Button {
                                        // No action - just informational
                                    } label: {
                                        Label("Download an mmproj for vision", systemImage: "info.circle")
                                    }
                                    .disabled(true)
                                } else {
                                    Menu {
                                        ForEach(mmprojManager.downloadedMmproj, id: \.self) { mmprojName in
                                            Button {
                                                mmprojManager.setMmproj(mmprojName, forModel: model.name)
                                            } label: {
                                                if mmprojManager.getMmprojName(forModel: model.name) == mmprojName {
                                                    Label(mmprojName, systemImage: "checkmark")
                                                } else {
                                                    Text(mmprojName)
                                                }
                                            }
                                        }

                                        if mmprojManager.getMmprojName(forModel: model.name) != nil {
                                            Divider()
                                            Button(role: .destructive) {
                                                mmprojManager.removeMmprojAssociation(forModel: model.name)
                                            } label: {
                                                Label("Remove Vision", systemImage: "eye.slash")
                                            }
                                        }
                                    } label: {
                                        if let mmprojName = mmprojManager.getMmprojName(forModel: model.name) {
                                            Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                                        } else {
                                            Label("Set Vision Model", systemImage: "eye.circle")
                                        }
                                    }
                                }

                                Divider()
                            }
                            Button {
                                appIntentsModel = model.name
                                UserDefaults.standard.set(model.name, forKey: "AppIntentsModel")
                            } label: {
                                if appIntentsModel == model.name {
                                    Label("Using for Siri & Shortcuts", systemImage: "checkmark")
                                } else {
                                    Label("Use for Siri & Shortcuts", systemImage: "rectangle.and.hand.point.up.left.filled")
                                }
                            }

                            Button {
                                // Store model name for template customization without changing selection
                                templateModelToCustomize = model.name
                                showingTemplateCustomization = true
                            } label: {
                                Label("Customize Template", systemImage: "text.alignleft")
                            }

                            Button {
                                paramTuningModelName = model.name
                                showingParamTuning = true
                            } label: {
                                Label("Tune Parameters", systemImage: "slider.horizontal.3")
                            }

                            Divider()

                            Button(role: .destructive) {
                                deleteModel(model.name)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteModel(model.name)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                    
                    if downloadedModels.isEmpty {
                        Text("No additional models downloaded")
                            .foregroundColor(.secondary)
                    }
                }
                
                Section("Available Models") {
                    ForEach(deviceCompatibleModels, id: \.name) { model in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.name)
                                Text("~\(model.estimatedMB / 1024 > 0 ? "\(model.estimatedMB / 1024).\(model.estimatedMB % 1024 / 100)GB" : "\(model.estimatedMB)MB")")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if model.isBundled {
                                // Already in the app bundle — no download needed
                                Text("Built-in")
                                    .font(.caption)
                                    .foregroundColor(.blue)
                            } else if let progress = downloader.activeDownloads[model.name] {
                                HStack(spacing: 4) {
                                    ProgressView(value: progress)
                                        .progressViewStyle(LinearProgressViewStyle())
                                        .frame(width: 60)
                                    Text("\(Int(progress * 100))%")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .frame(width: 35)
                                }
                            } else if downloadedModels.contains(where: { $0.name == model.name }) {
                                Text("Downloaded")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            } else {
                                Button {
                                    modelToDownload = model.name
                                    showingDownloadAlert = true
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                }
                            }
                        }
                    }
                }
                
                Section("Custom Model") {
                    Button {
                        showingCustomURLSheet = true
                    } label: {
                        HStack {
                            Image(systemName: "link.circle")
                            Text("Download from Custom URL")
                            Spacer()
                        }
                    }
                }
                // Vision/Multimodal mmproj Section - only shown when vision is enabled
                if isLocalVisionEnabled {
                    MmprojManagementSection()
                }

                // Download progress is shown inline with the download buttons
            }
            .navigationTitle("Model Management")
            .navigationBarItems(trailing: Button("Done") {
                dismiss()
            })
            .onAppear {
                loadDownloadedModels()
            }
            .alert("Download Model", isPresented: $showingDownloadAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Download") {
                    if let model = availableModels.first(where: { $0.0 == modelToDownload }) {
                        Task {
                            await downloadModel(name: model.0, url: model.1)
                        }
                    }
                }
            } message: {
                Text("Download \(modelToDownload)? This may take several minutes and use significant storage space.")
            }
            .sheet(isPresented: $showingCustomURLSheet) {
                PrivacyBlurWrapper {
                    NavigationView {
                        Form {
                        Section("Model Information") {
                            TextField("Model Name", text: $customModelName)
                                #if os(iOS)
                                .autocapitalization(.none)
                                #endif
                                .disableAutocorrection(true)
                            
                            TextField("HuggingFace Repo ID or URL", text: $customModelURL)
                                #if os(iOS)
                                .autocapitalization(.none)
                                #endif
                                .disableAutocorrection(true)
                                .onChange(of: customModelURL) {
                                    // Auto-extract repo ID from HuggingFace URLs
                                    // e.g., https://huggingface.co/mlx-community/model-name → mlx-community/model-name
                                    let trimmed = customModelURL.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if trimmed.contains("huggingface.co/") {
                                        let parts = trimmed.components(separatedBy: "huggingface.co/")
                                        if let pathPart = parts.last {
                                            // Remove trailing slashes, query params, tree/main paths
                                            var repoPath = pathPart
                                                .components(separatedBy: "?").first ?? pathPart
                                            repoPath = repoPath.components(separatedBy: "/tree/").first ?? repoPath
                                            repoPath = repoPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                            // Should be "org/model-name" format (exactly 2 path components)
                                            let pathComponents = repoPath.split(separator: "/").map(String.init)
                                            if pathComponents.count >= 2 {
                                                let repoID = "\(pathComponents[0])/\(pathComponents[1])"
                                                customModelURL = repoID
                                                // Auto-fill model name if empty
                                                if customModelName.isEmpty {
                                                    customModelName = pathComponents[1]
                                                }
                                            }
                                        }
                                    }
                                }
                        }
                        
                        // Show download progress for custom URL downloads
                        if let customDownloadName = downloader.activeDownloads.keys.first(where: { key in
                            !availableModels.contains { $0.0 == key }
                        }), let progress = downloader.activeDownloads[customDownloadName] {
                            Section("Download Progress") {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Downloading \(customDownloadName.replacingOccurrences(of: ".gguf", with: ""))...")
                                        .font(.subheadline)
                                    ProgressView(value: progress)
                                    Text("\(Int(progress * 100))%")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        
                        Section {
                            Text("Enter a HuggingFace repo ID (e.g., mlx-community/model-name) or a direct download URL. MLX models from mlx-community are recommended for best performance on Apple Silicon.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .navigationTitle("Custom Model")
                    #if os(iOS)
                    .navigationBarItems(
                        leading: Button("Cancel") {
                            customModelURL = ""
                            customModelName = ""
                            showingCustomURLSheet = false
                        },
                        trailing: Button("Download") {
                            if !customModelURL.isEmpty && !customModelName.isEmpty {
                                Task {
                                    await downloadModel(name: customModelName, url: customModelURL)
                                    customModelURL = ""
                                    customModelName = ""
                                    showingCustomURLSheet = false
                                }
                            }
                        }
                        .disabled(customModelURL.isEmpty || customModelName.isEmpty || !downloader.activeDownloads.isEmpty)
                    )
                    #else
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") {
                                customModelURL = ""
                                customModelName = ""
                                showingCustomURLSheet = false
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Download") {
                                if !customModelURL.isEmpty && !customModelName.isEmpty {
                                    Task {
                                        await downloadModel(name: customModelName, url: customModelURL)
                                        customModelURL = ""
                                        customModelName = ""
                                        showingCustomURLSheet = false
                                    }
                                }
                            }
                            .disabled(customModelURL.isEmpty || customModelName.isEmpty || !downloader.activeDownloads.isEmpty)
                        }
                    }
                    #endif
                }
                }
            }
            .sheet(isPresented: $showingTemplateCustomization) {
                PrivacyBlurWrapper {
                    TemplateCustomizationViewForModel(modelName: templateModelToCustomize)
                }
            }
            .sheet(isPresented: $showingParamTuning) {
                PrivacyBlurWrapper {
                    ModelParamTuningView(modelName: paramTuningModelName)
                }
            }
        }
        #endif
    }
    
    #if os(macOS)
    // MARK: - macOS Section Views
    
    private var downloadedModelsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Downloaded Models")
                .font(.headline)
                .padding(.horizontal)

            // Show bundled model first
            HStack {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Gemma 4 E2B")
                            .font(.system(.body, design: .default))
                            .fontWeight(.medium)
                        if appIntentsModel == "gemma-4-e2b-it-4bit" {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.purple)
                                .font(.caption)
                        }
                        if mmprojManager.modelHasVisionSupport("gemma-4-e2b-it-4bit") {
                            Image(systemName: "eye.circle.fill")
                                .foregroundColor(.blue)
                                .font(.caption)
                        }
                    }
                    HStack {
                        Text("~2.5 GB • Bundled (MLX)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") {
                            Text("• \(mmprojName)")
                                .font(.caption)
                                .foregroundColor(.blue)
                        }
                    }
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)
            .contextMenu {
                // Vision/mmproj association menu
                if mmprojManager.downloadedMmproj.isEmpty {
                    Button { } label: {
                        Label("Download an mmproj for vision", systemImage: "info.circle")
                    }
                    .disabled(true)
                } else {
                    Menu {
                        ForEach(mmprojManager.downloadedMmproj, id: \.self) { mmprojName in
                            Button {
                                mmprojManager.setMmproj(mmprojName, forModel: "gemma-4-e2b-it-4bit")
                            } label: {
                                if mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") == mmprojName {
                                    Label(mmprojName, systemImage: "checkmark")
                                } else {
                                    Text(mmprojName)
                                }
                            }
                        }
                        if mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") != nil {
                            Divider()
                            Button(role: .destructive) {
                                mmprojManager.removeMmprojAssociation(forModel: "gemma-4-e2b-it-4bit")
                            } label: {
                                Label("Remove Vision", systemImage: "eye.slash")
                            }
                        }
                    } label: {
                        if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-4-e2b-it-4bit") {
                            Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                        } else {
                            Label("Set Vision Model", systemImage: "eye.circle")
                        }
                    }
                }
                Divider()
                Button {
                    appIntentsModel = "gemma-4-e2b-it-4bit"
                    UserDefaults.standard.set("gemma-4-e2b-it-4bit", forKey: "AppIntentsModel")
                } label: {
                    if appIntentsModel == "gemma-4-e2b-it-4bit" {
                        Label("Using for Siri & Shortcuts", systemImage: "checkmark")
                    } else {
                        Label("Use for Siri & Shortcuts", systemImage: "rectangle.and.hand.point.up.left.filled")
                    }
                }
            }

            ForEach(downloadedModels, id: \.name) { model in
                HStack {
                    VStack(alignment: .leading) {
                        HStack {
                            Text(model.name.replacingOccurrences(of: ".gguf", with: ""))
                                .font(.system(.body, design: .monospaced))
                            if appIntentsModel == model.name {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.purple)
                                    .font(.caption)
                            }
                            if mmprojManager.modelHasVisionSupport(model.name) {
                                Image(systemName: "eye.circle.fill")
                                    .foregroundColor(.blue)
                                    .font(.caption)
                            }
                        }
                        HStack {
                            Text(model.size)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if let mmprojName = mmprojManager.getMmprojName(forModel: model.name) {
                                Text("• \(mmprojName)")
                                    .font(.caption)
                                    .foregroundColor(.blue)
                            }
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
                .contextMenu {
                    // Vision/mmproj association menu
                    if mmprojManager.downloadedMmproj.isEmpty {
                        Button { } label: {
                            Label("Download an mmproj for vision", systemImage: "info.circle")
                        }
                        .disabled(true)
                    } else {
                        Menu {
                            ForEach(mmprojManager.downloadedMmproj, id: \.self) { mmprojName in
                                Button {
                                    mmprojManager.setMmproj(mmprojName, forModel: model.name)
                                } label: {
                                    if mmprojManager.getMmprojName(forModel: model.name) == mmprojName {
                                        Label(mmprojName, systemImage: "checkmark")
                                    } else {
                                        Text(mmprojName)
                                    }
                                }
                            }
                            if mmprojManager.getMmprojName(forModel: model.name) != nil {
                                Divider()
                                Button(role: .destructive) {
                                    mmprojManager.removeMmprojAssociation(forModel: model.name)
                                } label: {
                                    Label("Remove Vision", systemImage: "eye.slash")
                                }
                            }
                        } label: {
                            if let mmprojName = mmprojManager.getMmprojName(forModel: model.name) {
                                Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                            } else {
                                Label("Set Vision Model", systemImage: "eye.circle")
                            }
                        }
                    }
                    Divider()
                    Button {
                        appIntentsModel = model.name
                        UserDefaults.standard.set(model.name, forKey: "AppIntentsModel")
                    } label: {
                        if appIntentsModel == model.name {
                            Label("Using for Siri & Shortcuts", systemImage: "checkmark")
                        } else {
                            Label("Use for Siri & Shortcuts", systemImage: "rectangle.and.hand.point.up.left.filled")
                        }
                    }
                    Button {
                        templateModelToCustomize = model.name
                        showingTemplateCustomization = true
                    } label: {
                        Label("Customize Template", systemImage: "text.alignleft")
                    }
                    Button {
                        paramTuningModelName = model.name
                        showingParamTuning = true
                    } label: {
                        Label("Tune Parameters", systemImage: "slider.horizontal.3")
                    }
                    Divider()
                    Button(role: .destructive) {
                        deleteModel(model.name)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
    }

    private var availableModelsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Available Models")
                .font(.headline)
                .padding(.horizontal)
            
            ForEach(availableModels, id: \.0) { model in
                HStack {
                    Text(model.0)
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    if let progress = downloader.activeDownloads[model.0] {
                        // Show download progress for this specific model
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .progressViewStyle(LinearProgressViewStyle())
                                .frame(width: 100)
                            Text("\(Int(progress * 100))%")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(width: 40)
                        }
                    } else if downloadedModels.contains(where: { $0.name == model.0 }) {
                        Label("Downloaded", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                    } else {
                        Button {
                            modelToDownload = model.0
                            showingDownloadAlert = true
                        } label: {
                            Label("Download", systemImage: "arrow.down.circle")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
            }
        }
    }
    
    private var customModelSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Custom Model")
                .font(.headline)
                .padding(.horizontal)

            Button {
                showingCustomURLSheet = true
            } label: {
                HStack {
                    Image(systemName: "link.circle")
                        .font(.system(size: 20))
                    Text("Download from Custom URL")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
            }
            .buttonStyle(.plain)
        }
    }

    private var mmprojSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Vision Support")
                    .font(.headline)
                Image(systemName: "eye.circle.fill")
                    .foregroundColor(.blue)
            }
            .padding(.horizontal)

            VStack(alignment: .leading, spacing: 8) {
                Text("MLX VLM (Vision Language Model) models have built-in vision support — no separate mmproj file is needed!")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text("Models with 'VL' or 'VLM' in the name support image understanding natively.")
                    .font(.caption)
                    .foregroundColor(.blue)
            }
            .padding(.horizontal)
        }
    }

    private var customModelSheet: some View {
        VStack(spacing: 0) {
            // Title bar
            HStack {
                Text("Custom Model Download")
                    .font(.title3)
                    .fontWeight(.semibold)
                
                Spacer()
                
                HStack(spacing: 12) {
                    Button("Cancel") {
                        customModelURL = ""
                        customModelName = ""
                        showingCustomURLSheet = false
                    }
                    .buttonStyle(.bordered)
                    
                    Button("Download") {
                        if !customModelURL.isEmpty && !customModelName.isEmpty {
                            Task {
                                await downloadModel(name: customModelName, url: customModelURL)
                                customModelURL = ""
                                customModelName = ""
                                showingCustomURLSheet = false
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(customModelURL.isEmpty || customModelName.isEmpty || !downloader.activeDownloads.isEmpty)
                }
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // Content
            Form {
                Section("Model Information") {
                    TextField("Model Name", text: $customModelName)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                    
                    TextField("HuggingFace Repo ID or URL", text: $customModelURL)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .onChange(of: customModelURL) {
                            // Auto-extract repo ID from HuggingFace URLs
                            let trimmed = customModelURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.contains("huggingface.co/") {
                                let parts = trimmed.components(separatedBy: "huggingface.co/")
                                if let pathPart = parts.last {
                                    var repoPath = pathPart
                                        .components(separatedBy: "?").first ?? pathPart
                                    repoPath = repoPath.components(separatedBy: "/tree/").first ?? repoPath
                                    repoPath = repoPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                    let pathComponents = repoPath.split(separator: "/").map(String.init)
                                    if pathComponents.count >= 2 {
                                        let repoID = "\(pathComponents[0])/\(pathComponents[1])"
                                        customModelURL = repoID
                                        if customModelName.isEmpty {
                                            customModelName = pathComponents[1]
                                        }
                                    }
                                }
                            }
                        }
                }

                // Show download progress for custom URL downloads
                if let customDownloadName = downloader.activeDownloads.keys.first(where: { key in
                    !availableModels.contains { $0.0 == key }
                }), let progress = downloader.activeDownloads[customDownloadName] {
                    Section("Download Progress") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Downloading \(customDownloadName.replacingOccurrences(of: ".gguf", with: ""))...")
                                .font(.subheadline)
                            ProgressView(value: progress)
                                .progressViewStyle(LinearProgressViewStyle())
                            Text("\(Int(progress * 100))%")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                Section {
                    Text("Enter a HuggingFace repo ID (e.g., mlx-community/model-name) or a direct download URL. MLX models from mlx-community are recommended for best performance on Apple Silicon.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding()
        }
        .frame(width: 500, height: 350)
    }
    #endif
    
    private func loadDownloadedModels() {
        var models: [(name: String, size: String)] = []

        // 1. MLX models via centralized resolver (checks mlx-models/ and Hub cache)
        let mlxModels = MLXModelDownloader.shared.listDownloadedModels()
        for model in mlxModels {
            guard model.name != MLXModelRegistry.bundledModelName else { continue }
            models.append(model)
        }

        // 2. Legacy GGUF files in ~/Documents/
        if let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let contents = try? FileManager.default.contentsOfDirectory(at: docsURL, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in contents {
                guard url.pathExtension == "gguf" else { continue }
                let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey])
                let fileSize = resourceValues?.fileSize ?? 0
                let sizeString = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
                models.append((name: url.lastPathComponent, size: "\(sizeString) • GGUF (legacy)"))
            }
        }

        downloadedModels = models
    }

    private func directorySize(_ url: URL) -> UInt64 {
        // Resolve symlinks to get the real directory path
        let resolved = url.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(
            at: resolved,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var totalSize: UInt64 = 0
        for case let fileURL as URL in enumerator {
            let fileResolved = fileURL.resolvingSymlinksInPath()
            guard let resourceValues = try? fileResolved.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  resourceValues.isRegularFile == true,
                  let fileSize = resourceValues.fileSize else { continue }
            totalSize += UInt64(fileSize)
        }
        return totalSize
    }
    
    private func deleteModel(_ name: String) {
        var deleted = false

        // Try MLX models directory first (~/Documents/mlx-models/)
        let modelDir = MLXModelDownloader.modelsDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: modelDir.path) {
            do {
                try FileManager.default.removeItem(at: modelDir)
                deleted = true
            } catch {
                print("Error deleting MLX model: \(error)")
            }
        }

        // Try legacy GGUF files in ~/Documents/
        if !deleted, name.hasSuffix(".gguf"),
           let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let ggufPath = docsURL.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: ggufPath.path) {
                do {
                    try FileManager.default.removeItem(at: ggufPath)
                    deleted = true
                } catch {
                    print("Error deleting GGUF model: \(error)")
                }
            }
        }

        if deleted {
            loadDownloadedModels()

            // If deleted model was selected, switch to default
            if name == selectedLocalModel {
                selectedLocalModel = MLXModelRegistry.bundledModelName
                UserDefaults.standard.set(MLXModelRegistry.bundledModelName, forKey: "SelectedLocalModel")
            }

            // If deleted model was the App Intents model, reset to bundled model
            if name == appIntentsModel {
                appIntentsModel = MLXModelRegistry.bundledModelName
                UserDefaults.standard.set(MLXModelRegistry.bundledModelName, forKey: "AppIntentsModel")
            }
        }
    }
    
    private func downloadModel(name: String, url: String) async {
        // For MLX models, 'url' is actually a HuggingFace repo ID (e.g., "mlx-community/gemma-4-e2b-it-4bit")
        let modelName = name

        // Check if already downloading
        if downloader.activeDownloads[modelName] != nil {
            print("Already downloading \(modelName)")
            return
        }

        // Check if already downloaded
        if downloader.isModelDownloaded(modelName) {
            print("Model \(modelName) already downloaded")
            await MainActor.run { self.loadDownloadedModels() }
            return
        }

        do {
            // Downloads and tracks progress via downloader.activeDownloads
            let _ = try await downloader.downloadModel(repoID: url, modelName: modelName)
            print("✅ Model \(modelName) downloaded successfully")
        } catch {
            print("❌ Model download failed for \(modelName): \(error)")
        }

        await MainActor.run {
            self.loadDownloadedModels()
            TemplateAutoAssignment.assignTemplateIfNeeded(forModel: modelName)
        }
    }
}

// MARK: - Model Parameter Tuning View

struct ModelParamTuningView: View {
    @Environment(\.dismiss) var dismiss
    let modelName: String

    @State private var temperature: Float
    @State private var topK: Float       // Use Float for Slider, convert to Int32
    @State private var topP: Float
    @State private var repeatPenalty: Float
    @State private var hasCustomParams: Bool

    // Default values (matches LLM.swift init defaults)
    private static let defaultTemp: Float = 0.6
    private static let defaultTopK: Float = 64
    private static let defaultTopP: Float = 0.95
    private static let defaultRepeatPenalty: Float = 1.1

    init(modelName: String) {
        self.modelName = modelName
        let saved = ModelSamplingParams.load(for: modelName)
        _temperature = State(initialValue: saved?.temperature ?? Self.defaultTemp)
        _topK = State(initialValue: Float(saved?.topK ?? Int32(Self.defaultTopK)))
        _topP = State(initialValue: saved?.topP ?? Self.defaultTopP)
        _repeatPenalty = State(initialValue: saved?.repeatPenalty ?? Self.defaultRepeatPenalty)
        _hasCustomParams = State(initialValue: saved != nil)
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            // Title bar
            HStack {
                Text("Tune Parameters")
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                if hasCustomParams {
                    Button("Reset to Defaults") {
                        resetToDefaults()
                    }
                    .buttonStyle(.bordered)
                }
                Button("Done") {
                    saveAndDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    parameterControls
                }
                .padding()
            }
        }
        .frame(width: 480, height: 420)
        #else
        NavigationView {
            Form {
                parameterControls
            }
            .navigationTitle("Tune Parameters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if hasCustomParams {
                        Button("Reset") {
                            resetToDefaults()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveAndDismiss()
                    }
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var parameterControls: some View {
        Section {
            Text(modelName)
                .font(.headline)
                .foregroundColor(.secondary)
        }

        Section("Temperature") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Controls randomness")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.2f", temperature))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: $temperature, in: 0.0...2.0, step: 0.05)
                HStack {
                    Text("Precise")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("Creative")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        Section("Top-K") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Number of top tokens to consider")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(topK))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: $topK, in: 1...200, step: 1)
                HStack {
                    Text("Focused")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("Diverse")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        Section("Top-P (Nucleus Sampling)") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Cumulative probability threshold")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.2f", topP))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: $topP, in: 0.0...1.0, step: 0.05)
                HStack {
                    Text("Narrow")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("Broad")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        Section("Repeat Penalty") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Penalizes repeated tokens")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.2f", repeatPenalty))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(value: $repeatPenalty, in: 1.0...3.0, step: 0.05)
                HStack {
                    Text("Allow repeats")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("Penalize repeats")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        Section {
            Text("Changes apply next time this model is loaded. The model will use its built-in defaults for any parameter you haven't customized.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func saveAndDismiss() {
        let params = ModelSamplingParams(
            temperature: temperature,
            topK: Int32(topK),
            topP: topP,
            repeatPenalty: repeatPenalty
        )
        params.save(for: modelName)
        dismiss()
    }

    private func resetToDefaults() {
        ModelSamplingParams.remove(for: modelName)
        temperature = Self.defaultTemp
        topK = Self.defaultTopK
        topP = Self.defaultTopP
        repeatPenalty = Self.defaultRepeatPenalty
        hasCustomParams = false
        dismiss()
    }
}

class DownloadProgressDelegate: NSObject, URLSessionDataDelegate {
    var progressHandler: ((Float) -> Void)?
    private var expectedContentLength: Int64 = 0
    private var totalBytesReceived: Int64 = 0
    
    init(progressHandler: @escaping (Float) -> Void) {
        self.progressHandler = progressHandler
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        expectedContentLength = response.expectedContentLength
        totalBytesReceived = 0
        completionHandler(.allow)
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        totalBytesReceived += Int64(data.count)
        if expectedContentLength > 0 {
            let progress = Float(totalBytesReceived) / Float(expectedContentLength)
            DispatchQueue.main.async {
                self.progressHandler?(progress)
            }
        }
    }
}

class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    var progressHandler: ((Float) -> Void)?
    var completionHandler: (() -> Void)?
    var destinationURL: URL
    var movedFileURL: URL?
    
    init(progressHandler: @escaping (Float) -> Void, destinationURL: URL) {
        self.progressHandler = progressHandler
        self.destinationURL = destinationURL
        super.init()
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = Float(totalBytesWritten) / Float(totalBytesExpectedToWrite)
        DispatchQueue.main.async {
            self.progressHandler?(progress)
        }
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Immediately move the file while it still exists
        do {
            // Ensure the Documents directory exists
            let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            try FileManager.default.createDirectory(at: documentsPath, withIntermediateDirectories: true, attributes: nil)
            
            // Remove any existing file at the destination
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            
            // Move the downloaded file directly to the final destination
            // Using moveItem instead of copyItem to avoid doubling disk usage
            try FileManager.default.moveItem(at: location, to: destinationURL)
            
            movedFileURL = destinationURL
            print("Successfully saved model to: \(destinationURL.path)")
        } catch {
            // If move fails, try copying as fallback
            do {
                try FileManager.default.copyItem(at: location, to: destinationURL)
                movedFileURL = destinationURL
                print("Successfully copied model to: \(destinationURL.path)")
            } catch {
                print("Failed to save downloaded file: \(error)")
            }
        }
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            print("Download task completed with error: \(error)")
        }
        // Call completion handler
        completionHandler?()
    }
}
