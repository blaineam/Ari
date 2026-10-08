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

    var isReferenced: Bool { bookmark != nil }
}

/// The two ways a checkpoint can come in.
enum CheckpointImportMode: Sendable, Equatable {
    /// Copied into Ari's storage.
    case copy
    /// Left where it is; Ari keeps a bookmark. Saves the gigabytes, but the
    /// model disappears if the file is moved or deleted.
    case reference
}

enum CheckpointSupport {

    /// Whether this platform runs checkpoints at all.
    static var isAvailable: Bool {
        #if os(macOS) && !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        return true
        #else
        return false
        #endif
    }

    /// Why a checkpoint of this family can't run here, or nil when it can.
    static func unsupportedReason(
        _ family: CheckpointFamily,
        memoryGigabytes: Double = LocalDiffusionCatalog.deviceMemoryGigabytes
    ) -> String? {
        guard isAvailable else {
            return String(localized: "Stable Diffusion checkpoints need a Mac with at least 16 GB of memory. On this device, download one of the models under On-Device Pictures instead.")
        }
        let needed = minimumMemoryGigabytes(family)
        guard memoryGigabytes + 0.25 < needed else { return nil }
        return String(localized: "Needs \(Int(needed)) GB of memory; this device has \(Int(memoryGigabytes.rounded())) GB.")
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
    static func requiredBytes(_ info: CheckpointInfo, size: Int, unetBits: Int?) -> Int64 {
        var weights = Int64(info.parameterCount) * 2
        if let unetBits, info.family == .sdxl {
            // The U-Net is about three quarters of an XL checkpoint.
            weights -= Int64(Double(weights) * 0.74 * (1 - Double(unetBits) / 16))
        }
        let pixels = Double(size * size) / Double(1024 * 1024)
        let activations = Int64((info.family == .sdxl ? 3.0 : 1.5) * pixels * 1_073_741_824)
        return weights + activations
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

/// The settings a checkpoint picture is made with. Stored in UserDefaults;
/// a zero means "the model family's default".
struct CheckpointGenerationSettings: Equatable {
    static let stepsKey = "LocalDiffusionCheckpointSteps"
    static let guidanceKey = "LocalDiffusionCheckpointGuidance"
    static let sizeKey = "LocalDiffusionCheckpointSize"
    static let samplerKey = "LocalDiffusionCheckpointSampler"
    static let negativePromptKey = "LocalDiffusionCheckpointNegativePrompt"

    var steps: Int
    var guidance: Float
    var size: Int
    var sampler: DiffusionSampler
    var negativePrompt: String

    static let sizes = [512, 768, 1024, 1152]

    static func current(for family: CheckpointFamily, defaults: UserDefaults = .standard) -> CheckpointGenerationSettings {
        let steps = defaults.integer(forKey: stepsKey)
        let guidance = defaults.double(forKey: guidanceKey)
        let size = defaults.integer(forKey: sizeKey)
        let sampler = defaults.string(forKey: samplerKey).flatMap(DiffusionSampler.init(rawValue:))
        return CheckpointGenerationSettings(
            steps: (5...80).contains(steps) ? steps : family.defaultSteps,
            guidance: guidance >= 1 && guidance <= 20 ? Float(guidance) : family.defaultGuidance,
            size: sizes.contains(size) ? size : family.nativeSize,
            sampler: sampler ?? .dpmPlusPlus2MKarras,
            negativePrompt: defaults.string(forKey: negativePromptKey) ?? ""
        )
    }
}

enum CheckpointFiles {

    /// The checkpoint a model folder stands for, with whether a security
    /// scope must be opened to read it. Nil when the file is gone.
    static func resolve(_ info: CheckpointInfo, in folder: URL) -> (url: URL, scoped: Bool)? {
        if let bookmark = info.bookmark {
            var stale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
            #endif
            guard let url = try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return nil
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return FileManager.default.isReadableFile(atPath: url.path) ? (url, true) : nil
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
}

enum CheckpointGenerationError: LocalizedError {
    case fileMissing(String)
    case notEnoughMemory(needed: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .fileMissing(let name):
            return String(localized: "The checkpoint file for \(name) has been moved or deleted. Remove the model and import it again.")
        case .notEnoughMemory(let needed, let available):
            let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .memory)
            let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .memory)
            return String(localized: "Not enough free memory for this model right now: it needs about \(neededText) and \(availableText) is free. Quit other apps, or choose a smaller picture size, and try again.")
        }
    }
}

#if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)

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
        onStage: @escaping @Sendable (LocalDiffusion.Stage) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) throws -> CGImage {
        let bits = CheckpointSupport.unetBits()
        let pipeline: CheckpointPipeline
        if let loaded, loaded.id == model.id, loaded.bits == bits {
            pipeline = loaded.pipeline
        } else {
            unload()
            onStage(.loading)
            guard let file = CheckpointFiles.resolve(info, in: folder) else {
                throw CheckpointGenerationError.fileMissing(model.displayName)
            }
            try ensureMemory(info: info, size: settings.size, bits: bits)
            let description = CheckpointDescription(
                family: info.family, prediction: info.prediction, unetDType: "",
                parameterCount: info.parameterCount, fileSize: info.fileSize
            )
            let scoped = file.scoped && file.url.startAccessingSecurityScopedResource()
            defer { if scoped { file.url.stopAccessingSecurityScopedResource() } }
            let started = Date()
            do {
                pipeline = try CheckpointPipeline(
                    checkpointAt: file.url, checkpoint: description,
                    options: CheckpointLoadOptions(unetBits: bits)
                )
            } catch {
                MLX.Memory.clearCache()
                throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
            }
            checkpointLog.notice("Loaded \(model.id, privacy: .public) in \(Date().timeIntervalSince(started), format: .fixed(precision: 1)) s, bits \(bits ?? 16)")
            loaded = (model.id, bits, pipeline)
        }

        onStage(.generating)
        onProgress(0)
        do {
            let image = try pipeline.generate(
                CheckpointGenerationParameters(
                    prompt: prompt, negativePrompt: settings.negativePrompt,
                    width: settings.size, height: settings.size,
                    steps: settings.steps, guidance: settings.guidance,
                    seed: seed, sampler: settings.sampler
                )
            ) { done, total in
                onProgress(Double(done) / Double(max(1, total)))
                return !Task.isCancelled
            }
            MLX.Memory.clearCache()
            return image
        } catch CheckpointPipelineError.cancelled {
            MLX.Memory.clearCache()
            throw LocalDiffusionError.cancelled
        } catch {
            MLX.Memory.clearCache()
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }
    }

    /// Frees what can be freed, then refuses rather than letting the system
    /// start paging gigabytes of weights (or, on a small machine, kill Ari).
    private func ensureMemory(info: CheckpointInfo, size: Int, bits: Int?) throws {
        let needed = CheckpointSupport.requiredBytes(info, size: size, unetBits: bits)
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
