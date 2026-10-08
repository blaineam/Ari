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

        Section {
            ForEach(models) { model in
                PictureModelRow(model: model, onDownload: { download(model) })
            }
            PictureModelPicker()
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

/// "Use for pictures": every model a picture can be made with, whichever way
/// it arrived. Shown as soon as there is one, so a single imported model is
/// visibly the one in use.
struct PictureModelPicker: View {

    @ObservedObject private var diffusion = LocalDiffusion.shared
    @AppStorage(LocalDiffusion.preferredModelKey) private var preferredID = ""

    var body: some View {
        let _ = diffusion.revision
        let choices = diffusion.selectableModels()
        if !choices.isEmpty {
            Picker("Use for pictures", selection: Binding(
                get: { diffusion.preferredInstalledModel?.id ?? choices[0].id },
                set: { preferredID = $0 }
            )) {
                ForEach(choices) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .accessibilityIdentifier("pictureModelPicker")
        }
    }
}

/// One picture model: name, what it is, how big, where it lives, and what
/// can be done with it. A checkpoint's row opens its settings.
struct PictureModelRow: View {

    var model: LocalDiffusionModel
    var onDownload: () -> Void = {}

    @ObservedObject private var diffusion = LocalDiffusion.shared
    @State private var showingSettings = false
    @State private var locating = false
    @State private var failure: String?

    var body: some View {
        let _ = diffusion.revision
        let installed = diffusion.isInstalled(model)
        let progress = diffusion.downloadProgress[model.id]
        let unsupported = LocalDiffusionCatalog.unsupportedReason(model)
        let missing = model.checkpoint != nil && !installed

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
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
                } else if model.checkpoint != nil {
                    if !missing {
                        Button("Settings…") { showingSettings = true }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("pictureModelSettings-\(model.displayName)")
                    }
                } else if installed || model.isImported {
                    Button("Remove", role: .destructive) {
                        Task { await diffusion.remove(model) }
                    }
                    .buttonStyle(.borderless)
                } else if unsupported == nil {
                    Button("Download", action: onDownload)
                        .buttonStyle(.borderless)
                }
            }

            if let checkpoint = model.checkpoint {
                checkpointDetails(checkpoint, missing: missing, unsupported: unsupported)
            } else {
                coreMLDetails(installed: installed, unsupported: unsupported)
            }
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pictureModelRow-\(model.displayName)")
        .sheet(isPresented: $showingSettings) {
            CheckpointModelSettingsView(model: model)
        }
        .fileImporter(isPresented: $locating, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            failure = nil
            Task {
                do {
                    try await diffusion.relocate(model, to: url)
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func checkpointDetails(_ checkpoint: CheckpointInfo, missing: Bool, unsupported: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(ByteCountFormatter.string(fromByteCount: checkpoint.fileSize, countStyle: .file))
                Text("·")
                checkpoint.isReferenced ? Text("Referenced") : Text("Copied")
                if let unsupported, !missing {
                    Text("·")
                    Text(unsupported)
                }
            }
            if missing {
                Label {
                    Text("Can't find the file. It may have been moved, renamed or deleted, or its drive isn't connected.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.orange)
                HStack {
                    if checkpoint.isReferenced {
                        Button("Locate…") { locating = true }
                            .buttonStyle(.borderless)
                    }
                    Button("Remove", role: .destructive) {
                        Task { await diffusion.remove(model) }
                    }
                    .buttonStyle(.borderless)
                }
                .font(.caption)
            }
            if let path = diffusion.checkpointFileURL(model)?.path ?? checkpoint.originalPath {
                Text(verbatim: path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func coreMLDetails(installed: Bool, unsupported: String?) -> some View {
        HStack(spacing: 6) {
            if installed {
                Text(ByteCountFormatter.string(
                    fromByteCount: Int64(diffusion.diskUsage(of: model)), countStyle: .file
                ))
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
}

/// The picture models, for the Local Models page: the same rows and picker
/// as On-Device Pictures, so a checkpoint imported from here is visible here.
struct PictureModelsList: View {

    @ObservedObject private var diffusion = LocalDiffusion.shared

    var body: some View {
        let _ = diffusion.revision
        let models = diffusion.listedModels().filter { $0.isImported || diffusion.isInstalled($0) }
        if !models.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Picture Models")
                    .font(.headline)
                    .padding(.top, 8)
                ForEach(models) { model in
                    PictureModelRow(model: model)
                    Divider()
                }
                PictureModelPicker()
            }
        }
    }
}

// MARK: - Per-checkpoint settings

/// Size, steps, guidance, sampler, negative prompt and precision for one
/// checkpoint, plus Remove. Starts from the defaults of the model's family.
struct CheckpointModelSettingsView: View {

    var model: LocalDiffusionModel

    @Environment(\.dismiss) private var dismiss
    @State private var settings: CheckpointGenerationSettings
    @State private var confirmingRemove = false

    init(model: LocalDiffusionModel) {
        self.model = model
        let info = model.checkpoint ?? CheckpointInfo(family: .sdxl, prediction: .epsilon, fileName: "", bookmark: nil, fileSize: 0, parameterCount: 0)
        _settings = State(initialValue: CheckpointGenerationSettings.load(modelID: model.id, info: info))
    }

    private var defaults: CheckpointGenerationSettings {
        model.checkpoint.map(CheckpointGenerationSettings.defaults(for:)) ?? settings
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Size", selection: $settings.size) {
                        ForEach(CheckpointGenerationSettings.sizes, id: \.self) { value in
                            Text(verbatim: "\(value) × \(value)").tag(value)
                        }
                    }
                    .accessibilityIdentifier("checkpointSizePicker")
                    Stepper(value: $settings.steps, in: CheckpointGenerationSettings.stepRange) {
                        Text("Steps: \(settings.steps)")
                    }
                    .accessibilityIdentifier("checkpointStepsStepper")
                    Stepper(value: Binding(
                        get: { Double(settings.guidance) },
                        set: { settings.guidance = Float($0) }
                    ), in: 1...20, step: 0.5) {
                        Text("Guidance: \(String(format: "%.1f", settings.guidance))")
                    }
                    Picker("Sampler", selection: $settings.sampler) {
                        Text(verbatim: "DPM++ 2M Karras").tag(DiffusionSampler.dpmPlusPlus2MKarras)
                        Text(verbatim: "Euler").tag(DiffusionSampler.euler)
                    }
                    TextField("Negative prompt", text: $settings.negativePrompt, axis: .vertical)
                        .lineLimit(1...4)
                    if CheckpointSupport.isAvailable, model.checkpoint?.family == .sdxl {
                        Toggle(isOn: Binding(
                            get: { settings.unetBits() == 8 },
                            set: { settings.eightBitUNet = $0 }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("8-bit U-Net")
                                Text("Uses about 2.5 GB less memory, with little visible difference.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Defaults for this kind of model: \(defaults.size) × \(defaults.size), \(defaults.steps) steps, guidance \(String(format: "%.1f", defaults.guidance)). Larger pictures and more steps take longer and need more memory.")
                }
                Section {
                    Button("Restore Defaults") { settings = defaults }
                    Button("Remove Model", role: .destructive) { confirmingRemove = true }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(model.displayName)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("checkpointSettingsDone")
                }
            }
            .confirmationDialog(Text("Remove \(model.displayName)?"), isPresented: $confirmingRemove, titleVisibility: .visible) {
                Button("Remove Model", role: .destructive) {
                    Task {
                        await LocalDiffusion.shared.remove(model)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                (model.checkpoint?.isReferenced == true
                    ? Text("Ari forgets the model. The file itself stays where it is.")
                    : Text("Ari deletes its copy of the model."))
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
        .onChange(of: settings) { _, value in
            value.save(modelID: model.id)
        }
    }
}
