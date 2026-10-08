//
//  OnDeviceModelsView.swift
//  Ari
//
//  The settings for pictures made on this device, and the "Import Model…"
//  control shared with the language model list.
//

import SwiftUI
import UniformTypeIdentifiers
import CheckpointKit

// MARK: - Import

/// Runs one import at a time and keeps its progress, so the bar survives the
/// settings page being closed and reopened, and shows in both places the
/// control appears.
@MainActor
final class ModelImportCenter: ObservableObject {

    static let shared = ModelImportCenter()

    @Published private(set) var importingName: String?
    @Published private(set) var progress: Double?
    @Published private(set) var lastResult: String?
    @Published private(set) var lastError: String?
    /// A checkpoint that passed inspection, waiting for "copy or use in
    /// place".
    @Published var pendingCheckpoint: PendingCheckpoint?

    struct PendingCheckpoint: Identifiable, Equatable {
        var url: URL
        var displayName: String
        var bytes: Int64
        var id: URL { url }
    }

    private var task: Task<Void, Never>?

    private init() {}

    var isImporting: Bool { task != nil }

    func start(_ picked: Result<[URL], Error>) {
        lastResult = nil
        lastError = nil
        let url: URL
        switch picked {
        case .success(let urls):
            guard let first = urls.first else { return }
            url = first
        case .failure(let error):
            lastError = error.localizedDescription
            return
        }
        guard task == nil else { return }

        // A checkpoint is looked at first — its header says in a moment
        // whether it can be used at all — and only then is the question of
        // copying seven gigabytes or using the file in place worth asking.
        if url.pathExtension.lowercased() == "safetensors" && CheckpointSupport.isAvailable {
            Task { [weak self] in
                let result: Result<ModelImportPlan, Error> = await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return Result { try ModelImporter.plan(for: url) }
                }.value
                switch result {
                case .success(let plan):
                    self?.pendingCheckpoint = PendingCheckpoint(url: url, displayName: plan.displayName, bytes: plan.totalBytes)
                case .failure(let error):
                    self?.lastError = error.localizedDescription
                }
            }
            return
        }
        begin(url, mode: .copy)
    }

    /// The answer to "copy or use in place".
    func importPending(_ mode: CheckpointImportMode) {
        guard let pending = pendingCheckpoint else { return }
        pendingCheckpoint = nil
        begin(pending.url, mode: mode)
    }

    private func begin(_ url: URL, mode: CheckpointImportMode) {
        guard task == nil else { return }
        importingName = url.lastPathComponent
        progress = 0
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progress = fraction }
        }
        task = Task { [weak self] in
            do {
                let result = try await ModelImporter.importModel(from: url, mode: mode, progress: report)
                self?.finished(result.plan, at: result.location, mode: mode)
            } catch {
                self?.lastError = error.localizedDescription
            }
            self?.importingName = nil
            self?.progress = nil
            self?.task = nil
        }
    }

    func cancel() { task?.cancel() }

    private func finished(_ plan: ModelImportPlan, at location: URL, mode: CheckpointImportMode) {
        switch plan.kind {
        case .languageModel:
            NotificationCenter.default.post(
                name: .mlxModelDownloadFinished, object: location.lastPathComponent
            )
            lastResult = String(localized: "Imported \(plan.displayName). It's in the list of downloaded models.")
        case .imageModel:
            LocalDiffusion.shared.didImport()
            lastResult = String(localized: "Imported \(plan.displayName). It's under On-Device Pictures.")
        case .imageCheckpoint:
            LocalDiffusion.shared.didImport()
            let defaults = UserDefaults.standard
            if (defaults.string(forKey: LocalDiffusion.preferredModelKey) ?? "").isEmpty {
                defaults.set(location.lastPathComponent, forKey: LocalDiffusion.preferredModelKey)
            }
            lastResult = mode == .reference
                ? String(localized: "Added \(plan.displayName). Ari reads the file where it is, so leave it there. It's under On-Device Pictures.")
                : String(localized: "Imported \(plan.displayName). It's under On-Device Pictures.")
        }
    }
}

/// "Import Model…" with its progress and its answer.
struct ModelImportControl: View {

    @ObservedObject private var center = ModelImportCenter.shared
    @State private var picking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                picking = true
            } label: {
                Label("Import Model…", systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(center.isImporting)
            .accessibilityIdentifier("importModelButton")
            .fileImporter(
                isPresented: $picking,
                allowedContentTypes: [.folder, .item],
                allowsMultipleSelection: false
            ) { result in
                center.start(result)
            }
            .confirmationDialog(
                Text("Import \(center.pendingCheckpoint?.displayName ?? "")"),
                isPresented: Binding(
                    get: { center.pendingCheckpoint != nil },
                    set: { if !$0 { center.pendingCheckpoint = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Copy into Ari") { center.importPending(.copy) }
                Button("Use the File Where It Is") { center.importPending(.reference) }
                Button("Cancel", role: .cancel) { center.pendingCheckpoint = nil }
            } message: {
                Text("A copy keeps working if the original is moved or deleted, and takes another \(ByteCountFormatter.string(fromByteCount: center.pendingCheckpoint?.bytes ?? 0, countStyle: .file)). Using the file where it is takes no extra space.")
            }

            if let name = center.importingName {
                HStack {
                    ProgressView(value: center.progress ?? 0) {
                        Text("Importing \(name)…")
                            .font(.caption)
                    }
                    Button("Cancel", role: .cancel) { center.cancel() }
                        .buttonStyle(.borderless)
                }
            }
            if let result = center.lastResult {
                Text(result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = center.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            (CheckpointSupport.isAvailable
                 ? Text("Choose a model folder: an MLX language model (config.json, tokenizer and .safetensors weights), or Core ML Stable Diffusion resources (.mlmodelc folders with vocab.json and merges.txt). Or choose a single Stable Diffusion checkpoint file (.safetensors): SDXL, Pony, Illustrious, NoobAI, 1.5 or 2.x.")
                 : Text("Choose a model folder: an MLX language model (config.json, tokenizer and .safetensors weights), or Core ML Stable Diffusion resources (.mlmodelc folders with vocab.json and merges.txt)."))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - On-device pictures

struct OnDeviceImageModelsSection: View {

    @ObservedObject private var diffusion = LocalDiffusion.shared
    @AppStorage(LocalDiffusion.preferredModelKey) private var preferredID = ""
    @State private var failure: String?

    var body: some View {
        let _ = diffusion.revision
        let models = diffusion.listedModels()
        let installed = models.filter { diffusion.isInstalled($0) }

        Section {
            ForEach(models) { model in
                row(for: model)
            }
            if installed.count > 1 {
                Picker("Use for pictures", selection: $preferredID) {
                    ForEach(installed) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
            }
            if let family = (installed.first { $0.id == preferredID } ?? installed.first)?.checkpoint?.family
                ?? installed.first(where: { $0.checkpoint != nil })?.checkpoint?.family {
                CheckpointPictureSettings(family: family)
            }
            ModelImportControl()
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("On-Device Pictures")
        } footer: {
            (CheckpointSupport.isAvailable
                 ? Text("Pictures from a sentence, made on this device — nothing leaves it. Ari uses them when you ask for a picture while Apple Intelligence or a downloaded model is selected. Imported Stable Diffusion checkpoints (.safetensors) run with MLX; .ckpt files can't be used.")
                 : Text("Pictures from a sentence, made on this device with Core ML — nothing leaves it. Ari uses them when you ask for a picture while Apple Intelligence or a downloaded model is selected."))
                .font(.caption)
        }
    }

    @ViewBuilder
    private func row(for model: LocalDiffusionModel) -> some View {
        let installed = diffusion.isInstalled(model)
        let progress = diffusion.downloadProgress[model.id]
        let unsupported = LocalDiffusionCatalog.unsupportedReason(model)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.displayName)
                    Text(model.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let progress {
                    ProgressView(value: progress)
                        .frame(width: 80)
                    Button {
                        diffusion.cancelDownload(model)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Cancel"))
                } else if installed || model.isImported {
                    Button("Remove", role: .destructive) {
                        Task { await diffusion.remove(model) }
                    }
                    .buttonStyle(.borderless)
                } else if unsupported == nil {
                    Button("Download") { download(model) }
                        .buttonStyle(.borderless)
                }
            }

            HStack(spacing: 6) {
                if let checkpoint = model.checkpoint, checkpoint.isReferenced {
                    installed ? Text("Used where it is") : Text("File not found")
                } else if installed {
                    Text(ByteCountFormatter.string(
                        fromByteCount: Int64(diffusion.diskUsage(of: model)), countStyle: .file
                    ))
                } else if model.checkpoint != nil {
                    Text("File not found")
                } else if let unsupported {
                    Text(unsupported)
                } else {
                    Text(ByteCountFormatter.string(
                        fromByteCount: Int64(model.approximateGigabytes * 1_000_000_000), countStyle: .file
                    ))
                }
                if !model.licence.isEmpty {
                    Text("·")
                    Text(model.licence)
                }
                if let page = model.sourcePage {
                    Text("·")
                    Link("Source", destination: page)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func download(_ model: LocalDiffusionModel) {
        failure = nil
        Task {
            do {
                try await diffusion.install(model)
                if preferredID.isEmpty { preferredID = model.id }
            } catch LocalDiffusionError.cancelled {
                // Asked for.
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}


// MARK: - Checkpoint picture settings

/// Size, steps, guidance and sampler for pictures from imported checkpoints.
/// Core ML models keep their own fixed settings.
struct CheckpointPictureSettings: View {

    /// Whose defaults "Model default" shows: the model pictures use.
    var family: CheckpointFamily

    @AppStorage(CheckpointGenerationSettings.stepsKey) private var steps = 0
    @AppStorage(CheckpointGenerationSettings.guidanceKey) private var guidance = 0.0
    @AppStorage(CheckpointGenerationSettings.sizeKey) private var size = 0
    @AppStorage(CheckpointGenerationSettings.samplerKey) private var sampler = DiffusionSampler.dpmPlusPlus2MKarras.rawValue
    @AppStorage(CheckpointGenerationSettings.negativePromptKey) private var negativePrompt = ""

    var body: some View {
        // Zero means "the model's default", which for XL is 1024 pixels,
        // 25 steps and guidance 6.
        let defaults = (steps: family.defaultSteps, guidance: family.defaultGuidance)
        DisclosureGroup("Checkpoint Picture Settings") {
            Picker("Size", selection: $size) {
                Text("Model default").tag(0)
                ForEach(CheckpointGenerationSettings.sizes, id: \.self) { value in
                    Text(verbatim: "\(value) × \(value)").tag(value)
                }
            }
            Stepper(value: Binding(
                get: { steps == 0 ? defaults.steps : steps },
                set: { steps = $0 }
            ), in: 5...80) {
                Text("Steps: \(steps == 0 ? defaults.steps : steps)")
            }
            Stepper(value: Binding(
                get: { guidance == 0 ? Double(defaults.guidance) : guidance },
                set: { guidance = $0 }
            ), in: 1...20, step: 0.5) {
                Text("Guidance: \(String(format: "%.1f", guidance == 0 ? Double(defaults.guidance) : guidance))")
            }
            Picker("Sampler", selection: $sampler) {
                Text(verbatim: "DPM++ 2M Karras").tag(DiffusionSampler.dpmPlusPlus2MKarras.rawValue)
                Text(verbatim: "Euler").tag(DiffusionSampler.euler.rawValue)
            }
            TextField("Negative prompt", text: $negativePrompt, axis: .vertical)
                .lineLimit(1...3)
            Button("Restore Defaults") {
                steps = 0
                guidance = 0
                size = 0
                sampler = DiffusionSampler.dpmPlusPlus2MKarras.rawValue
                negativePrompt = ""
            }
            .buttonStyle(.borderless)
            Text("Larger pictures and more steps take longer and need more memory. SDXL models are made for 1024 × 1024.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
