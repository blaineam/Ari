//
//  ModelImporter.swift
//  Ari
//
//  Bringing a model in from the person's own files.
//
//  Every model Ari runs used to arrive one way — downloaded from inside the
//  app — so a model already sitting in Files, on a USB drive or in a Mac's
//  Downloads folder had no way in. This is that way in, for exactly the two
//  shapes Ari's runtimes can load:
//
//  - a language model as an MLX folder: `config.json`, the tokenizer, and the
//    `.safetensors` weights (what mlx-community publishes), and
//  - an image model as Core ML Stable Diffusion resources: the compiled
//    `.mlmodelc` folders plus `vocab.json` and `merges.txt` (what Apple
//    publishes).
//
//  - an image model as a single-file Stable Diffusion checkpoint
//    (`.safetensors`: SDXL and its Pony/Illustrious/NoobAI descendants, SD 1.x
//    and 2.x), which runs on MLX on a Mac — see CheckpointDiffusion.swift.
//    What the file is gets decided from its header alone, so a LoRA, an
//    inpainting model, a refiner, Flux or SD3 is named and refused in a
//    fraction of a second instead of after a seven-gigabyte copy.
//
//  Everything else is turned away BEFORE anything is copied, with a sentence
//  that says why — a GGUF file, a `.ckpt` pickle, an uncompiled `.mlpackage`.
//  Copying gigabytes and then failing at load time is the experience this
//  exists to prevent.
//

import Foundation
import CheckpointKit
import os

private let importLog = Logger(subsystem: "com.blaineam.Ari", category: "ModelImport")

/// What an import produced.
enum ImportedModelKind: Equatable, Sendable {
    case languageModel
    case imageModel(LocalDiffusionModel.Architecture)
    /// A single-file checkpoint, run with MLX.
    case imageCheckpoint(CheckpointFamily)
}

enum ModelImportError: LocalizedError, Equatable {
    case gguf
    case loneWeights(String)
    case diffusersCheckpoint
    case uncompiledCoreML
    case archive
    case incompleteLanguageModel([String])
    case incompleteImageModel([String])
    case unreadableConfig
    case notAModel
    case alreadyInstalled(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case unreadable(String)
    case cancelled
    case checkpoint(CheckpointRejection)
    case checkpointUnsupported(String)
    case bookmarkFailed(String)

    var errorDescription: String? {
        switch self {
        case .gguf:
            return String(localized: "GGUF files can't be used. Ari runs MLX models: choose a folder with config.json, the tokenizer and .safetensors weights.")
        case .loneWeights(let ext):
            return String(localized: "A .\(ext) file on its own can't be used. For a language model, choose the whole MLX folder (config.json, tokenizer and weights). Stable Diffusion checkpoints work as .safetensors files; .ckpt and .pt files are Python pickles, which Ari doesn't open.")
        case .diffusersCheckpoint:
            return String(localized: "This is a PyTorch Stable Diffusion model. Ari generates pictures with Core ML models only: choose a folder of compiled .mlmodelc resources, or download one in Settings.")
        case .uncompiledCoreML:
            return String(localized: "These are uncompiled Core ML packages (.mlpackage). Choose the folder of compiled resources (.mlmodelc) instead — Apple publishes them in a folder named \"compiled\".")
        case .archive:
            return String(localized: "Unzip the archive first, then choose the folder it contains.")
        case .incompleteLanguageModel(let missing):
            return String(localized: "This language model is incomplete. Missing: \(missing.joined(separator: ", ")).")
        case .incompleteImageModel(let missing):
            return String(localized: "This image model is incomplete. Missing: \(missing.joined(separator: ", ")).")
        case .unreadableConfig:
            return String(localized: "config.json couldn't be read, or doesn't name a model type.")
        case .notAModel:
            return String(localized: "This isn't a model Ari can use. Choose an MLX language model folder, or a folder of Core ML Stable Diffusion resources.")
        case .alreadyInstalled(let name):
            return String(localized: "A model named \"\(name)\" is already installed. Remove it first, or rename the folder.")
        case .notEnoughSpace(let needed, let available):
            let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            return String(localized: "Not enough space: the model needs \(neededText) and \(availableText) is free.")
        case .unreadable(let detail):
            return String(localized: "The model couldn't be read: \(detail)")
        case .cancelled:
            return String(localized: "Import cancelled.")
        case .checkpoint(let rejection):
            return Self.describe(rejection)
        case .checkpointUnsupported(let reason):
            return reason
        case .bookmarkFailed(let detail):
            return String(localized: "Ari couldn't keep a reference to the file (\(detail)). Import a copy instead.")
        }
    }

    static func describe(_ rejection: CheckpointRejection) -> String {
        let supported = String(localized: "Ari runs Stable Diffusion 1.5, 2.x and SDXL checkpoints, including Pony, Illustrious and NoobAI models.")
        switch rejection {
        case .notSafetensors:
            return String(localized: "This file isn't a readable .safetensors file.")
        case .truncated:
            return String(localized: "This checkpoint is incomplete: the file is shorter than its own header says. If it's still downloading, wait for it to finish.")
        case .lora:
            return String(localized: "This is a LoRA, an add-on for a model rather than a model. Ari can't apply LoRAs; import a full checkpoint instead.")
        case .inpainting:
            return String(localized: "This is an inpainting checkpoint. Pictures from a sentence need a regular checkpoint.")
        case .instructPix2Pix:
            return String(localized: "This is an image-editing (InstructPix2Pix) checkpoint, not a text-to-image model.")
        case .sdxlRefiner:
            return String(localized: "This is the SDXL refiner, which only finishes pictures another model started. Import an SDXL base checkpoint or a model built on it.")
        case .flux:
            return String(localized: "This is a \("Flux") model.") + " " + supported
        case .sd3:
            return String(localized: "This is a \("Stable Diffusion 3") model.") + " " + supported
        case .diffusersComponent:
            return String(localized: "This is one part of a diffusers model, not a whole checkpoint. Choose a single-file checkpoint that contains the whole model.")
        case .vaeOnly:
            return String(localized: "This is a VAE on its own, not a whole model.")
        case .textEncoderOnly:
            return String(localized: "This is a text encoder on its own, not a whole model.")
        case .missingComponents(let parts):
            return String(localized: "This checkpoint is missing parts it needs: \(parts.joined(separator: ", ")).")
        case .unrecognised:
            return String(localized: "This .safetensors file isn't a Stable Diffusion checkpoint Ari recognises.") + " " + supported
        }
    }
}

/// The result of looking at a picked item, before anything is copied.
struct ModelImportPlan: Equatable {
    var kind: ImportedModelKind
    /// The folder whose contents are copied. Not always the picked one: a pick
    /// of Apple's whole repository folder resolves to its `compiled` folder.
    var source: URL
    var displayName: String
    var files: [String]
    var totalBytes: Int64
    /// What the header said, for a single-file checkpoint.
    var checkpoint: CheckpointDescription?
}

enum ModelImporter {

    /// Files that are PyTorch weights when they arrive alone.
    static let weightExtensions: Set<String> = ["safetensors", "ckpt", "pt", "pth", "bin"]

    // MARK: Looking

    /// Whether a checkpoint family can run here; nil means yes. Injectable so
    /// tests on a simulator can exercise the import of a checkpoint.
    typealias CheckpointGate = @Sendable (CheckpointFamily) -> String?

    static let defaultCheckpointGate: CheckpointGate = { family in
        CheckpointSupport.unsupportedReason(family)
    }

    /// Decides what a picked file or folder is, without copying anything.
    static func plan(for url: URL, checkpointGate: CheckpointGate = defaultCheckpointGate) throws -> ModelImportPlan {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ModelImportError.unreadable(url.lastPathComponent)
        }
        let ext = url.pathExtension.lowercased()

        if !isDirectory.boolValue {
            if ext == "gguf" { throw ModelImportError.gguf }
            if ext == "safetensors" { return try checkpointPlan(for: url, gate: checkpointGate) }
            if weightExtensions.contains(ext) { throw ModelImportError.loneWeights(ext) }
            if ext == "zip" || ext == "tar" || ext == "gz" || ext == "7z" { throw ModelImportError.archive }
            throw ModelImportError.notAModel
        }
        if ext == "mlpackage" { throw ModelImportError.uncompiledCoreML }

        // A Core ML diffusion set, here or a level or two down (Apple's
        // repositories keep it in `compiled` or `<variant>/compiled`).
        if let folder = diffusionFolder(in: url, depth: 2),
           let architecture = LocalDiffusionResources.architecture(at: folder) {
            let name = folder.lastPathComponent.lowercased() == "compiled"
                ? displayName(near: folder)
                : folder.lastPathComponent
            let (files, bytes) = try inventory(of: folder)
            return ModelImportPlan(
                kind: .imageModel(architecture), source: folder,
                displayName: name, files: files, totalBytes: bytes
            )
        }

        let entries = (try? manager.contentsOfDirectory(atPath: url.path)) ?? []
        let lowered = Set(entries.map { $0.lowercased() })
        let extensions = Set(entries.map { ($0 as NSString).pathExtension.lowercased() })

        if lowered.contains("model_index.json") { throw ModelImportError.diffusersCheckpoint }

        if lowered.contains("config.json") || extensions.contains("safetensors") {
            if extensions.contains("gguf") && !extensions.contains("safetensors") {
                throw ModelImportError.gguf
            }
            let missing = missingLanguageModelPieces(in: url, entries: entries)
            guard missing.isEmpty else { throw ModelImportError.incompleteLanguageModel(missing) }
            guard isReadableConfig(url.appendingPathComponent("config.json")) else {
                throw ModelImportError.unreadableConfig
            }
            let (files, bytes) = try inventory(of: url)
            return ModelImportPlan(
                kind: .languageModel, source: url,
                displayName: url.lastPathComponent, files: files, totalBytes: bytes
            )
        }

        if extensions.contains("gguf") { throw ModelImportError.gguf }
        if extensions.contains("mlpackage") { throw ModelImportError.uncompiledCoreML }
        if entries.contains(where: { $0.hasSuffix(".mlmodelc") }) || lowered.contains("vocab.json") {
            throw ModelImportError.incompleteImageModel(LocalDiffusionResources.missingPieces(at: url))
        }
        if !extensions.isDisjoint(with: ["ckpt", "pt", "pth"]) {
            throw ModelImportError.loneWeights(extensions.intersection(["ckpt", "pt", "pth"]).sorted().first ?? "ckpt")
        }
        throw ModelImportError.notAModel
    }

    /// A single `.safetensors` file: classified from its header, then checked
    /// against what this device can run.
    static func checkpointPlan(for url: URL, gate: CheckpointGate) throws -> ModelImportPlan {
        let description: CheckpointDescription
        do {
            description = try CheckpointInspector.inspect(fileAt: url)
        } catch let rejection as CheckpointRejection {
            throw ModelImportError.checkpoint(rejection)
        }
        if let reason = gate(description.family) {
            throw ModelImportError.checkpointUnsupported(reason)
        }
        return ModelImportPlan(
            kind: .imageCheckpoint(description.family),
            source: url.deletingLastPathComponent(),
            displayName: url.deletingPathExtension().lastPathComponent,
            files: [url.lastPathComponent],
            totalBytes: description.fileSize,
            checkpoint: description
        )
    }

    /// What an MLX folder is missing: the config, a tokenizer, any weights, and
    /// every shard the index names.
    static func missingLanguageModelPieces(in folder: URL, entries: [String]) -> [String] {
        var missing: [String] = []
        let names = Set(entries)
        if !names.contains("config.json") { missing.append("config.json") }
        if !(names.contains("tokenizer.json") || names.contains("tokenizer.model")
             || names.contains("tokenizer_config.json")) {
            missing.append("tokenizer.json")
        }
        if !entries.contains(where: { $0.hasSuffix(".safetensors") }) {
            missing.append(".safetensors")
        }
        let index = folder.appendingPathComponent("model.safetensors.index.json")
        if let data = try? Data(contentsOf: index),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let map = json["weight_map"] as? [String: String] {
            for shard in Set(map.values).sorted() where !names.contains(shard) {
                missing.append(shard)
            }
        }
        return missing
    }

    static func isReadableConfig(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["model_type"] as? String, !type.isEmpty
        else { return false }
        return true
    }

    private static func diffusionFolder(in url: URL, depth: Int) -> URL? {
        if LocalDiffusionResources.architecture(at: url) != nil { return url }
        guard depth > 0,
              let children = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
              ) else { return nil }
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where child.pathExtension.isEmpty
            && (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            if let found = diffusionFolder(in: child, depth: depth - 1) { return found }
        }
        return nil
    }

    /// For `.../coreml-stable-diffusion-xl-base/compiled`, the repository name.
    private static func displayName(near compiled: URL) -> String {
        var candidate = compiled.deletingLastPathComponent()
        let variants: Set<String> = ["original", "split_einsum", "split_einsum_v2"]
        if variants.contains(candidate.lastPathComponent.lowercased()) {
            candidate = candidate.deletingLastPathComponent()
        }
        return candidate.lastPathComponent
    }

    /// Every regular file under the folder, relative, with the total size.
    /// Hidden files and Hugging Face's `.cache` are left behind.
    static func inventory(of folder: URL) throws -> ([String], Int64) {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: [.skipsHiddenFiles]
        ) else { throw ModelImportError.unreadable(folder.lastPathComponent) }
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
        var files: [String] = []
        var total: Int64 = 0
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let path = item.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(base + "/") else { continue }
            files.append(String(path.dropFirst(base.count + 1)))
            total += Int64(values?.fileSize ?? 0)
        }
        return (files.sorted(), total)
    }

    // MARK: Where things go

    static func destination(for plan: ModelImportPlan) -> URL {
        switch plan.kind {
        case .languageModel:
            return MLXModelDownloader.modelsDirectory
                .appendingPathComponent(sanitized(plan.displayName), isDirectory: true)
        case .imageModel, .imageCheckpoint:
            return LocalDiffusion.directory
                .appendingPathComponent("imported-" + sanitized(plan.displayName).lowercased(), isDirectory: true)
        }
    }

    static func sanitized(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return cleaned.isEmpty ? "model" : cleaned
    }

    // MARK: Importing

    /// Validates, then copies the model into Ari's own storage.
    ///
    /// `url` is whatever the document picker returned. Its security scope is
    /// opened here and held for the whole copy — folders picked on iOS are
    /// only readable while it is open, and that includes every file inside.
    ///
    /// `mode` applies to single-file checkpoints only: `.reference` keeps a
    /// bookmark to the file where it is instead of copying its gigabytes.
    static func importModel(
        from url: URL,
        mode: CheckpointImportMode = .copy,
        checkpointGate: @escaping CheckpointGate = defaultCheckpointGate,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (plan: ModelImportPlan, location: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        return try await Task.detached(priority: .userInitiated) {
            let plan = try ModelImporter.coordinatedPlan(for: url, checkpointGate: checkpointGate)
            let destination = ModelImporter.destination(for: plan)
            let manager = FileManager.default
            if manager.fileExists(atPath: destination.path) {
                throw ModelImportError.alreadyInstalled(destination.lastPathComponent)
            }
            // Free tier: at most three on-device models installed at once. Refuses only a NEW import.
            try await AriSuite.shared.authorizeModelInstall(named: destination.lastPathComponent)
            let parent = destination.deletingLastPathComponent()
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)

            if let description = plan.checkpoint, mode == .compactCopy {
                return try ModelImporter.importCompactCopy(plan, description, from: url, parent: parent, destination: destination, progress: progress)
            }

            if let description = plan.checkpoint, mode == .reference {
                let bookmark: Data
                do {
                    bookmark = try CheckpointFiles.bookmark(for: url)
                } catch {
                    throw ModelImportError.bookmarkFailed(error.localizedDescription)
                }
                let staging = parent.appendingPathComponent(".importing-\(UUID().uuidString)", isDirectory: true)
                try manager.createDirectory(at: staging, withIntermediateDirectories: true)
                do {
                    try ModelImporter.writeCheckpointManifest(plan, description, bookmark: bookmark, to: staging)
                    try manager.moveItem(at: staging, to: destination)
                } catch {
                    try? manager.removeItem(at: staging)
                    throw error
                }
                progress(1)
                importLog.notice("Referenced \(plan.displayName, privacy: .public) in place")
                return (plan, destination)
            }

            if let available = ModelImporter.availableCapacity(at: parent), available < plan.totalBytes + 200_000_000 {
                throw ModelImportError.notEnoughSpace(needed: plan.totalBytes, available: available)
            }

            // Copied into a staging folder beside the destination, then moved
            // into place in one rename — so an interrupted import never leaves
            // something that looks like a model and isn't one.
            let staging = parent.appendingPathComponent(".importing-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            do {
                try ModelImporter.copy(plan, to: staging, progress: progress)
                switch plan.kind {
                case .languageModel:
                    // The same marker a finished download writes, so the
                    // model lists as complete rather than partial.
                    try Data().write(to: staging.appendingPathComponent(MLXModelDownloader.completeMarkerFilename))
                case .imageCheckpoint:
                    guard let description = plan.checkpoint else { throw ModelImportError.notAModel }
                    // Read the copy's header back: a copy cut short by a full
                    // disk or a vanished network volume fails here, not at the
                    // first picture.
                    let copied = staging.appendingPathComponent(plan.files[0])
                    do {
                        _ = try CheckpointInspector.inspect(fileAt: copied)
                    } catch let rejection as CheckpointRejection {
                        throw ModelImportError.checkpoint(rejection)
                    }
                    try ModelImporter.writeCheckpointManifest(plan, description, bookmark: nil, to: staging)
                case .imageModel(let architecture):
                    let manifest = LocalDiffusion.ImportedManifest(
                        displayName: plan.displayName, architecture: architecture, importedAt: Date()
                    )
                    try JSONEncoder().encode(manifest)
                        .write(to: staging.appendingPathComponent(LocalDiffusion.manifestName))
                    guard LocalDiffusionResources.architecture(at: staging) == architecture else {
                        throw ModelImportError.incompleteImageModel(
                            LocalDiffusionResources.missingPieces(at: staging)
                        )
                    }
                }
                try manager.moveItem(at: staging, to: destination)
            } catch {
                try? manager.removeItem(at: staging)
                if error is CancellationError { throw ModelImportError.cancelled }
                throw error
            }
            importLog.notice("Imported \(plan.displayName, privacy: .public) (\(plan.totalBytes) bytes)")
            return (plan, destination)
        }.value
    }

    /// iPhone and iPad: read the checkpoint once and keep only the compact
    /// copy (U-Net at 4 bits). The original stays where it was.
    static func importCompactCopy(
        _ plan: ModelImportPlan, _ description: CheckpointDescription, from url: URL,
        parent: URL, destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) throws -> (plan: ModelImportPlan, location: URL) {
        #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        let estimate = CompactCacheInfo.estimatedBytes(
            parameterCount: description.parameterCount, family: description.family, bits: CheckpointCompactor.bits
        )
        if let available = availableCapacity(at: parent), available < estimate + 300_000_000 {
            throw ModelImportError.notEnoughSpace(needed: estimate, available: available)
        }
        let manager = FileManager.default
        let staging = parent.appendingPathComponent(".importing-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            progress(0)
            let cache = staging.appendingPathComponent(CheckpointCompactor.fileName)
            var coordinationError: NSError?
            var writeError: Error?
            // Coordinated, so a file still in iCloud Drive is downloaded first.
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                do {
                    try CheckpointCompactor.write(from: readable, description: description, to: cache, progress: progress)
                } catch {
                    writeError = error
                }
            }
            if let coordinationError { throw ModelImportError.unreadable(coordinationError.localizedDescription) }
            if let writeError { throw writeError }
            try Task.checkCancellation()
            guard CompactCacheInfo.read(fileAt: cache) != nil else {
                throw ModelImportError.unreadable(CheckpointCompactor.fileName)
            }
            let info = CheckpointInfo(
                family: description.family, prediction: description.prediction,
                fileName: "", bookmark: nil,
                fileSize: Int64((try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0),
                parameterCount: description.parameterCount,
                originalPath: nil,
                compactCache: CheckpointCompactor.fileName,
                compactBits: CheckpointCompactor.bits
            )
            let manifest = LocalDiffusion.ImportedManifest(
                displayName: plan.displayName,
                architecture: description.family == .sdxl ? .stableDiffusionXL : .stableDiffusion,
                importedAt: Date(),
                checkpoint: info
            )
            try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent(LocalDiffusion.manifestName))
            try manager.moveItem(at: staging, to: destination)
        } catch {
            try? manager.removeItem(at: staging)
            if error is CancellationError { throw ModelImportError.cancelled }
            throw error
        }
        progress(1)
        importLog.notice("Made an on-device copy of \(plan.displayName, privacy: .public)")
        return (plan, destination)
        #else
        throw ModelImportError.checkpointUnsupported(CheckpointSupport.unsupportedReason(description.family) ?? "")
        #endif
    }

    static func writeCheckpointManifest(
        _ plan: ModelImportPlan, _ description: CheckpointDescription, bookmark: Data?, to folder: URL
    ) throws {
        let info = CheckpointInfo(
            family: description.family,
            prediction: description.prediction,
            fileName: plan.files.first ?? "",
            bookmark: bookmark,
            fileSize: description.fileSize,
            parameterCount: description.parameterCount,
            originalPath: bookmark == nil ? nil : plan.source.appendingPathComponent(plan.files.first ?? "").path
        )
        let manifest = LocalDiffusion.ImportedManifest(
            displayName: plan.displayName,
            architecture: description.family == .sdxl ? .stableDiffusionXL : .stableDiffusion,
            importedAt: Date(),
            checkpoint: info
        )
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(LocalDiffusion.manifestName))
    }

    /// Plans inside a file coordinator's read, which is what makes a folder
    /// that lives in iCloud Drive or another provider present its contents.
    private static func coordinatedPlan(for url: URL, checkpointGate: @escaping CheckpointGate) throws -> ModelImportPlan {
        var result: Result<ModelImportPlan, Error> = .failure(ModelImportError.unreadable(url.lastPathComponent))
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { _ in
            result = Result { try ModelImporter.plan(for: url, checkpointGate: checkpointGate) }
        }
        if let coordinationError { throw ModelImportError.unreadable(coordinationError.localizedDescription) }
        return try result.get()
    }

    static func availableCapacity(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Copies in 8 MB chunks, reporting progress by bytes rather than by file —
    /// one weight file is most of a model, and a per-file bar would sit still
    /// for minutes and then jump.
    static func copy(
        _ plan: ModelImportPlan,
        to staging: URL,
        progress: @Sendable (Double) -> Void
    ) throws {
        let manager = FileManager.default
        let total = max(plan.totalBytes, 1)
        var done: Int64 = 0
        var lastReported = -1.0
        progress(0)
        for relative in plan.files {
            try Task.checkCancellation()
            let source = plan.source.appendingPathComponent(relative)
            let target = staging.appendingPathComponent(relative)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

            var readError: Error?
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                do {
                    guard manager.createFile(atPath: target.path, contents: nil) else {
                        throw ModelImportError.unreadable(relative)
                    }
                    let input = try FileHandle(forReadingFrom: readable)
                    defer { try? input.close() }
                    let output = try FileHandle(forWritingTo: target)
                    defer { try? output.close() }
                    while true {
                        try Task.checkCancellation()
                        let chunk = try autoreleasepool { try input.read(upToCount: 8 << 20) } ?? Data()
                        if chunk.isEmpty { break }
                        try output.write(contentsOf: chunk)
                        done += Int64(chunk.count)
                        let fraction = min(1, Double(done) / Double(total))
                        if fraction - lastReported >= 0.005 {
                            lastReported = fraction
                            progress(fraction)
                        }
                    }
                } catch {
                    readError = error
                }
            }
            if let coordinationError { throw ModelImportError.unreadable(coordinationError.localizedDescription) }
            if let readError {
                if readError is CancellationError { throw readError }
                if readError is ModelImportError { throw readError }
                throw ModelImportError.unreadable("\(relative): \(readError.localizedDescription)")
            }
        }
        progress(1)
    }
}
