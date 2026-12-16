//
//  CheckpointDiffusion.swift
//  Ari
//
//  Pictures from a single-file Stable Diffusion checkpoint — the
//  `.safetensors` file community models are shared as — run with MLX.
//
//  Core ML needs every model converted ahead of time by Apple's Python tools,
//  which an app cannot run. MLX can load the checkpoint's tensors as they are:
//  CheckpointKit reads the header and renames the tensors, MLXDiffusionKit
//  holds the networks (adapted from ml-explore's MIT-licensed Swift port).
//
//  Where it runs, honestly: an SDXL checkpoint is about 6.5 GB of float16
//  weights, and generating a 1024-pixel picture with guidance needs roughly
//  three more for activations. A Mac with 16 GB manages (with the U-Net
//  quantized to 8 bits below 24 GB); no iPhone does, and iOS also stops GPU
//  work the moment an app leaves the screen. So checkpoints are a Mac
//  feature; on iPhone and iPad the importer says so and points at the
//  compressed Core ML downloads, which exist for exactly that.
//

import Foundation
import CoreGraphics
import CheckpointKit
import os
#if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
import MLXDiffusionKit
import MLX
#endif

private let checkpointLog = Logger(subsystem: "com.blaineam.Ari", category: "CheckpointDiffusion")

/// What an imported checkpoint's manifest records.
struct CheckpointInfo: Codable, Hashable, Sendable {
    var family: CheckpointFamily
    var prediction: CheckpointPrediction
    /// The file inside the model's folder, when it was copied in.
    var fileName: String
    /// A security-scoped bookmark to the original, when it is used in place
    /// instead of copied.
    var bookmark: Data?
    var fileSize: Int64
    var parameterCount: Int
    /// Where the original was when it was imported or last located, for
    /// showing — the bookmark, not this, is what finds it.
    var originalPath: String?
    /// The on-device copy (a compact cache with a quantized U-Net) inside
    /// the model's folder, for iPhone and iPad; nil for a full checkpoint.
    var compactCache: String?
    var compactBits: Int?

    var isReferenced: Bool { bookmark != nil }
    var isCompact: Bool { compactCache != nil }
}

/// The two ways a checkpoint can come in.
enum CheckpointImportMode: Sendable, Equatable {
    /// Copied into Ari's storage.
    case copy
    /// Left where it is; Ari keeps a bookmark. Saves the gigabytes, but the
    /// model disappears if the file is moved or deleted.
    case reference
    /// Read once and stored as a compact on-device copy (U-Net at 4 bits),
    /// which is what an iPhone or iPad runs. The original isn't kept.
    case compactCopy
}

enum CheckpointSupport {

    /// Whether this build can run MLX at all (not the Simulator, not the
    /// screenshot build).
    static var hasRuntime: Bool {
        #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        return CheckpointPipeline.isSupported
        #else
        return false
        #endif
    }

    /// The Mac runs the checkpoint itself, at full precision or 8 bits.
    static var runsOriginals: Bool {
        #if os(macOS)
        return hasRuntime
        #else
        return false
        #endif
    }

    /// iPhone and iPad run a compact on-device copy, and only with the memory
    /// for it: a 4-bit XL copy peaks at about 7 GB for a 768-pixel picture.
    static let compactMinimumGigabytes: Double = 12

    static func makesCompactCopies(memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes) -> Bool {
        #if os(iOS)
        return hasRuntime && memoryGigabytes + 0.5 >= compactMinimumGigabytes
        #else
        return false
        #endif
    }

    /// Whether Import Model… takes checkpoints here, in one form or another.
    static var isAvailable: Bool { runsOriginals || makesCompactCopies() }

    /// Why a checkpoint of this family can't be used here, or nil when it
    /// can. `compact` asks about an on-device copy rather than the original.
    static func unsupportedReason(
        _ family: CheckpointFamily,
        compact: Bool = false,
        memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes,
        platformIsMac: Bool = isMac,
        hasRuntime: Bool = hasRuntime
    ) -> String? {
        guard hasRuntime else {
            return String(localized: "Stable Diffusion checkpoints can't run on this device. Download one of the models under On-Device Pictures instead.")
        }
        if platformIsMac {
            let needed = compact ? 8 : minimumMemoryGigabytes(family)
            guard memoryGigabytes + 0.25 < needed else { return nil }
            return String(localized: "Needs \(Int(needed)) GB of memory; this device has \(Int(memoryGigabytes.rounded())) GB.")
        }
        guard memoryGigabytes + 0.5 >= compactMinimumGigabytes else {
            return String(localized: "Stable Diffusion checkpoints need a device with at least \(Int(compactMinimumGigabytes)) GB of memory; this one has \(Int(memoryGigabytes.rounded())) GB. Browse Models under On-Device Pictures has models made for this device — or pick a model on your Mac under “Use for pictures” and your Mac makes the picture.")
        }
        return nil
    }

    static var isMac: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    static func minimumMemoryGigabytes(_ family: CheckpointFamily) -> Double {
        family == .sdxl ? 16 : 8
    }

    /// Below this much memory the U-Net is quantized to 8 bits on load,
    /// which halves its 5 GB and leaves room for the activations.
    static let quantizeBelowGigabytes: Double = 24

    static func unetBits(memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes) -> Int? {
        memoryGigabytes < quantizeBelowGigabytes ? 8 : nil
    }

    /// Memory one generation needs on top of what is already in use:
    /// weights (float16, VAE in float32) and the activations of a picture
    /// at `size` pixels with guidance.
    static func requiredBytes(_ info: CheckpointInfo, size: Int, unetBits: Int?, compactBytes: Int64? = nil) -> Int64 {
        var weights = Int64(info.parameterCount) * 2
        if let compactBytes {
            weights = compactBytes
        } else if let unetBits, info.family == .sdxl {
            // The U-Net is about three quarters of an XL checkpoint.
            weights -= Int64(Double(weights) * 0.74 * (1 - Double(unetBits) / 16))
        }
        // Measured on XL with guidance: about 5 GB of activations and decode
        // at 1024 pixels on top of the weights, 3.5 GB at 768.
        let pixels = Double(size * size) / Double(1024 * 1024)
        if compactBytes != nil {
            // The phone's way (CheckpointMemoryPolicy.constrained): one
            // network at a time, MLX's cache held small, a tiled decode.
            // Measured on a 4-bit XL copy: the footprint peaks 0.5 GB above
            // the weights at 512 and 768 pixels, while loading.
            return weights + Int64((0.75 + pixels) * 1_073_741_824)
        }
        let activations = Int64((info.family == .sdxl ? 5.5 : 2.0) * pixels * 1_073_741_824)
        return weights + activations
    }

    /// How a checkpoint picture is made here, as far as memory goes.
    struct MemoryPlan: Equatable {
        /// Text encoders out before denoising, U-Net out before the decode,
        /// MLX's cache held small and a limit from os_proc_available_memory.
        var oneNetworkAtATime: Bool
        /// The VAE decodes in tiles.
        var tiledDecode: Bool
    }

    /// Phones and iPads hold one network at a time and decode in tiles: the
    /// whole-picture decode with everything still loaded took Ari's
    /// footprint from 4.3 to 9.2 GB at 512 pixels (12.9 GB at 768) — the
    /// iPhone ended the app at "Finishing the picture…". Macs below 24 GB
    /// decode in tiles too; the whole-picture decode needs 4.8 GB at 1024.
    static func memoryPlan(platformIsMac: Bool = isMac, memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes) -> MemoryPlan {
        if !platformIsMac { return MemoryPlan(oneNetworkAtATime: true, tiledDecode: true) }
        return MemoryPlan(oneNetworkAtATime: false, tiledDecode: memoryGigabytes < quantizeBelowGigabytes)
    }

    /// The process's physical footprint — what iOS's memory limit counts.
    static func footprintBytes() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// The footprint's high-water mark for the life of the process.
    static func peakFootprintBytes() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.ledger_phys_footprint_peak) : 0
    }

    /// One line for the memory log at a stage of a checkpoint picture.
    static func memoryLine(_ stage: String, mlxActive: Int, mlxCache: Int) -> String {
        func mb(_ bytes: Int64) -> String { "\(bytes >> 20) MB" }
        var line = "[Pictures] memory at \(stage): footprint \(mb(footprintBytes())), peak \(mb(peakFootprintBytes())), MLX active \(mb(Int64(mlxActive))), cache \(mb(Int64(mlxCache)))"
        #if os(iOS)
        line += ", available \(mb(Int64(os_proc_available_memory())))"
        #endif
        return line
    }

    /// Memory the system could hand over now without paging: free, inactive,
    /// speculative and purgeable pages.
    static func availableBytes() -> Int64 {
        #if os(macOS)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return Int64(ProcessInfo.processInfo.physicalMemory) }
        let page = Int64(vm_kernel_page_size)
        let pages = Int64(stats.free_count) + Int64(stats.inactive_count)
            + Int64(stats.speculative_count) + Int64(stats.purgeable_count)
        return pages * page
        #else
        return Int64(os_proc_available_memory())
        #endif
    }
}

// MARK: - Picture settings precedence

/// What a conversation changes about its pictures. Every field nil means
/// "use the model's setting".
struct PictureOverrides: Codable, Hashable, Sendable {
    var size: Int?
    var steps: Int?
    var guidance: Float?
    var sampler: DiffusionSampler?
    var negativePrompt: String?
    /// Set to fix the seed for this conversation; `randomSeed` true forces a
    /// new seed each time even when the model fixes one.
    var seed: UInt32?
    var randomSeed: Bool?
    var eightBitUNet: Bool?

    var isEmpty: Bool { self == PictureOverrides() }
}

enum PictureSettingField: String, CaseIterable, Sendable {
    case size, steps, guidance, sampler, negativePrompt, seed, eightBitUNet
}

/// Where an effective picture setting came from.
enum PictureSettingSource: Equatable, Sendable {
    case conversation
    case model
    case defaults
}

/// conversation overrides › the model's own settings › the architecture's
/// defaults. The model's settings are stored whole, so a field counts as
/// the model's only where it differs from the default.
enum PictureSettingsResolution {

    static func resolve(
        defaults: CheckpointGenerationSettings,
        model: CheckpointGenerationSettings,
        conversation: PictureOverrides?
    ) -> (settings: CheckpointGenerationSettings, sources: [PictureSettingField: PictureSettingSource]) {
        var result = model
        var sources: [PictureSettingField: PictureSettingSource] = [:]
        func base(_ field: PictureSettingField, _ differs: Bool) {
            sources[field] = differs ? .model : .defaults
        }
        base(.size, model.size != defaults.size)
        base(.steps, model.steps != defaults.steps)
        base(.guidance, model.guidance != defaults.guidance)
        base(.sampler, model.sampler != defaults.sampler)
        base(.negativePrompt, model.negativePrompt != defaults.negativePrompt)
        base(.seed, model.seed != defaults.seed)
        base(.eightBitUNet, model.eightBitUNet != defaults.eightBitUNet)

        guard let conversation else { return (result, sources) }
        if let size = conversation.size, CheckpointGenerationSettings.sizes.contains(size) {
            result.size = size; sources[.size] = .conversation
        }
        if let steps = conversation.steps, CheckpointGenerationSettings.stepRange.contains(steps) {
            result.steps = steps; sources[.steps] = .conversation
        }
        if let guidance = conversation.guidance, CheckpointGenerationSettings.guidanceRange.contains(guidance) {
            result.guidance = guidance; sources[.guidance] = .conversation
        }
        if let sampler = conversation.sampler { result.sampler = sampler; sources[.sampler] = .conversation }
        if let negative = conversation.negativePrompt { result.negativePrompt = negative; sources[.negativePrompt] = .conversation }
        if conversation.randomSeed == true {
            result.seed = nil; sources[.seed] = .conversation
        } else if let seed = conversation.seed {
            result.seed = seed; sources[.seed] = .conversation
        }
        if let eightBit = conversation.eightBitUNet { result.eightBitUNet = eightBit; sources[.eightBitUNet] = .conversation }
        return (result, sources)
    }

    /// Core ML models make pictures at their converted size with one
    /// scheduler, so only steps, guidance, negative prompt and seed apply.
    static func coreMLDefaults(_ model: LocalDiffusionModel) -> CheckpointGenerationSettings {
        CheckpointGenerationSettings(
            steps: 20, guidance: 7.5, size: model.nativeSize, sampler: .dpmPlusPlus2MKarras,
            negativePrompt: "", eightBitUNet: nil, seed: nil
        )
    }

    static func fields(for model: LocalDiffusionModel) -> [PictureSettingField] {
        guard let checkpoint = model.checkpoint else { return [.steps, .guidance, .negativePrompt, .seed] }
        var fields: [PictureSettingField] = [.size, .steps, .guidance, .sampler, .negativePrompt, .seed]
        if CheckpointSupport.runsOriginals, !checkpoint.isCompact, checkpoint.family == .sdxl { fields.append(.eightBitUNet) }
        return fields
    }

    /// The model's own defaults, ignoring everything saved or set per conversation. What the free tier gets:
    /// customising picture settings is part of Ari Pro.
    static func defaultSettings(for model: LocalDiffusionModel) -> CheckpointGenerationSettings {
        if let checkpoint = model.checkpoint { return CheckpointGenerationSettings.defaults(for: checkpoint) }
        return coreMLDefaults(model)
    }

    /// The effective settings for a model in a conversation.
    static func effective(for model: LocalDiffusionModel, conversation: PictureOverrides?) -> (settings: CheckpointGenerationSettings, sources: [PictureSettingField: PictureSettingSource]) {
        if let checkpoint = model.checkpoint {
            return resolve(
                defaults: CheckpointGenerationSettings.defaults(for: checkpoint),
                model: CheckpointGenerationSettings.load(modelID: model.id, info: checkpoint),
                conversation: conversation
            )
        }
        let defaults = coreMLDefaults(model)
        var overrides = conversation
        overrides?.size = nil
        overrides?.sampler = nil
        overrides?.eightBitUNet = nil
        return resolve(defaults: defaults, model: defaults, conversation: overrides)
    }
}

/// How one checkpoint makes its pictures. Kept per model — an SDXL merge, a
/// v-prediction NoobAI model and an SD 1.5 model want different numbers —
/// as JSON in UserDefaults under `CheckpointSettings.<model id>`.
struct CheckpointGenerationSettings: Codable, Equatable {
    var steps: Int
    var guidance: Float
    var size: Int
    var sampler: DiffusionSampler
    var negativePrompt: String
    /// Hold the U-Net at 8 bits. Nil means automatic: on below 24 GB.
    var eightBitUNet: Bool?
    /// A fixed seed, or nil for a new random one each picture.
    var seed: UInt32? = nil

    static let sizes = [512, 768, 1024, 1152]
    static let stepRange = 5...80
    static let guidanceRange: ClosedRange<Float> = 1...20

    /// What the model family (and its prediction type) was trained for.
    static func defaults(for info: CheckpointInfo) -> CheckpointGenerationSettings {
        var settings = architectureDefaults(for: info)
        if info.isCompact {
            // On a phone: smaller and fewer, for memory and for the wait.
            settings.size = min(settings.size, info.family == .sdxl ? 768 : 512)
            settings.steps = min(settings.steps, 20)
        }
        return settings
    }

    private static func architectureDefaults(for info: CheckpointInfo) -> CheckpointGenerationSettings {
        switch (info.family, info.prediction) {
        case (.sdxl, .epsilon):
            return .init(steps: 25, guidance: 6, size: 1024, sampler: .dpmPlusPlus2MKarras, negativePrompt: "", eightBitUNet: nil)
        case (.sdxl, .velocity):
            // v-prediction XL fine-tunes (NoobAI V-Pred) are published with
            // Euler and a lower guidance.
            return .init(steps: 28, guidance: 5, size: 1024, sampler: .euler, negativePrompt: "", eightBitUNet: nil)
        case (.sd15, _):
            return .init(steps: 25, guidance: 7.5, size: 512, sampler: .dpmPlusPlus2MKarras, negativePrompt: "", eightBitUNet: nil)
        case (.sd2, .epsilon):
            return .init(steps: 25, guidance: 7.5, size: 512, sampler: .dpmPlusPlus2MKarras, negativePrompt: "", eightBitUNet: nil)
        case (.sd2, .velocity):
            return .init(steps: 25, guidance: 7.5, size: 768, sampler: .dpmPlusPlus2MKarras, negativePrompt: "", eightBitUNet: nil)
        }
    }

    static func key(for modelID: String) -> String { "CheckpointSettings." + modelID }

    static func load(modelID: String, info: CheckpointInfo, defaults: UserDefaults = .standard) -> CheckpointGenerationSettings {
        let fallback = Self.defaults(for: info)
        guard let data = defaults.data(forKey: key(for: modelID)),
              var stored = try? JSONDecoder().decode(CheckpointGenerationSettings.self, from: data)
        else { return fallback }
        if !stepRange.contains(stored.steps) { stored.steps = fallback.steps }
        if !guidanceRange.contains(stored.guidance) { stored.guidance = fallback.guidance }
        if !sizes.contains(stored.size) { stored.size = fallback.size }
        return stored
    }

    func save(modelID: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key(for: modelID))
        }
    }

    static func reset(modelID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: modelID))
    }

    /// The U-Net precision to load with on this machine.
    func unetBits(memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes) -> Int? {
        if let eightBitUNet { return eightBitUNet ? 8 : nil }
        return CheckpointSupport.unetBits(memoryGigabytes: memoryGigabytes)
    }
}

enum CheckpointFiles {

    #if os(macOS)
    static let resolutionOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
    #else
    static let resolutionOptions: URL.BookmarkResolutionOptions = [.withoutUI]
    #endif

    /// The checkpoint a model folder stands for, with whether a security
    /// scope must be opened to read it. Nil when the file can't be reached —
    /// moved, deleted, on a volume that isn't mounted, or its bookmark no
    /// longer resolves. A stale bookmark that still resolves is renewed.
    static func resolve(_ info: CheckpointInfo, in folder: URL) -> (url: URL, scoped: Bool)? {
        if let cache = info.compactCache {
            let url = folder.appendingPathComponent(cache)
            return FileManager.default.fileExists(atPath: url.path) ? (url, false) : nil
        }
        if let bookmark = info.bookmark {
            var stale = false
            let url: URL
            do {
                url = try URL(resolvingBookmarkData: bookmark, options: resolutionOptions, relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch {
                checkpointLog.error("Bookmark for \(folder.lastPathComponent, privacy: .public) did not resolve: \(error.localizedDescription, privacy: .public)")
                return nil
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                checkpointLog.error("Checkpoint for \(folder.lastPathComponent, privacy: .public) resolved but isn't readable (scoped \(scoped))")
                return nil
            }
            if stale, let renewed = try? Self.bookmark(for: url) {
                var updated = info
                updated.bookmark = renewed
                updated.originalPath = url.path
                try? writeInfo(updated, in: folder)
            }
            return (url, true)
        }
        let url = folder.appendingPathComponent(info.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? (url, false) : nil
    }

    static func bookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    /// Rewrites the checkpoint part of a model folder's manifest.
    static func writeInfo(_ info: CheckpointInfo, in folder: URL) throws {
        let url = folder.appendingPathComponent(LocalDiffusion.manifestName)
        var manifest = try JSONDecoder().decode(LocalDiffusion.ImportedManifest.self, from: Data(contentsOf: url))
        manifest.checkpoint = info
        try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
    }

    /// Points a referenced model at a file the person found again. The file
    /// must be the same kind of model; it is read from its header only.
    /// `url` must already be readable (its security scope open).
    static func relocate(_ info: CheckpointInfo, in folder: URL, to url: URL) throws -> CheckpointInfo {
        let description: CheckpointDescription
        do {
            description = try CheckpointInspector.inspect(fileAt: url)
        } catch let rejection as CheckpointRejection {
            throw ModelImportError.checkpoint(rejection)
        }
        guard description.family == info.family else {
            throw CheckpointGenerationError.differentModel
        }
        var updated = info
        updated.bookmark = try bookmark(for: url)
        updated.originalPath = url.path
        updated.fileSize = description.fileSize
        updated.parameterCount = description.parameterCount
        updated.prediction = description.prediction
        try writeInfo(updated, in: folder)
        return updated
    }
}

enum CheckpointGenerationError: LocalizedError {
    case fileMissing(String)
    case notEnoughMemory(needed: Int64, available: Int64)
    case differentModel

    var errorDescription: String? {
        switch self {
        case .fileMissing(let name):
            return String(localized: "The checkpoint file for \(name) has been moved or deleted. Remove the model and import it again.")
        case .differentModel:
            return String(localized: "That file is a different kind of model. Choose the same checkpoint, or import it as a new model.")
        case .notEnoughMemory(let needed, let available):
            let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .memory)
            let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .memory)
            return String(localized: "Not enough free memory for this model right now: it needs about \(neededText) and \(availableText) is free. Quit other apps, or choose a smaller picture size, and try again.")
        }
    }
}

#if DEBUG
extension LocalDiffusion {

    /// A safetensors file with the key names and shapes the classifier reads
    /// for an SDXL checkpoint, and nothing else — a few hundred bytes. For
    /// tests and the UI-test scene; never a model anyone could run.
    nonisolated static func syntheticSDXLCheckpoint() -> Data {
        SafetensorsHeader.encode([
            ("model.diffusion_model.input_blocks.0.0.weight", "F16", [2, 4, 1, 1]),
            ("model.diffusion_model.label_emb.0.0.weight", "F16", [2, 2816]),
            ("conditioner.embedders.0.transformer.text_model.embeddings.token_embedding.weight", "F16", [3, 2]),
            ("conditioner.embedders.1.model.token_embedding.weight", "F16", [3, 2]),
            ("first_stage_model.decoder.conv_in.weight", "F16", [2, 4, 1, 1]),
        ])
    }

    /// The "picture-models" UI-test scene: imports one synthetic checkpoint
    /// by copy and one by reference, the way Import Model… does, skipping
    /// only the platform gate so the rows exist on a simulator too.
    static func seedUITestCheckpoints() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ari-uitest-checkpoints", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, mode) in [("UITest Copied XL", CheckpointImportMode.copy), ("UITest Referenced XL", .reference)] {
            let url = folder.appendingPathComponent(name + ".safetensors")
            try? syntheticSDXLCheckpoint().write(to: url)
            _ = try? await ModelImporter.importModel(from: url, mode: mode, checkpointGate: { _ in nil }) { _ in }
        }
        LocalDiffusion.shared.didImport()
    }

    /// The "picture-model-menu" UI-test scene: two imported Core ML picture
    /// models — folders with the right file names and nothing in them. Enough
    /// to be listed and chosen on a simulator (a checkpoint isn't offered on
    /// iOS without its compact copy); never enough to generate with.
    static func seedUITestCoreMLModels() {
        for name in ["UITest Pictures A", "UITest Pictures B"] {
            let folder = directory.appendingPathComponent("uitest-" + name.replacingOccurrences(of: " ", with: "-"), isDirectory: true)
            let manager = FileManager.default
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for piece in ["TextEncoder.mlmodelc", "VAEDecoder.mlmodelc", "Unet.mlmodelc"] {
                try? manager.createDirectory(at: folder.appendingPathComponent(piece), withIntermediateDirectories: true)
            }
            for file in LocalDiffusionResources.tokenizerFiles {
                try? Data("{}".utf8).write(to: folder.appendingPathComponent(file))
            }
            let manifest = ImportedManifest(displayName: name, architecture: .stableDiffusion, importedAt: Date(), checkpoint: nil)
            try? JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(manifestName))
        }
        LocalDiffusion.shared.didImport()
    }
}
#endif

#if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)

/// Makes the on-device copy of a checkpoint.
enum CheckpointCompactor {
    static let fileName = "ari-compact.safetensors"
    static let bits = 4

    /// Reads `source` (its security scope already open) and writes the
    /// compact copy to `destination`.
    static func write(
        from source: URL, description: CheckpointDescription, to destination: URL,
        progress: @escaping (Double) -> Void
    ) throws {
        do {
            try CheckpointPipeline.writeCompactCache(
                from: source, checkpoint: description, bits: bits, to: destination, progress: progress
            )
        } catch {
            MLX.Memory.clearCache()
            throw error
        }
        MLX.Memory.clearCache()
    }
}

/// Owns a loaded checkpoint pipeline. Lives inside `LocalDiffusionEngine`, so
/// it is only ever touched from that actor.
final class CheckpointRunner {

    private var loaded: (id: String, bits: Int?, pipeline: CheckpointPipeline)?

    var loadedID: String? { loaded?.id }

    func unload() {
        guard loaded != nil else { return }
        loaded = nil
        MLX.Memory.clearCache()
    }

    func generate(
        model: LocalDiffusionModel,
        info: CheckpointInfo,
        folder: URL,
        prompt: String,
        settings: CheckpointGenerationSettings,
        seed: UInt64,
        report: DiffusionReporter
    ) throws -> CGImage {
        let bits = info.isCompact ? info.compactBits : settings.unetBits()
        let pipeline: CheckpointPipeline
        if let loaded, loaded.id == model.id, loaded.bits == bits {
            pipeline = loaded.pipeline
        } else {
            unload()
            report.stage(.loading)
            guard let file = CheckpointFiles.resolve(info, in: folder) else {
                throw CheckpointGenerationError.fileMissing(model.displayName)
            }
            let compactBytes: Int64? = info.isCompact
                ? (try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                : nil
            try ensureMemory(info: info, size: settings.size, bits: bits, compactBytes: compactBytes)
            let description = CheckpointDescription(
                family: info.family, prediction: info.prediction, unetDType: "",
                parameterCount: info.parameterCount, fileSize: info.fileSize
            )
            let scoped = file.scoped && file.url.startAccessingSecurityScopedResource()
            defer { if scoped { file.url.stopAccessingSecurityScopedResource() } }
            let started = Date()
            do {
                pipeline = info.isCompact
                    ? try CheckpointPipeline(compactCacheAt: file.url)
                    : try CheckpointPipeline(
                        checkpointAt: file.url, checkpoint: description,
                        options: CheckpointLoadOptions(unetBits: bits)
                    )
            } catch {
                MLX.Memory.clearCache()
                throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
            }
            Self.logMemory("loaded \(info.isCompact ? "on-device copy" : "checkpoint"), \(settings.size) px")
            checkpointLog.notice("Loaded \(model.id, privacy: .public) in \(Date().timeIntervalSince(started), format: .fixed(precision: 1)) s, bits \(bits ?? 16)")
            loaded = (model.id, bits, pipeline)
        }

        report.stage(.generating)
        report.progress(0)
        let policy = Self.memoryPolicy(info: info)
        do {
            let image = try pipeline.generate(
                CheckpointGenerationParameters(
                    prompt: prompt, negativePrompt: settings.negativePrompt,
                    width: settings.size, height: settings.size,
                    steps: settings.steps, guidance: settings.guidance,
                    seed: seed, sampler: settings.sampler
                ),
                memory: policy,
                onPreview: { _, preview in report.preview(preview) },
                shouldContinue: { report.shouldContinue() }
            ) { done, total in
                report.progress(Double(done) / Double(max(1, total)))
                return report.shouldContinue()
            }
            MLX.Memory.clearCache()
            Self.logMemory("done")
            return image
        } catch CheckpointPipelineError.notEnoughMemoryToDecode(let needed, let available) {
            MLX.Memory.clearCache()
            Self.logMemory("refused decode (needs \(needed >> 20) MB, \(available >> 20) MB available)")
            throw CheckpointGenerationError.notEnoughMemory(needed: needed, available: available)
        } catch CheckpointPipelineError.cancelled {
            MLX.Memory.clearCache()
            throw LocalDiffusionError.cancelled
        } catch {
            MLX.Memory.clearCache()
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }
    }

    /// The pipeline's memory policy here (see `CheckpointSupport.memoryPlan`).
    static func memoryPolicy(info: CheckpointInfo) -> CheckpointMemoryPolicy {
        let plan = CheckpointSupport.memoryPlan()
        let log: @Sendable (String) -> Void = { stage in logMemory(stage) }
        guard plan.oneNetworkAtATime else {
            return CheckpointMemoryPolicy(tiling: plan.tiledDecode ? .standard : nil, stageLog: log)
        }
        #if os(iOS)
        // Everything MLX holds now, plus what iOS would still hand over,
        // less room for the rest of the app: above it MLX gives back its
        // cache and waits rather than allocating.
        let reserve = 512 << 20
        let budget = Int(os_proc_available_memory()) + MLX.Memory.activeMemory + MLX.Memory.cacheMemory - reserve
        return .constrained(
            budgetBytes: max(budget, 1 << 30),
            availableBytes: { Int64(os_proc_available_memory()) },
            stageLog: log
        )
        #else
        return .constrained(budgetBytes: nil, availableBytes: nil, stageLog: log)
        #endif
    }

    /// A memory line per stage, to the unified log and to Logs/Ari/dispatch.log
    /// (written before returning, so a line survives the app being ended
    /// straight after it).
    static func logMemory(_ stage: String) {
        let line = CheckpointSupport.memoryLine(stage, mlxActive: MLX.Memory.activeMemory, mlxCache: MLX.Memory.cacheMemory)
        checkpointLog.notice("\(line, privacy: .public)")
        DispatchDiagnosticLog.log(line, synchronously: true)
    }

    /// Frees what can be freed, then refuses rather than letting the system
    /// start paging gigabytes of weights (or, on a small machine, kill Ari).
    private func ensureMemory(info: CheckpointInfo, size: Int, bits: Int?, compactBytes: Int64?) throws {
        let needed = CheckpointSupport.requiredBytes(info, size: size, unetBits: bits, compactBytes: compactBytes)
        MLX.Memory.clearCache()
        var available = CheckpointSupport.availableBytes()
        if available < needed {
            // A language model held for chat is the usual other tenant.
            LLM.clearSharedModelCache()
            available = CheckpointSupport.availableBytes()
        }
        guard available >= needed else {
            throw CheckpointGenerationError.notEnoughMemory(needed: needed, available: available)
        }
    }
}

#endif
