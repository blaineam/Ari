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
    @State private var activeDownloads: [String: Float] = [:] // Track multiple downloads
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
    @AppStorage("AppIntentsModel") private var appIntentsModel: String = "gemma-3-4b-it-Q4_K_M.gguf"
    @ObservedObject private var mmprojManager = LlamaMultimodalManager.shared
    // Popular models list
    let availableModels = [
        ("phi-4-mini", "https://huggingface.co/unsloth/Phi-4-mini-reasoning-GGUF/resolve/main/Phi-4-mini-reasoning-Q5_K_M.gguf?download=true"),
        //("gemma-3-4b", "https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/gemma-3-4b-it-Q4_K_M.gguf?download=true"),
        ("qwen3.5-4b", "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf?download=true"),
        ("qwen3.5-9b", "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/main/Qwen3.5-9B-Q4_K_M.gguf?download=true"),
        ("qwen-3-4b", "https://huggingface.co/mradermacher/Huihui-Qwen3-4B-Thinking-2507-abliterated-GGUF/resolve/main/Huihui-Qwen3-4B-Thinking-2507-abliterated.Q5_K_S.gguf?download=true"),
        ("deepseek-r1-1.5b", "https://huggingface.co/mradermacher/DeepSeek-R1-Distill-Qwen-1.5B-Fully-Uncensored-GGUF/resolve/main/DeepSeek-R1-Distill-Qwen-1.5B-Fully-Uncensored.Q5_K_S.gguf?download=true"),
        ("rocket-3b", "https://huggingface.co/TheBloke/rocket-3B-GGUF/resolve/main/rocket-3b.Q5_K_S.gguf?download=true")
        // SmolVLM vision model - uncomment when iOS vision is working
        // ("smolvlm-500m-vision", "https://huggingface.co/ggml-org/SmolVLM-500M-Instruct-GGUF/resolve/main/SmolVLM-500M-Instruct-Q8_0.gguf?download=true")
    ]
    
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
                                Text("Gemma 3 4B")
                                    .font(.headline)
                                if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.purple)
                                        .font(.caption)
                                }
                                if isLocalVisionEnabled && mmprojManager.modelHasVisionSupport("gemma-3-4b-it-Q4_K_M.gguf") {
                                    Image(systemName: "eye.circle.fill")
                                        .foregroundColor(.blue)
                                        .font(.caption)
                                }
                            }
                            HStack {
                                Text("~2.5 GB • Bundled")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if isLocalVisionEnabled, let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") {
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
                                            mmprojManager.setMmproj(mmprojName, forModel: "gemma-3-4b-it-Q4_K_M.gguf")
                                        } label: {
                                            if mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") == mmprojName {
                                                Label(mmprojName, systemImage: "checkmark")
                                            } else {
                                                Text(mmprojName)
                                            }
                                        }
                                    }

                                    if mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") != nil {
                                        Divider()
                                        Button(role: .destructive) {
                                            mmprojManager.removeMmprojAssociation(forModel: "gemma-3-4b-it-Q4_K_M.gguf")
                                        } label: {
                                            Label("Remove Vision", systemImage: "eye.slash")
                                        }
                                    }
                                } label: {
                                    if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") {
                                        Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                                    } else {
                                        Label("Set Vision Model", systemImage: "eye.circle")
                                    }
                                }
                            }

                            Divider()
                        }
                        Button {
                            appIntentsModel = "gemma-3-4b-it-Q4_K_M.gguf"
                            UserDefaults.standard.set("gemma-3-4b-it-Q4_K_M.gguf", forKey: "AppIntentsModel")
                        } label: {
                            if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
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
                    ForEach(availableModels, id: \.0) { model in
                        HStack {
                            Text(model.0)
                            Spacer()
                            if let progress = activeDownloads["\(model.0).gguf"] {
                                // Show download progress for this specific model
                                HStack(spacing: 4) {
                                    ProgressView(value: progress)
                                        .progressViewStyle(LinearProgressViewStyle())
                                        .frame(width: 60)
                                    Text("\(Int(progress * 100))%")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .frame(width: 35)
                                }
                            } else if downloadedModels.contains(where: { $0.name == "\(model.0).gguf" }) {
                                Text("Downloaded")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            } else {
                                Button {
                                    modelToDownload = model.0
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
                            
                            TextField("Download URL", text: $customModelURL)
                                #if os(iOS)
                                .autocapitalization(.none)
                                #endif
                                .disableAutocorrection(true)
                        }
                        
                        // Show download progress for custom URL downloads
                        if let customDownloadName = activeDownloads.keys.first(where: { key in
                            !availableModels.contains { "\($0.0).gguf" == key }
                        }), let progress = activeDownloads[customDownloadName] {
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
                            Text("Enter a direct download URL to a GGUF model or mmproj file. Files with 'mmproj' in the name will be saved as vision projections.")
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
                        .disabled(customModelURL.isEmpty || customModelName.isEmpty || !activeDownloads.isEmpty)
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
                            .disabled(customModelURL.isEmpty || customModelName.isEmpty || !activeDownloads.isEmpty)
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
                        Text("Gemma 3 4B")
                            .font(.system(.body, design: .default))
                            .fontWeight(.medium)
                        if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.purple)
                                .font(.caption)
                        }
                        if mmprojManager.modelHasVisionSupport("gemma-3-4b-it-Q4_K_M.gguf") {
                            Image(systemName: "eye.circle.fill")
                                .foregroundColor(.blue)
                                .font(.caption)
                        }
                    }
                    HStack {
                        Text("~2.5 GB • Bundled")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") {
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
                                mmprojManager.setMmproj(mmprojName, forModel: "gemma-3-4b-it-Q4_K_M.gguf")
                            } label: {
                                if mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") == mmprojName {
                                    Label(mmprojName, systemImage: "checkmark")
                                } else {
                                    Text(mmprojName)
                                }
                            }
                        }
                        if mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") != nil {
                            Divider()
                            Button(role: .destructive) {
                                mmprojManager.removeMmprojAssociation(forModel: "gemma-3-4b-it-Q4_K_M.gguf")
                            } label: {
                                Label("Remove Vision", systemImage: "eye.slash")
                            }
                        }
                    } label: {
                        if let mmprojName = mmprojManager.getMmprojName(forModel: "gemma-3-4b-it-Q4_K_M.gguf") {
                            Label("Vision: \(mmprojName)", systemImage: "eye.circle.fill")
                        } else {
                            Label("Set Vision Model", systemImage: "eye.circle")
                        }
                    }
                }
                Divider()
                Button {
                    appIntentsModel = "gemma-3-4b-it-Q4_K_M.gguf"
                    UserDefaults.standard.set("gemma-3-4b-it-Q4_K_M.gguf", forKey: "AppIntentsModel")
                } label: {
                    if appIntentsModel == "gemma-3-4b-it-Q4_K_M.gguf" {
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
                    if let progress = activeDownloads["\(model.0).gguf"] {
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
                    } else if downloadedModels.contains(where: { $0.name == "\(model.0).gguf" }) {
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
                Text("Vision Support (mmproj)")
                    .font(.headline)
                Image(systemName: "eye.circle")
                    .foregroundColor(.blue)
            }
            .padding(.horizontal)

            MmprojListView()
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
                    .disabled(customModelURL.isEmpty || customModelName.isEmpty || !activeDownloads.isEmpty)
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
                    
                    TextField("Download URL", text: $customModelURL)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                }
                
                // Show download progress for custom URL downloads
                if let customDownloadName = activeDownloads.keys.first(where: { key in
                    !availableModels.contains { "\($0.0).gguf" == key }
                }), let progress = activeDownloads[customDownloadName] {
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
                    Text("Enter a direct download URL to a GGUF model or mmproj file. Files with 'mmproj' in the name will be saved as vision projections.")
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
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

        do {
            let contents = try FileManager.default.contentsOfDirectory(at: documentsPath, includingPropertiesForKeys: [.fileSizeKey])

            downloadedModels = contents.compactMap { url in
                guard url.pathExtension == "gguf" else { return nil }

                // Exclude bundled model (may be copied to Documents on iOS for mmap compatibility)
                // It's already shown separately as "Gemma 3 4B (Bundled)"
                guard url.lastPathComponent != "gemma-3-4b-it-Q4_K_M.gguf" else { return nil }

                let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey])
                let fileSize = resourceValues?.fileSize ?? 0
                let formatter = ByteCountFormatter()
                formatter.countStyle = .binary
                let sizeString = formatter.string(fromByteCount: Int64(fileSize))

                return (name: url.lastPathComponent, size: sizeString)
            }
        } catch {
            print("Error loading models: \(error)")
        }
    }
    
    private func deleteModel(_ name: String) {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let modelPath = documentsPath.appendingPathComponent(name)
        
        do {
            try FileManager.default.removeItem(at: modelPath)
            loadDownloadedModels()
            
            // If deleted model was selected, switch to default
            if name == selectedLocalModel {
                selectedLocalModel = "gemma-3-4b-it-Q4_K_M.gguf"
                UserDefaults.standard.set("gemma-3-4b-it-Q4_K_M.gguf", forKey: "SelectedLocalModel")
            }
            
            // If deleted model was the App Intents model, reset to bundled model
            if name == appIntentsModel {
                appIntentsModel = "gemma-3-4b-it-Q4_K_M.gguf"
                UserDefaults.standard.set("gemma-3-4b-it-Q4_K_M.gguf", forKey: "AppIntentsModel")
            }
        } catch {
            print("Error deleting model: \(error)")
        }
    }
    
    private func downloadModel(name: String, url: String) async {
        guard let downloadURL = URL(string: url) else { return }

        // Detect if this is an mmproj file based on name or URL
        let isMmproj = name.lowercased().contains("mmproj") || url.lowercased().contains("mmproj")

        // Determine filename - use .gguf extension (mmproj files are also .gguf format)
        let fileName = name.hasSuffix(".gguf") ? name : "\(name).gguf"

        // Check if already downloading this model
        if activeDownloads[fileName] != nil {
            print("Already downloading \(fileName)")
            return
        }

        // Add to active downloads
        await MainActor.run {
            activeDownloads[fileName] = 0
        }

        // Determine destination directory based on file type
        let destinationURL: URL

        if isMmproj {
            // Save to mmproj directory
            let mmprojDir = LlamaMultimodalManager.shared.mmprojDirectory()
            try? FileManager.default.createDirectory(at: mmprojDir, withIntermediateDirectories: true)
            destinationURL = mmprojDir.appendingPathComponent(fileName)
            print("Downloading mmproj to: \(destinationURL.path)")
        } else {
            // Save to documents directory for regular models
            let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            destinationURL = documentsPath.appendingPathComponent(fileName)
        }
        
        // Check if file already exists
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            await MainActor.run {
                self.activeDownloads.removeValue(forKey: fileName)
                if isMmproj {
                    LlamaMultimodalManager.shared.refreshMmprojList()
                } else {
                    self.loadDownloadedModels()
                }
            }
            return
        }
        
        // Create a unique session for each download to prevent conflicts
        // Each session with its own delegate is independent
        
        // Create a completion handler for the download
        final class DownloadState: @unchecked Sendable {
            private var _completed = false
            private let queue = DispatchQueue(label: "download.state.\(UUID().uuidString)")
            
            var isCompleted: Bool {
                queue.sync { _completed }
            }
            
            func setCompleted() {
                queue.sync { _completed = true }
            }
        }
        
        let downloadState = DownloadState()
        
        // Use URLSessionDownloadTask for proper progress tracking
        let delegate = DownloadDelegate(
            progressHandler: { progress in
                Task { @MainActor in
                    self.activeDownloads[fileName] = progress
                }
            },
            destinationURL: destinationURL
        )
        
        // Add completion handler to delegate
        delegate.completionHandler = {
            downloadState.setCompleted()
        }
        
        // Create a unique session configuration for this download
        let configuration = URLSessionConfiguration.default
        // Note: identifier is read-only, but we don't need it for uniqueness
        // Each session with its own delegate is already independent
        
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        
        // Start download task
        let downloadTask = session.downloadTask(with: downloadURL)
        downloadTask.resume()
        
        // Poll for completion with timeout
        var timeoutCounter = 0
        while timeoutCounter < 600 { // 10 minute timeout (600 * 1 second)
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000) // Sleep for 1 second
            } catch {
                break
            }
            
            if downloadState.isCompleted {
                break
            }
            
            timeoutCounter += 1
        }
        
        if timeoutCounter >= 600 {
            print("Download timed out for \(fileName)")
            downloadTask.cancel()
        }
        
        // Check if file was successfully saved by the delegate
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            print("Model \(fileName) downloaded and verified at: \(destinationURL.path)")
            
            // Verify file size
            if let attributes = try? FileManager.default.attributesOfItem(atPath: destinationURL.path),
               let fileSize = attributes[.size] as? Int64 {
                let formatter = ByteCountFormatter()
                formatter.countStyle = .binary
                print("Downloaded file size for \(fileName): \(formatter.string(fromByteCount: fileSize))")
            }
        } else {
            print("Model download failed for \(fileName) - file not found at destination")
        }
        
        await MainActor.run {
            self.activeDownloads.removeValue(forKey: fileName)
            if isMmproj {
                LlamaMultimodalManager.shared.refreshMmprojList()
            } else {
                self.loadDownloadedModels()
                // Auto-assign template for models that need special formatting
                TemplateAutoAssignment.assignTemplateIfNeeded(forModel: fileName)
            }
        }

        session.invalidateAndCancel()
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
            Text(modelName.replacingOccurrences(of: ".gguf", with: ""))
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
