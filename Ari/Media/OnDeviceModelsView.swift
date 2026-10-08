//
//  OnDeviceModelsView.swift
//  Ari
//
//  The settings for pictures made on this device, and the "Import Model…"
//  control shared with the language model list.
//

import SwiftUI
import UniformTypeIdentifiers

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

        importingName = url.lastPathComponent
        progress = 0
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progress = fraction }
        }
        task = Task { [weak self] in
            do {
                let result = try await ModelImporter.importModel(from: url, progress: report)
                self?.finished(result.plan, at: result.location)
            } catch {
                self?.lastError = error.localizedDescription
            }
            self?.importingName = nil
            self?.progress = nil
            self?.task = nil
        }
    }

    func cancel() { task?.cancel() }

    private func finished(_ plan: ModelImportPlan, at location: URL) {
        switch plan.kind {
        case .languageModel:
            NotificationCenter.default.post(
                name: .mlxModelDownloadFinished, object: location.lastPathComponent
            )
            lastResult = String(localized: "Imported \(plan.displayName). It's in the list of downloaded models.")
        case .imageModel:
            LocalDiffusion.shared.didImport()
            lastResult = String(localized: "Imported \(plan.displayName). It's under On-Device Pictures.")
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
            Text("Choose a model folder: an MLX language model (config.json, tokenizer and .safetensors weights), or Core ML Stable Diffusion resources (.mlmodelc folders with vocab.json and merges.txt).")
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
            ModelImportControl()
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("On-Device Pictures")
        } footer: {
            Text("Pictures from a sentence, made on this device with Core ML — nothing leaves it. Ari uses them when you ask for a picture while Apple Intelligence or a downloaded model is selected. Stable Diffusion checkpoints in .safetensors or .ckpt can't be used; import a Core ML conversion instead.")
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
                } else if installed {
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
