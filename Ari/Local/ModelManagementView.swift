//
//  ModelManagementView.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import SwiftUI

/// Pretty-format a bytes-per-second value as "12.3 MB/s".
/// PINNED to MB/s with one decimal so the readout doesn't visually bounce
/// between B/KB/MB/GB as the instantaneous speed fluctuates — the upstream
/// EMA smoothing keeps the value sane, this just keeps the unit stable.
/// Surfaced under the progress bar so users see motion while a single big
/// safetensors file creeps from 0% to 1% over 30 seconds — otherwise the bar
/// can look stalled even when the download is healthy.
private func downloadRateString(_ bps: Double) -> String {
    guard bps > 0, bps.isFinite else { return "" }
    let mb = bps / (1024.0 * 1024.0)
    if mb >= 100 {
        return String(format: "%.0f MB/s", mb)
    } else if mb >= 1 {
        return String(format: "%.1f MB/s", mb)
    } else {
        return String(format: "%.2f MB/s", mb)
    }
}

struct ModelManagementView: View {
    @Environment(\.dismiss) var dismiss
    @Binding var selectedLocalModel: String
    @State private var downloadedModels: [(name: String, size: String)] = []
    /// Names of models whose on-disk dir is missing files (interrupted
    /// downloads). Driven by listDownloadedModelsDetailed(). Surfaced as
    /// a "Partial" badge + Resume action in the Downloaded list.
    @State private var partialModelNames: Set<String> = []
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
    /// Banner shown when the MLX crash sentinel fired on the previous run.
    /// Lets the user re-enable local inference after triaging (e.g. picking
    /// a different model). Toggling `mlxBannerRedraw` forces SwiftUI to
    /// recompute when the user taps Re-enable — the underlying flag lives
    /// in UserDefaults so it isn't @Published.
    @State private var mlxBannerRedraw: Bool = false

    private var mlxCrashGuardBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("Local inference disabled")
                    .font(.headline)
            }
            Text("The previous run crashed inside MLX (an uncatchable C++ trap). To prevent the same crash on every send, local inference is paused. Try picking a different model — Qwen3-4B-4bit or Phi-4-mini-reasoning-4bit are the most stable on Apple Silicon — then tap the button below.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    MLXCrashGuard.userOverrideEnable()
                    mlxBannerRedraw.toggle()
                } label: {
                    Label("Re-enable local inference", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.1))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
        .cornerRadius(8)
    }
    @State private var showingDeleteError = false
    @State private var deleteErrorMessage = ""
    @State private var hfTokenInput: String = ""
    @State private var hfTokenIsSaved: Bool = false
    @State private var hfTokenStatus: String? = nil  // "Saved as @username", "Invalid token", etc.
    @State private var hfTokenStatusIsError: Bool = false
    @State private var hfTokenValidating: Bool = false
    @State private var showingHFTokenClearConfirm: Bool = false
    @StateObject private var dirObserver = ModelsDirectoryObserver()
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
        // Qwen 3.6 35B-A3B — 35B MoE with only 3B active per token, so the runtime
        // working set is closer to a 3B-class model even though disk weight is much larger.
        AvailableModel(name: "Qwen3.6-35B-A3B-4bit",                                  repoID: "mlx-community/Qwen3.6-35B-A3B-4bit",                                  estimatedMB: 6000, isBundled: false),
        // Higher quality Gemma 4 (8-bit quantization, need 12GB+ RAM)
        AvailableModel(name: "gemma-4-e4b-it-8bit",                                   repoID: "mlx-community/gemma-4-e4b-it-8bit",                                   estimatedMB: 8500, isBundled: false),
        AvailableModel(name: "gemma-4-26b-a4b-it-8bit",                               repoID: "mlx-community/gemma-4-26b-a4b-it-8bit",                               estimatedMB: 8500, isBundled: false),
        AvailableModel(name: "Qwen3.6-35B-A3B-8bit",                                  repoID: "mlx-community/Qwen3.6-35B-A3B-8bit",                                  estimatedMB: 10000, isBundled: false),
        // OpenAI gpt-oss 20B — MXFP4 4-bit quantization for Apple Silicon (~12 GB).
        // Reasons through "Harmony" channel-based prompting; chat template is
        // patched in by ensureChatTemplate when model_type matches.
        AvailableModel(name: "gpt-oss-20b-MXFP4-Q4",                                  repoID: "mlx-community/gpt-oss-20b-MXFP4-Q4",                                  estimatedMB: 12000, isBundled: false),
        AvailableModel(name: "gpt-oss-20b-MXFP4-Q8",                                  repoID: "mlx-community/gpt-oss-20b-MXFP4-Q8",                                  estimatedMB: 20000, isBundled: false),
        // Large (need 16GB+ RAM)
        AvailableModel(name: "gemma-4-31b-it-4bit",                                   repoID: "mlx-community/gemma-4-31b-it-4bit",                                   estimatedMB: 18000, isBundled: false),
        AvailableModel(name: "Qwen3.5-27B-4bit",                                      repoID: "mlx-community/Qwen3.5-27B-4bit",                                      estimatedMB: 16000, isBundled: false),
        AvailableModel(name: "Qwen3.6-27B-4bit",                                      repoID: "mlx-community/Qwen3.6-27B-4bit",                                      estimatedMB: 16000, isBundled: false),
        AvailableModel(name: "Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit",       repoID: "mlx-community/Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit",       estimatedMB: 16000, isBundled: false),
    ]

    /// Models that fit within this device's memory limit (with 20% load overhead).
    /// Sorted: bundled first, then alphabetical (case-insensitive). Numeric tokens
    /// inside names are compared as numbers via .localizedStandardCompare so e.g.
    /// "Qwen3.5-4B" sorts before "Qwen3.5-27B" instead of dictionary order.
    var deviceCompatibleModels: [AvailableModel] {
        let limit = LLM.deviceModelSizeLimitMB
        return allAvailableModels
            .filter { Int(Double($0.estimatedMB) * 1.2) <= limit }
            .sorted { lhs, rhs in
                if lhs.isBundled != rhs.isBundled { return lhs.isBundled }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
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

                Button {
                    loadDownloadedModels()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help("Re-scan the on-disk model directories")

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
                    if MLXCrashGuard.isDisabledAfterCrash {
                        mlxCrashGuardBanner
                    }
                    downloadedModelsSection
                    if !pendingCustomDownloadNames.isEmpty {
                        pendingCustomDownloadsSection
                    }
                    availableModelsSection
                    huggingFaceTokenSection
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
            loadHuggingFaceTokenState()
        }
        .onChange(of: dirObserver.changeToken) { _, _ in
            loadDownloadedModels()
        }
        .alert("Download Model", isPresented: $showingDownloadAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Download") {
                if let model = availableModels.first(where: { $0.0 == modelToDownload }) {
                    // Fire-and-forget via the shared downloader so the
                    // task survives this sheet's dismissal. Progress is
                    // tracked on MLXModelDownloader.shared and visible to
                    // any observer (model row here, chat header pill).
                    MLXModelDownloader.startDownload(repoID: model.1, modelName: model.0)
                }
            }
        } message: {
            Text("Download \(modelToDownload)? This may take several minutes and use significant storage space.")
        }
        .alert("Delete Failed", isPresented: $showingDeleteError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteErrorMessage)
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
                                    if partialModelNames.contains(model.name) {
                                        Text("Partial")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.orange))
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
                            // Resume button for partial downloads. Looks up the
                            // canonical repoID via the registry; falls back to
                            // the lastRepoIDs the downloader cached if the
                            // user previously kicked off a custom URL download.
                            if partialModelNames.contains(model.name),
                               downloader.activeDownloads[model.name] == nil {
                                Button {
                                    let repoID: String? = {
                                        if let entry = allAvailableModels.first(where: { $0.name == model.name }) {
                                            return entry.repoID
                                        }
                                        return downloader.lastRepoID(for: model.name)
                                    }()
                                    if let repoID = repoID {
                                        MLXModelDownloader.startDownload(repoID: repoID, modelName: model.name)
                                    }
                                } label: {
                                    Label("Resume", systemImage: "arrow.clockwise.circle.fill")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(.orange)
                            }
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
                                    ProgressView(value: progress).animation(.linear(duration: 0.6), value: progress)
                                        .progressViewStyle(LinearProgressViewStyle())
                                        .frame(width: 60)
                                    VStack(alignment: .trailing, spacing: 0) {
                                        Text(String(format: "%.1f%%", progress * 100))
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                        if let bps = downloader.activeDownloadSpeeds[model.name], bps > 0 {
                                            Text(downloadRateString(bps))
                                                .font(.system(size: 8))
                                                .foregroundColor(.secondary.opacity(0.7))
                                        }
                                    }
                                    .frame(width: 60)
                                    Button {
                                        downloader.cancelDownload(model.name)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            } else if downloadedModels.contains(where: { $0.name == model.name }) {
                                // On-disk state wins over any stale failure marker
                                Text("Downloaded")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            } else if downloader.failedDownloads[model.name] != nil {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                    Button {
                                        downloader.retryDownload(model.name)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                    }
                                    Button {
                                        downloader.clearFailedDownload(model.name)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundColor(.secondary)
                                    }
                                }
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
                
                Section("Hugging Face Access Token") {
                    SecureField(hfTokenIsSaved ? "Enter a new token to replace the saved one" : "hf_...", text: $hfTokenInput)
                        #if os(iOS)
                        .autocapitalization(.none)
                        #endif
                        .disableAutocorrection(true)
                        .onSubmit { saveOrValidateHuggingFaceToken() }

                    // BorderedButtonStyle on each button gives iOS distinct hit
                    // targets per control. Without it a destructive-role Button
                    // in the same Form row HStack "captures" the whole row so
                    // tapping Re-validate fires the Clear confirmation.
                    HStack(spacing: 12) {
                        Button(hfPrimaryButtonTitle) { saveOrValidateHuggingFaceToken() }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .disabled(hfTokenValidating ||
                                      (hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hfTokenIsSaved))
                        Spacer()
                        if hfTokenIsSaved {
                            Button(role: .destructive) {
                                showingHFTokenClearConfirm = true
                            } label: {
                                Text("Clear")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .tint(.red)
                            .disabled(hfTokenValidating)
                        }
                    }

                    HStack {
                        if hfTokenValidating {
                            ProgressView().scaleEffect(0.7)
                            Text("Validating…").font(.caption).foregroundColor(.secondary)
                        } else if hfTokenIsSaved {
                            Label("Token saved", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundColor(.green)
                        } else {
                            Text("No token configured").font(.caption).foregroundColor(.secondary)
                        }
                    }

                    if let status = hfTokenStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(hfTokenStatusIsError ? .red : .green)
                    }

                    Link("Generate a token at huggingface.co/settings/tokens →",
                         destination: URL(string: "https://huggingface.co/settings/tokens")!)
                        .font(.caption)

                    Text("Required for gated repos like Gemma. Read scope is enough. Stored in the iCloud Keychain.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .confirmationDialog(
                    "Remove the saved Hugging Face token?",
                    isPresented: $showingHFTokenClearConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Remove Token", role: .destructive) {
                        clearHuggingFaceToken()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Gated model downloads will stop working until you save another token.")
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
            .navigationBarItems(
                leading: Button {
                    loadDownloadedModels()
                } label: {
                    Image(systemName: "arrow.clockwise")
                },
                trailing: Button("Done") {
                    dismiss()
                }
            )
            .onAppear {
                loadDownloadedModels()
                loadHuggingFaceTokenState()
            }
            .onChange(of: dirObserver.changeToken) { _, _ in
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
            .alert("Delete Failed", isPresented: $showingDeleteError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteErrorMessage)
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
                                    ProgressView(value: progress).animation(.linear(duration: 0.6), value: progress)
                                    HStack {
                                        Text(String(format: "%.1f%%", progress * 100))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        if let bps = downloader.activeDownloadSpeeds[customDownloadName], bps > 0 {
                                            Text("•")
                                                .font(.caption)
                                                .foregroundColor(.secondary.opacity(0.5))
                                            Text(downloadRateString(bps))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                    }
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
                                MLXModelDownloader.startDownload(repoID: customModelURL, modelName: customModelName)
                                customModelURL = ""
                                customModelName = ""
                                showingCustomURLSheet = false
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
                                    MLXModelDownloader.startDownload(repoID: customModelURL, modelName: customModelName)
                                    customModelURL = ""
                                    customModelName = ""
                                    showingCustomURLSheet = false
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
                    // Priority: in-flight > downloaded > failed > available.
                    // "downloaded" beats "failed" because the on-disk state is the source of truth —
                    // a stale failure marker shouldn't make a working model look broken.
                    if let progress = downloader.activeDownloads[model.0] {
                        HStack(spacing: 8) {
                            ProgressView(value: progress).animation(.linear(duration: 0.6), value: progress)
                                .progressViewStyle(LinearProgressViewStyle())
                                .frame(width: 100)
                            VStack(alignment: .trailing, spacing: 0) {
                                Text(String(format: "%.1f%%", progress * 100))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let bps = downloader.activeDownloadSpeeds[model.0], bps > 0 {
                                    Text(downloadRateString(bps))
                                        .font(.system(size: 9))
                                        .foregroundColor(.secondary.opacity(0.7))
                                }
                            }
                            .frame(width: 70)
                            Button {
                                downloader.cancelDownload(model.0)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Cancel download and remove partial files")
                        }
                    } else if downloadedModels.contains(where: { $0.name == model.0 }) {
                        Label("Downloaded", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                    } else if let failure = downloader.failedDownloads[model.0] {
                        HStack(spacing: 8) {
                            Label("Failed", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundColor(.orange)
                                .help(failure)
                            Button {
                                downloader.retryDownload(model.0)
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("Retry download")
                            Button {
                                downloader.clearFailedDownload(model.0)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Dismiss and clean up partial files")
                        }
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
    
    private var huggingFaceTokenSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hugging Face Access Token")
                .font(.headline)
                .padding(.horizontal)

            VStack(alignment: .leading, spacing: 8) {
                SecureField(hfTokenIsSaved ? "Enter a new token to replace the saved one" : "hf_...", text: $hfTokenInput)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .onSubmit { saveOrValidateHuggingFaceToken() }

                HStack(spacing: 8) {
                    Button(hfPrimaryButtonTitle) {
                        saveOrValidateHuggingFaceToken()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(hfTokenValidating ||
                              (hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hfTokenIsSaved))

                    if hfTokenIsSaved {
                        Button(role: .destructive) {
                            showingHFTokenClearConfirm = true
                        } label: {
                            Text("Clear")
                        }
                        .buttonStyle(.bordered)
                        .disabled(hfTokenValidating)
                    }

                    if hfTokenValidating {
                        ProgressView().scaleEffect(0.7)
                    }

                    Spacer()

                    if hfTokenIsSaved {
                        Label("Token saved", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                    } else {
                        Text("No token configured")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                if let status = hfTokenStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundColor(hfTokenStatusIsError ? .red : .green)
                }

                HStack(spacing: 4) {
                    Text("Required for gated repos like Gemma.")
                    Link("Generate a token →", destination: URL(string: "https://huggingface.co/settings/tokens")!)
                }
                .font(.caption)
                .foregroundColor(.secondary)

                Text("Read scope is enough. Stored in the iCloud Keychain.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)
            .padding(.horizontal)
            .confirmationDialog(
                "Remove the saved Hugging Face token?",
                isPresented: $showingHFTokenClearConfirm,
                titleVisibility: .visible
            ) {
                Button("Remove Token", role: .destructive) {
                    clearHuggingFaceToken()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Gated model downloads will stop working until you save another token.")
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
                            MLXModelDownloader.startDownload(repoID: customModelURL, modelName: customModelName)
                            customModelURL = ""
                            customModelName = ""
                            showingCustomURLSheet = false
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
                            HStack {
                                Text("Downloading \(customDownloadName.replacingOccurrences(of: ".gguf", with: ""))...")
                                    .font(.subheadline)
                                Spacer()
                                Button {
                                    downloader.cancelDownload(customDownloadName)
                                } label: {
                                    Label("Cancel", systemImage: "xmark.circle.fill")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.borderless)
                                .help("Cancel download and remove partial files")
                            }
                            ProgressView(value: progress).animation(.linear(duration: 0.6), value: progress)
                                .progressViewStyle(LinearProgressViewStyle())
                            HStack {
                                Text(String(format: "%.1f%%", progress * 100))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let bps = downloader.activeDownloadSpeeds[customDownloadName], bps > 0 {
                                    Text("•")
                                        .font(.caption)
                                        .foregroundColor(.secondary.opacity(0.5))
                                    Text(downloadRateString(bps))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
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

    /// Names of in-flight or failed downloads that aren't part of the curated available list —
    /// i.e. custom-URL downloads. Surfaced as a separate section so the user can manage them
    /// after the custom-URL sheet closes.
    private var pendingCustomDownloadNames: [String] {
        let knownNames = Set(availableModels.map { $0.0 })
        var names = Set<String>()
        for key in downloader.activeDownloads.keys where !knownNames.contains(key) {
            names.insert(key)
        }
        for key in downloader.failedDownloads.keys where !knownNames.contains(key) {
            names.insert(key)
        }
        return names.sorted()
    }

    private var pendingCustomDownloadsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pending Custom Downloads")
                .font(.headline)
                .padding(.horizontal)

            ForEach(pendingCustomDownloadNames, id: \.self) { name in
                HStack {
                    Text(name)
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    if let progress = downloader.activeDownloads[name] {
                        ProgressView(value: progress).animation(.linear(duration: 0.6), value: progress)
                            .progressViewStyle(LinearProgressViewStyle())
                            .frame(width: 100)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(String(format: "%.1f%%", progress * 100))
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if let bps = downloader.activeDownloadSpeeds[name], bps > 0 {
                                Text(downloadRateString(bps))
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary.opacity(0.7))
                            }
                        }
                        .frame(width: 70)
                        Button {
                            downloader.cancelDownload(name)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Cancel download and remove partial files")
                    } else if let failure = downloader.failedDownloads[name] {
                        Label("Failed", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.orange)
                            .help(failure)
                        Button {
                            downloader.retryDownload(name)
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        Button {
                            downloader.clearFailedDownload(name)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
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
    #endif
    
    private func loadHuggingFaceTokenState() {
        hfTokenIsSaved = KeychainManager.shared.exists(forKey: KeychainManager.huggingFaceTokenKey)
        hfTokenInput = ""
        hfTokenStatus = nil
        hfTokenStatusIsError = false
    }

    private var hfPrimaryButtonTitle: String {
        let hasInput = !hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasInput { return "Save" }
        return hfTokenIsSaved ? "Re-validate Saved Token" : "Save"
    }

    private func clearHuggingFaceToken() {
        _ = KeychainManager.shared.delete(forKey: KeychainManager.huggingFaceTokenKey)
        hfTokenIsSaved = false
        hfTokenInput = ""
        hfTokenStatusIsError = false
        hfTokenStatus = "Token cleared"
    }

    /// Single primary action — validates first via whoami, then saves on success.
    /// - Typed input is the new token to validate + save.
    /// - Empty input + saved token = re-validate the existing saved token (doesn't touch keychain).
    /// - Validation failure never replaces a saved token (avoids losing a working token to a typo
    ///   or transient network error).
    private func saveOrValidateHuggingFaceToken() {
        let typed = hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenToTest: String
        let willSave: Bool
        if !typed.isEmpty {
            tokenToTest = typed
            willSave = true
        } else if let saved = MLXModelDownloader.huggingFaceToken {
            tokenToTest = saved
            willSave = false
        } else {
            hfTokenStatusIsError = true
            hfTokenStatus = "Enter a token first"
            return
        }

        hfTokenValidating = true
        hfTokenStatus = nil
        Task {
            do {
                let user = try await MLXModelDownloader.validateHuggingFaceToken(tokenToTest)
                await MainActor.run {
                    if willSave {
                        let ok = KeychainManager.shared.setString(tokenToTest, forKey: KeychainManager.huggingFaceTokenKey)
                        if ok {
                            hfTokenIsSaved = true
                            hfTokenInput = ""
                            hfTokenStatus = "Saved — authenticated as @\(user)"
                            hfTokenStatusIsError = false
                        } else {
                            hfTokenStatus = "Validated as @\(user) but failed to save to Keychain"
                            hfTokenStatusIsError = true
                        }
                    } else {
                        hfTokenStatus = "Authenticated as @\(user)"
                        hfTokenStatusIsError = false
                    }
                    hfTokenValidating = false
                }
            } catch {
                await MainActor.run {
                    hfTokenStatus = "Validation failed: \(error.localizedDescription)"
                    hfTokenStatusIsError = true
                    hfTokenValidating = false
                    // Intentionally leave hfTokenInput and the saved token untouched —
                    // user can fix the typo and retry without re-pasting.
                }
            }
        }
    }

    private func loadDownloadedModels() {
        var models: [(name: String, size: String)] = []

        // 1. MLX models via centralized resolver (checks mlx-models/ and Hub cache)
        let mlxModels = MLXModelDownloader.shared.listDownloadedModelsDetailed()
        var partial: Set<String> = []
        for model in mlxModels {
            guard model.name != MLXModelRegistry.bundledModelName else { continue }
            models.append((name: model.name, size: model.size))
            if model.isPartial { partial.insert(model.name) }
        }
        partialModelNames = partial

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

        // Reconcile: drop any stale failure markers for models that are actually on disk
        // (and not flagged as partial). Without this, a transient failure that left files
        // on disk would leave the row stuck in the "Failed" UI forever.
        let downloadedNames = Set(models.filter { !$0.size.contains("Partial") }.map { $0.name })
        for name in downloadedNames where MLXModelDownloader.shared.failedDownloads[name] != nil {
            MLXModelDownloader.shared.failedDownloads.removeValue(forKey: name)
        }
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
        var failureMessage: String?

        if name.hasSuffix(".gguf"),
           let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            // Legacy GGUF lives directly under ~/Documents/
            let ggufPath = docsURL.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: ggufPath.path) {
                do {
                    try FileManager.default.removeItem(at: ggufPath)
                } catch {
                    failureMessage = error.localizedDescription
                }
            } else {
                failureMessage = "No file found on disk for '\(name)'"
            }
        } else {
            // MLX models: delegate to the centralized deleter so symlink + Hub
            // cache + partial-download dirs all get cleaned up consistently.
            do {
                try MLXModelDownloader.shared.deleteModel(name)
            } catch {
                failureMessage = error.localizedDescription
            }
        }

        // Always refresh — on-disk state may have partially changed even on failure,
        // and an unconditional refresh keeps the UI from going stale on silent errors.
        loadDownloadedModels()

        if name == selectedLocalModel {
            selectedLocalModel = MLXModelRegistry.bundledModelName
            UserDefaults.standard.set(MLXModelRegistry.bundledModelName, forKey: "SelectedLocalModel")
        }
        if name == appIntentsModel {
            appIntentsModel = MLXModelRegistry.bundledModelName
            UserDefaults.standard.set(MLXModelRegistry.bundledModelName, forKey: "AppIntentsModel")
        }

        if let message = failureMessage {
            deleteErrorMessage = message
            showingDeleteError = true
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

// MARK: - Models Directory Observer

/// Watches mlx-models/ and the Hub cache for changes — new model dirs, deletions, and the
/// per-shard renames that happen during a download. Bumps `changeToken` (debounced) so a
/// `.onChange` on the publishing value in the view triggers a list refresh.
///
/// Why two layers of watching: mlx-models/ only sees symlink creation when a download completes.
/// huggingface/models/ sees org-dir creation. The org subdirs themselves see per-file events
/// during a download — but we don't need that for the list (progress is tracked separately),
/// just enough granularity to notice new and deleted models.
@MainActor
final class ModelsDirectoryObserver: ObservableObject {
    @Published private(set) var changeToken: Int = 0

    private var sources: [DispatchSourceFileSystemObject] = []
    private var watchedPaths: Set<String> = []
    private var refreshWorkItem: DispatchWorkItem?

    init() {
        start()
    }

    deinit {
        for src in sources { src.cancel() }
    }

    /// Open watches on every directory we care about. Safe to call repeatedly — re-runs after
    /// a change so newly-created org dirs in the Hub cache get added to the watch list.
    func start() {
        // Cancel existing watches
        for src in sources { src.cancel() }
        sources.removeAll()
        watchedPaths.removeAll()

        let fm = FileManager.default
        let mlxDir = MLXModelDownloader.modelsDirectory
        let hubBase = MLXModelDownloader.hubCacheDirectory

        // Make sure both exist so open() succeeds
        try? fm.createDirectory(at: mlxDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: hubBase, withIntermediateDirectories: true)

        var dirs: [URL] = [mlxDir, hubBase]
        if let orgs = try? fm.contentsOfDirectory(at: hubBase, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for url in orgs {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    dirs.append(url)
                }
            }
        }

        for dir in dirs {
            watch(dir)
        }
    }

    private func watch(_ dir: URL) {
        guard !watchedPaths.contains(dir.path) else { return }
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend],
            queue: .main
        )
        src.setEventHandler { [weak self] in self?.scheduleRefresh() }
        src.setCancelHandler { close(fd) }
        src.resume()
        sources.append(src)
        watchedPaths.insert(dir.path)
    }

    /// Debounce — Hub may write many files per second during a download.
    private func scheduleRefresh() {
        refreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.changeToken &+= 1
            // Re-run start() so new org dirs get added to the watch set
            self.start()
        }
        refreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }
}
