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
        /// About how big the on-device copy will be (iPhone and iPad).
        var compactBytes: Int64 = 0
        var freeBytes: Int64?
        var id: URL { url }
    }

    /// What is being imported, so leaving the screen can stop an on-device
    /// copy (it runs on the GPU, which iOS takes away from background apps).
    private var runningMode: CheckpointImportMode?

    #if os(iOS)
    private var resignObserver: NSObjectProtocol?

    private func observeLeavingTheScreen() {
        guard resignObserver == nil else { return }
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.runningMode == .compactCopy, let task = self.task else { return }
                task.cancel()
                self.stoppedForBackground = true
            }
        }
    }
    #endif

    private var stoppedForBackground = false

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
                    let compact = plan.checkpoint.map {
                        CompactCacheInfo.estimatedBytes(parameterCount: $0.parameterCount, family: $0.family, bits: 4)
                    } ?? 0
                    self?.pendingCheckpoint = PendingCheckpoint(
                        url: url, displayName: plan.displayName, bytes: plan.totalBytes,
                        compactBytes: compact,
                        freeBytes: ModelImporter.availableCapacity(at: LocalDiffusion.directory)
                    )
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
        runningMode = mode
        stoppedForBackground = false
        #if os(iOS)
        if mode == .compactCopy { observeLeavingTheScreen() }
        #endif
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
                if self?.stoppedForBackground == true {
                    self?.lastError = String(localized: "Stopped because Ari left the screen: iPhone and iPad don't let apps use the graphics processor in the background. Import again and keep Ari open until it finishes.")
                } else {
                    self?.lastError = error.localizedDescription
                }
            }
            self?.runningMode = nil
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
                // Built like the "Download from Custom URL" row beside it, so
                // the two share one icon column and one text edge.
                HStack {
                    Image(systemName: "square.and.arrow.down")
                        .frame(width: 22)
                    Text("Import Model…")
                    Spacer()
                }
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
                if CheckpointSupport.runsOriginals {
                    Button("Copy into Ari") { center.importPending(.copy) }
                    Button("Use the File Where It Is") { center.importPending(.reference) }
                } else {
                    Button("Make On-Device Copy") { center.importPending(.compactCopy) }
                }
                Button("Cancel", role: .cancel) { center.pendingCheckpoint = nil }
            } message: {
                if CheckpointSupport.runsOriginals {
                    Text("A copy keeps working if the original is moved or deleted, and takes another \(ByteCountFormatter.string(fromByteCount: center.pendingCheckpoint?.bytes ?? 0, countStyle: .file)). Using the file where it is takes no extra space.")
                } else {
                    Text("Ari reads the \(ByteCountFormatter.string(fromByteCount: center.pendingCheckpoint?.bytes ?? 0, countStyle: .file)) file once and keeps a compact copy of about \(ByteCountFormatter.string(fromByteCount: center.pendingCheckpoint?.compactBytes ?? 0, countStyle: .file)) for this device (\(ByteCountFormatter.string(fromByteCount: center.pendingCheckpoint?.freeBytes ?? 0, countStyle: .file)) free). You can delete the original afterwards. Keep Ari open until it finishes.")
                }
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
    @State private var browsing = false

    var body: some View {
        let _ = diffusion.revision
        let models = diffusion.listedModels()

        Section {
            ForEach(models) { model in
                PictureModelRow(model: model, onDownload: { download(model) })
            }
            PictureModelPicker()
            Button {
                browsing = true
            } label: {
                Label("Browse Models…", systemImage: "square.grid.2x2")
            }
            .accessibilityIdentifier("browsePictureModels")
            .sheet(isPresented: $browsing) {
                PictureModelBrowserView()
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

    @ObservedObject private var registry = AriHelpersRegistry.shared

    var body: some View {
        let _ = diffusion.revision
        let choices = diffusion.selectableModels()
        let remote = RemotePictureModel.available(on: registry.registeredDevices, excluding: DeviceIdentification.deviceID)
        if !choices.isEmpty || !remote.isEmpty {
            Picker("Use for pictures", selection: Binding(
                get: {
                    if let chosen = diffusion.preferredRemotePictureModel { return chosen.id }
                    return diffusion.preferredInstalledModel?.id ?? choices.first?.id ?? remote[0].id
                },
                set: { preferredID = $0 }
            )) {
                ForEach(choices) { model in
                    Text(model.displayName).tag(model.id)
                }
                ForEach(remote) { model in
                    Text("\(model.name) on \(model.deviceName)").tag(model.id)
                }
            }
            .accessibilityIdentifier("pictureModelPicker")
            if diffusion.preferredRemotePictureModel != nil {
                Text("Pictures you ask for are made on that device and come back here, with their progress.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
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
                if checkpoint.isCompact {
                    Text("On-device copy, \(checkpoint.compactBits ?? 4)-bit")
                } else {
                    checkpoint.isReferenced ? Text("Referenced") : Text("Copied")
                }
            }
            if let unsupported, !missing {
                // Its own line: squeezed into the row above it wrapped into a
                // narrow column beside the size.
                Text(unsupported)
                    .fixedSize(horizontal: false, vertical: true)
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

    /// The Mac's Local Models page draws every row as a rounded card;
    /// inside an iOS List the rows are the list's own.
    var cards: Bool = false

    @ObservedObject private var diffusion = LocalDiffusion.shared

    var body: some View {
        let _ = diffusion.revision
        let models = diffusion.listedModels().filter { $0.isImported || diffusion.isInstalled($0) }
        if !models.isEmpty {
            VStack(alignment: .leading, spacing: cards ? 12 : 8) {
                Text("Picture Models")
                    .font(.headline)
                    .padding(.top, 8)
                ForEach(models) { model in
                    if cards {
                        PictureModelRow(model: model)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.1)))
                    } else {
                        PictureModelRow(model: model)
                        Divider()
                    }
                }
                if cards {
                    PictureModelPicker()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.1)))
                } else {
                    PictureModelPicker()
                }
            }
        }
    }
}

/// The picture models as a List section of their own (iOS Local Models).
struct PictureModelsSection: View {

    @ObservedObject private var diffusion = LocalDiffusion.shared

    var body: some View {
        let _ = diffusion.revision
        let models = diffusion.listedModels().filter { $0.isImported || diffusion.isInstalled($0) }
        if !models.isEmpty {
            Section {
                ForEach(models) { model in
                    PictureModelRow(model: model)
                }
                PictureModelPicker()
            } header: {
                Text("Picture Models")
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
    @ObservedObject private var suite = AriSuite.shared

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
                if !suite.hasFullAccess {
                    // Free uses the model's defaults; customising them is part of Ari Pro.
                    Section {
                        AriLockedPanel(feature: .mediaGenerationSettings)
                    } footer: {
                        Text("Defaults for this kind of model: \(defaults.size) × \(defaults.size), \(defaults.steps) steps, guidance \(String(format: "%.1f", defaults.guidance)).")
                    }
                } else {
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
                    if CheckpointSupport.runsOriginals, model.checkpoint?.isCompact == false, model.checkpoint?.family == .sdxl {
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
                if !suite.hasFullAccess {
                    Section {
                        Button("Remove Model", role: .destructive) { confirmingRemove = true }
                    }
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


// MARK: - Browse models

/// The curated directory of picture models: what each is good for, how big
/// it is, what it needs, its licence — and a Download button for the ones
/// this device can run. The rest are shown greyed out, with the reason.
struct PictureModelBrowserView: View {

    @ObservedObject private var diffusion = LocalDiffusion.shared
    @Environment(\.dismiss) private var dismiss
    @State private var failure: [String: String] = [:]

    var body: some View {
        let _ = diffusion.revision
        let device = LocalDiffusionCatalog.currentDevice
        let entries = LocalDiffusionCatalog.directory.entries(for: device)
        NavigationStack {
            List {
                Section {
                    ForEach(entries, id: \.entry.id) { item in
                        row(item.entry, item.availability)
                    }
                } footer: {
                    Text("Every model here is published by its makers under a licence that allows it to be shared and used. Pictures are made on this device; nothing is uploaded.")
                }
            }
            .navigationTitle(Text("Browse Models"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func isInstalled(_ entry: PictureModelDirectory.Entry) -> Bool {
        switch entry.kind {
        case .coreML:
            return diffusion.isInstalled(LocalDiffusionCatalog.model(from: entry))
        case .checkpoint:
            return diffusion.importedModels().contains { $0.id == entry.id }
        }
    }

    @ViewBuilder
    private func row(_ entry: PictureModelDirectory.Entry, _ availability: PictureModelDirectory.Availability) -> some View {
        let installed = isInstalled(entry)
        let progress = diffusion.downloadProgress[entry.id]
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.headline)
                    Text(entry.localizedSummary())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let progress {
                    ProgressView(value: progress)
                        .frame(width: 80)
                    Button {
                        cancel(entry)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Cancel"))
                } else if installed {
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if availability == .available {
                    Button("Download") { download(entry) }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("download-\(entry.id)")
                }
            }
            HStack(spacing: 6) {
                Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                if entry.minimumMemoryGB > 0 {
                    Text("·")
                    Text("Needs \(Int(entry.minimumMemoryGB.rounded(.up))) GB of memory")
                }
                Text("·")
                platformText(entry)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Link(destination: entry.licenceURL) { Text("Licence: \(entry.licence)") }
                if let source = entry.sourceURL {
                    Text("·")
                    Link("Source", destination: source)
                }
            }
            .font(.caption2)
            if let reason = Self.reason(availability) {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = failure[entry.id] {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .opacity(availability == .available || installed ? 1 : 0.6)
    }

    private func platformText(_ entry: PictureModelDirectory.Entry) -> Text {
        let ios = entry.platforms.contains(.ios)
        let mac = entry.platforms.contains(.macos)
        if ios && mac { return Text("iPhone, iPad and Mac") }
        if ios { return Text("iPhone and iPad") }
        return Text("Mac")
    }

    static func reason(_ availability: PictureModelDirectory.Availability) -> String? {
        switch availability {
        case .available:
            return nil
        case .otherPlatform(.macos):
            return String(localized: "Runs on a Mac. Download it there, then pick it here under “Use for pictures” to have your Mac make the picture.")
        case .otherPlatform(.ios):
            return String(localized: "Made for iPhone and iPad; this device has its own version above.")
        case .needsMemory(let needed, let has):
            return String(localized: "Needs \(needed) GB of memory; this device has \(has) GB.")
        case .needsMLX:
            return String(localized: "Single-file checkpoints can't run on this device.")
        }
    }

    private func download(_ entry: PictureModelDirectory.Entry) {
        failure[entry.id] = nil
        Task {
            do {
                switch entry.kind {
                case .coreML:
                    try await diffusion.install(LocalDiffusionCatalog.model(from: entry))
                case .checkpoint:
                    try await diffusion.downloadCheckpoint(entry)
                }
            } catch LocalDiffusionError.cancelled {
                // Asked for.
            } catch {
                failure[entry.id] = error.localizedDescription
            }
        }
    }

    private func cancel(_ entry: PictureModelDirectory.Entry) {
        switch entry.kind {
        case .coreML: diffusion.cancelDownload(LocalDiffusionCatalog.model(from: entry))
        case .checkpoint: diffusion.cancelDownload(id: entry.id)
        }
    }
}

// MARK: - Picture settings for one conversation

/// The settings this conversation's pictures are made with, each showing its
/// effective value and where it comes from — this conversation, the model's
/// own settings, or the model type's default — with a way back to the
/// model's value. Changes are kept with the conversation and sync with it.
struct ConversationPictureSettingsView: View {

    @State var conversation: Conversation
    var onChange: (Conversation) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var diffusion = LocalDiffusion.shared
    @ObservedObject private var suite = AriSuite.shared

    private var overrides: PictureOverrides { conversation.pictureOverrides ?? PictureOverrides() }

    private func update(_ change: (inout PictureOverrides) -> Void) {
        var value = overrides
        change(&value)
        conversation.pictureOverrides = value.isEmpty ? nil : value
        onChange(conversation)
    }

    var body: some View {
        let model = diffusion.pictureModel(for: conversation)
        NavigationStack {
            Form {
                if let model {
                    let resolved = PictureSettingsResolution.effective(for: model, conversation: conversation.pictureOverrides)
                    let fields = Set(PictureSettingsResolution.fields(for: model))
                    Section {
                        Text(model.displayName)
                            .font(.headline)
                    } footer: {
                        Text("Settings here apply to this conversation only, over the model's own settings.")
                    }
                    if !suite.hasFullAccess {
                        // Free makes pictures with the model's defaults; customising them is part of Ari Pro.
                        Section { AriLockedPanel(feature: .mediaGenerationSettings) }
                    } else {
                    Section {
                        if fields.contains(.size) {
                            field(.size, resolved.sources) {
                                Picker("Size", selection: Binding(
                                    get: { resolved.settings.size },
                                    set: { value in update { $0.size = value } }
                                )) {
                                    ForEach(CheckpointGenerationSettings.sizes, id: \.self) { value in
                                        Text(verbatim: "\(value) × \(value)").tag(value)
                                    }
                                }
                            } reset: { update { $0.size = nil } }
                        }
                        field(.steps, resolved.sources) {
                            Stepper(value: Binding(
                                get: { resolved.settings.steps },
                                set: { value in update { $0.steps = value } }
                            ), in: CheckpointGenerationSettings.stepRange) {
                                Text("Steps: \(resolved.settings.steps)")
                            }
                        } reset: { update { $0.steps = nil } }
                        field(.guidance, resolved.sources) {
                            Stepper(value: Binding(
                                get: { Double(resolved.settings.guidance) },
                                set: { value in update { $0.guidance = Float(value) } }
                            ), in: 1...20, step: 0.5) {
                                Text("Guidance: \(String(format: "%.1f", resolved.settings.guidance))")
                            }
                        } reset: { update { $0.guidance = nil } }
                        if fields.contains(.sampler) {
                            field(.sampler, resolved.sources) {
                                Picker("Sampler", selection: Binding(
                                    get: { resolved.settings.sampler },
                                    set: { value in update { $0.sampler = value } }
                                )) {
                                    Text(verbatim: "DPM++ 2M Karras").tag(DiffusionSampler.dpmPlusPlus2MKarras)
                                    Text(verbatim: "Euler").tag(DiffusionSampler.euler)
                                }
                            } reset: { update { $0.sampler = nil } }
                        }
                        field(.negativePrompt, resolved.sources) {
                            TextField("Negative prompt", text: Binding(
                                get: { resolved.settings.negativePrompt },
                                set: { value in update { $0.negativePrompt = value } }
                            ), axis: .vertical)
                            .lineLimit(1...4)
                        } reset: { update { $0.negativePrompt = nil } }
                        field(.seed, resolved.sources) {
                            Toggle("Random seed", isOn: Binding(
                                get: { resolved.settings.seed == nil },
                                set: { random in
                                    update {
                                        if random {
                                            $0.randomSeed = true
                                            $0.seed = nil
                                        } else {
                                            $0.randomSeed = nil
                                            $0.seed = UInt32.random(in: 0...999_999)
                                        }
                                    }
                                }
                            ))
                            if let seed = resolved.settings.seed {
                                TextField("Seed", value: Binding(
                                    get: { Int(seed) },
                                    set: { value in update { $0.seed = UInt32(clamping: max(0, value)); $0.randomSeed = nil } }
                                ), format: .number)
                            }
                        } reset: { update { $0.seed = nil; $0.randomSeed = nil } }
                        if fields.contains(.eightBitUNet) {
                            field(.eightBitUNet, resolved.sources) {
                                Toggle("8-bit U-Net", isOn: Binding(
                                    get: { resolved.settings.unetBits() == 8 },
                                    set: { value in update { $0.eightBitUNet = value } }
                                ))
                            } reset: { update { $0.eightBitUNet = nil } }
                        }
                    }
                    if !overrides.isEmpty {
                        Section {
                            Button("Reset All to Model Settings") {
                                conversation.pictureOverrides = nil
                                onChange(conversation)
                            }
                        }
                    }
                    }
                } else {
                    Text("This conversation has no picture model on this device. Choose one under Select Model › Local Models.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(Text("Picture Settings"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    /// One setting with its source line and, when this conversation set it,
    /// a way back to the model's value.
    @ViewBuilder
    private func field<Control: View>(
        _ field: PictureSettingField,
        _ sources: [PictureSettingField: PictureSettingSource],
        @ViewBuilder control: () -> Control,
        reset: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            control()
            HStack {
                switch sources[field] ?? .defaults {
                case .conversation: Text("Set for this conversation")
                case .model: Text("From the model's settings")
                case .defaults: Text("Default for this model")
                }
                Spacer()
                if sources[field] == .conversation {
                    Button("Reset to Model Default", action: reset)
                        .buttonStyle(.borderless)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}
