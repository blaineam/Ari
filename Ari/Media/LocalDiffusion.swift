//
//  LocalDiffusion.swift
//  Ari
//
//  Generating pictures on the device, with no server involved.
//
//  Draw Things does this well and does video besides, but it is a separate
//  application that has to be installed, running, and reachable — and this
//  session spent an afternoon on failures that were all some version of "the
//  server isn't answering the way you expected". A picture generated inside Ari
//  has none of that surface.
//
//  The pipeline is Apple's, vendored as a local package; see
//  Packages/StableDiffusionKit/PROVENANCE.md. The weights are Core ML
//  conversions Apple publishes, fetched on first use like every other model.
//
//  What this can run, because it is the question people ask:
//  - Core ML resources — a folder of compiled `.mlmodelc` models plus the
//    tokenizer's `vocab.json` and `merges.txt`. Everything the catalog
//    downloads is this, and it is what iPhone and iPad run.
//  - A single-file `.safetensors` checkpoint (SDXL and its Pony/Illustrious/
//    NoobAI descendants, SD 1.x, SD 2.x), on a Mac, through MLX rather than
//    Core ML — converting to Core ML needs Apple's Python tools, which an app
//    can't run. See CheckpointDiffusion.swift. `.ckpt` files are Python
//    pickles and are never opened.
//
//  It was written and verified once (7.0.0) and then never connected to
//  anything a person could press: the chat routed every local image request to
//  Draw Things or the cloud. It also ran its 35-second pipeline load and every
//  denoising step on the main actor, which would have frozen the app for the
//  whole generation had anything called it. Both are fixed here.
//

import Foundation
#if os(iOS)
import UIKit
#endif
import CoreGraphics
import CoreML
import ImageIO
import UniformTypeIdentifiers
import StableDiffusionKit
import CheckpointKit
import Hub
import os

private let diffusionLog = Logger(subsystem: "com.blaineam.Ari", category: "LocalDiffusion")

/// A set of Core ML weights for on-device generation.
struct LocalDiffusionModel: Identifiable, Sendable, Equatable, Hashable {

    /// Which of Apple's two pipelines the resources are for. The file layout
    /// says which: only XL has a second text encoder.
    enum Architecture: String, Codable, Sendable {
        case stableDiffusion
        case stableDiffusionXL
    }

    var id: String
    var displayName: String
    /// What it is good for and what it costs, in the user's terms.
    var summary: String
    var architecture: Architecture
    /// The Hugging Face repository holding the compiled resources, or nil for
    /// a model someone imported from their own files.
    var repository: String?
    /// Path inside the repository holding the compiled resources.
    ///
    /// Stored rather than derived from the variant, because the repositories
    /// don't agree: 2.1 keeps them at `split_einsum/compiled`, while XL has no
    /// variant folder at all and puts `compiled` at the top. A formula would
    /// have been right for one of them and silently downloaded nothing for the
    /// other.
    var resourcePath: String
    /// The entries under `resourcePath` actually needed for text-to-image.
    ///
    /// Apple's folders also carry an image encoder (for image-to-image) and,
    /// for 2.1, the U-Net twice — whole and split in two — so pulling the
    /// folder wholesale fetched 4.3 GB for a model that needs 2.5.
    var resources: [String]
    /// Whether the conversion is for the Neural Engine (`split_einsum`) or the
    /// GPU (`original`). Using the wrong one is not an error, just markedly
    /// slower, so the compute units follow it.
    var prefersNeuralEngine: Bool
    var approximateGigabytes: Double
    var nativeSize: Int
    var licence: String
    /// Physical memory the device needs, in gigabytes. Below it the pipeline
    /// is killed for memory partway through a picture, which looks exactly
    /// like a crash, so the model is not offered at all.
    var minimumMemoryGigabytes: Double = 0
    var isImported: Bool = false
    /// Set for a single-file checkpoint, which runs on MLX instead of Core ML.
    var checkpoint: CheckpointInfo?

    var sourcePage: URL? {
        repository.flatMap { URL(string: "https://huggingface.co/\($0)") }
    }
}

enum LocalDiffusionCatalog {

    /// The curated directory shipped in the app (CheckpointKit's
    /// picture-model-directory.json): Apple's Core ML conversions for each
    /// platform, plus official single-file checkpoints for the Mac.
    static let directory: PictureModelDirectory = (try? PictureModelDirectory.bundled())
        ?? PictureModelDirectory(version: 0, models: [])

    /// This device, as the directory's filter sees it.
    static var currentDevice: PictureModelDirectory.Device {
        #if os(macOS)
        let platform = PictureModelDirectory.Platform.macos
        #else
        let platform = PictureModelDirectory.Platform.ios
        #endif
        return .init(platform: platform, memoryGB: deviceMemoryGigabytes, runsMLX: CheckpointSupport.hasRuntime)
    }

    /// A Core ML directory entry as a model the pipeline can download and run.
    static func model(from entry: PictureModelDirectory.Entry) -> LocalDiffusionModel {
        LocalDiffusionModel(
            id: entry.id,
            displayName: entry.name,
            summary: entry.localizedSummary(),
            architecture: entry.family == .sdxl ? .stableDiffusionXL : .stableDiffusion,
            repository: entry.repository,
            resourcePath: entry.resourcePath ?? "",
            resources: entry.resources ?? [],
            prefersNeuralEngine: entry.prefersNeuralEngine ?? true,
            approximateGigabytes: Double(entry.bytes) / 1_000_000_000,
            nativeSize: entry.nativeSize,
            licence: entry.licence,
            minimumMemoryGigabytes: entry.minimumMemoryGB
        )
    }

    static func coreMLModels(for platform: PictureModelDirectory.Platform) -> [LocalDiffusionModel] {
        directory.models
            .filter { $0.kind == .coreML && $0.platforms.contains(platform) }
            .map(model(from:))
    }

    /// Every Core ML model this platform can download.
    static var all: [LocalDiffusionModel] {
        coreMLModels(for: currentDevice.platform)
    }

    static func model(id: String) -> LocalDiffusionModel? {
        directory.models.first { $0.id == id && $0.kind == .coreML }.map(model(from:))
    }

    // The original four, by name, for code and tests that mean them.
    static var sd21: LocalDiffusionModel { model(id: "sd-2-1-base")! }
    static var sdxl: LocalDiffusionModel { model(id: "sdxl-base")! }
    static var sd21Mobile: LocalDiffusionModel { model(id: "sd-2-1-base-palettized")! }
    static var sdxlMobile: LocalDiffusionModel { model(id: "sdxl-base-ios")! }

    /// The device's memory as it is sold — 8, 12, 16 GB — for every
    /// "needs N GB" gate. Not the raw `physicalMemory`, which the OS reports
    /// net of what it keeps for itself: a 12 GB iPhone 17 Pro Max reads about
    /// 11.2 GiB, and comparing that with 12 refused it checkpoints it was
    /// built for (7.1.0, build 731). Whether there is room right now is a
    /// separate, run-time check (`os_proc_available_memory`, before loading).
    static var deviceMemoryGigabytes: Double {
        DeviceMemoryTier.marketedGigabytes(physicalBytes: ProcessInfo.processInfo.physicalMemory)
    }

    /// Why this device can't run a model, or nil when it can.
    static func unsupportedReason(
        _ model: LocalDiffusionModel,
        memoryGigabytes: Double = deviceMemoryGigabytes
    ) -> String? {
        if let checkpoint = model.checkpoint {
            return CheckpointSupport.unsupportedReason(checkpoint.family, compact: checkpoint.isCompact, memoryGigabytes: memoryGigabytes)
        }
        guard memoryGigabytes + 0.25 < model.minimumMemoryGigabytes else { return nil }
        let needed = Int(model.minimumMemoryGigabytes.rounded())
        let has = Int(memoryGigabytes.rounded())
        return String(localized: "Needs \(needed) GB of memory; this device has \(has) GB.")
    }
}

enum LocalDiffusionError: LocalizedError {
    case notInstalled(String)
    case pipelineFailed(String)
    case noImage
    case cancelled
    case unsupportedDevice(String)
    case leftTheScreen

    var errorDescription: String? {
        switch self {
        case .notInstalled(let name):
            return String(localized: "\(name) isn't downloaded yet.")
        case .pipelineFailed(let detail):
            return String(localized: "On-device generation failed: \(detail)")
        case .noImage:
            return String(localized: "The pipeline finished without producing a picture.")
        case .cancelled:
            return String(localized: "Generation was cancelled.")
        case .unsupportedDevice(let reason):
            return reason
        case .leftTheScreen:
            return String(localized: "Stopped because Ari left the screen: iPhone and iPad don't let apps use the graphics processor in the background. Ask again with Ari open.")
        }
    }
}

// MARK: - Resources on disk

/// What a folder of Core ML diffusion resources has to contain.
///
/// Shared by the downloader's "is this installed" check and the importer's
/// "is this something Ari can run" check, so the two can never disagree.
enum LocalDiffusionResources {

    static let tokenizerFiles = ["vocab.json", "merges.txt"]

    /// The architecture the folder holds, or nil when it is not a complete set.
    static func architecture(at folder: URL) -> LocalDiffusionModel.Architecture? {
        guard missingPieces(at: folder).isEmpty else { return nil }
        let manager = FileManager.default
        return manager.fileExists(atPath: folder.appendingPathComponent("TextEncoder2.mlmodelc").path)
            ? .stableDiffusionXL : .stableDiffusion
    }

    /// What is missing, by file name.
    static func missingPieces(at folder: URL) -> [String] {
        let manager = FileManager.default
        func has(_ name: String) -> Bool {
            manager.fileExists(atPath: folder.appendingPathComponent(name).path)
        }
        var missing: [String] = tokenizerFiles.filter { !has($0) }
        if !has("TextEncoder.mlmodelc") && !has("TextEncoder2.mlmodelc") { missing.append("TextEncoder.mlmodelc") }
        if !has("VAEDecoder.mlmodelc") { missing.append("VAEDecoder.mlmodelc") }
        if !has("Unet.mlmodelc") && !(has("UnetChunk1.mlmodelc") && has("UnetChunk2.mlmodelc")) {
            missing.append("Unet.mlmodelc")
        }
        return missing
    }
}

// MARK: - Progress

/// What the chat shows while a picture is made here.
struct LocalGenerationProgress: Sendable, Equatable {
    var step: Int
    var totalSteps: Int
    /// After the last step: the VAE is decoding.
    var isDecoding: Bool
    var estimatedTimeRemaining: TimeInterval?
    var stepDuration: TimeInterval?
    var previewPNG: Data?
}

/// The engine's channel back to the app. Called from the engine's thread.
struct DiffusionReporter: Sendable {
    var stage: @Sendable (LocalDiffusion.Stage) -> Void
    var progress: @Sendable (Double) -> Void
    var preview: @Sendable (CGImage) -> Void
    var shouldContinue: @Sendable () -> Bool
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var background = false
    var isSet: Bool { lock.withLock { value } }
    /// True when it was set because the app left the screen.
    var leftTheScreen: Bool { lock.withLock { background } }
    func set(leftTheScreen: Bool = false) {
        lock.withLock {
            value = true
            background = background || leftTheScreen
        }
    }
}

/// Times the steps as they are reported and keeps the latest preview, so
/// every report carries step, ETA and picture together.
final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var estimator: StepTimeEstimator
    private var lastStepAt: Date?
    private var lastStep = 0
    private var preview: Data?
    private let clock: () -> Date

    init(totalSteps: Int, decodeEstimate: TimeInterval, clock: @escaping () -> Date = Date.init) {
        estimator = StepTimeEstimator(totalSteps: totalSteps, decodeEstimate: decodeEstimate)
        self.clock = clock
    }

    /// A progress fraction from the engine. Fraction 0 starts the clock.
    func step(fraction: Double) -> LocalGenerationProgress {
        lock.withLock {
            let now = clock()
            let step = Int((fraction * Double(estimator.totalSteps)).rounded())
            if step == 0 {
                lastStepAt = now
            } else if step > lastStep {
                if let lastStepAt {
                    let each = now.timeIntervalSince(lastStepAt) / Double(step - lastStep)
                    for _ in lastStep..<step { estimator.record(stepDuration: each) }
                }
                lastStepAt = now
                lastStep = step
            }
            return snapshot()
        }
    }

    func preview(_ png: Data) -> LocalGenerationProgress {
        lock.withLock {
            preview = png
            return snapshot()
        }
    }

    /// Seconds since the last step finished — the decode, when called after
    /// the picture is back.
    func decodeSecondsSinceLastStep() -> TimeInterval? {
        lock.withLock {
            guard lastStep >= estimator.totalSteps, let lastStepAt else { return nil }
            return clock().timeIntervalSince(lastStepAt)
        }
    }

    private func snapshot() -> LocalGenerationProgress {
        let decoding = lastStep >= estimator.totalSteps
        var remaining = estimator.remaining
        if decoding, let lastStepAt {
            // The decode counts down from its estimate rather than standing still.
            remaining = max(0, estimator.decodeEstimate - clock().timeIntervalSince(lastStepAt))
        }
        return LocalGenerationProgress(
            step: lastStep,
            totalSteps: estimator.totalSteps,
            isDecoding: decoding,
            estimatedTimeRemaining: remaining,
            stepDuration: estimator.averageStepDuration,
            previewPNG: preview
        )
    }
}

// MARK: - The engine

/// Owns the loaded pipeline and does the heavy work, off the main actor.
///
/// Loading a pipeline takes half a minute and a picture takes several seconds
/// more, all of it synchronous Core ML calls. On the main actor that is half a
/// minute of an app that does not respond to touch; on this actor it is a
/// progress bar.
actor LocalDiffusionEngine {

    private var loaded: (id: String, pipeline: any StableDiffusionPipelineProtocol)?
    #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
    private let checkpoints = CheckpointRunner()
    #endif

    func unload() {
        loaded?.pipeline.unloadResources()
        loaded = nil
        #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        checkpoints.unload()
        #endif
    }

    func unload(id: String) {
        if loaded?.id == id {
            loaded?.pipeline.unloadResources()
            loaded = nil
        }
        #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        if checkpoints.loadedID == id { checkpoints.unload() }
        #endif
    }

    /// A single-file checkpoint, on MLX. Only one model of either kind is
    /// held at a time: each is gigabytes.
    func generateFromCheckpoint(
        model: LocalDiffusionModel,
        info: CheckpointInfo,
        folder: URL,
        prompt: String,
        settings: CheckpointGenerationSettings,
        seed: UInt64,
        report: DiffusionReporter
    ) throws -> CGImage {
        #if !SCREENSHOT_BUILD && canImport(MLXDiffusionKit)
        if loaded != nil {
            loaded?.pipeline.unloadResources()
            loaded = nil
        }
        return try checkpoints.generate(
            model: model, info: info, folder: folder, prompt: prompt,
            settings: settings, seed: seed, report: report
        )
        #else
        throw LocalDiffusionError.unsupportedDevice(
            CheckpointSupport.unsupportedReason(info.family) ?? ""
        )
        #endif
    }

    func generate(
        model: LocalDiffusionModel,
        resourcesAt folder: URL,
        prompt: String,
        negativePrompt: String,
        steps: Int,
        guidance: Float,
        seed: UInt32,
        report: DiffusionReporter
    ) throws -> CGImage {
        let pipeline: any StableDiffusionPipelineProtocol
        if let loaded, loaded.id == model.id {
            pipeline = loaded.pipeline
        } else {
            unload()
            report.stage(.loading)
            let configuration = MLModelConfiguration()
            #if os(iOS)
            // Never the GPU on a phone: iOS refuses GPU work from an app that
            // isn't on screen and kills it for trying, and a picture that is
            // still denoising when someone switches apps would take Ari with it.
            configuration.computeUnits = .cpuAndNeuralEngine
            let reduceMemory = true
            #else
            configuration.computeUnits = model.prefersNeuralEngine ? .cpuAndNeuralEngine : .cpuAndGPU
            let reduceMemory = LocalDiffusionCatalog.deviceMemoryGigabytes < 32
            #endif
            do {
                switch model.architecture {
                case .stableDiffusion:
                    pipeline = try StableDiffusionPipeline(
                        resourcesAt: folder,
                        controlNet: [],
                        configuration: configuration,
                        reduceMemory: reduceMemory
                    )
                case .stableDiffusionXL:
                    pipeline = try StableDiffusionXLPipeline(
                        resourcesAt: folder,
                        configuration: configuration,
                        reduceMemory: reduceMemory
                    )
                }
                try pipeline.loadResources()
            } catch {
                throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
            }
            loaded = (model.id, pipeline)
        }

        var parameters = PipelineConfiguration(prompt: prompt)
        parameters.negativePrompt = negativePrompt
        parameters.stepCount = steps
        parameters.guidanceScale = guidance
        parameters.seed = seed
        parameters.disableSafety = false
        if model.architecture == .stableDiffusionXL {
            // What Apple's own command line sets for XL. Its latents are scaled
            // differently from 1.x/2.x, and the default factor decodes them
            // into a washed-out, over-exposed picture.
            parameters.encoderScaleFactor = 0.13025
            parameters.decoderScaleFactor = 0.13025
            parameters.schedulerType = .dpmSolverMultistepScheduler
            parameters.schedulerTimestepSpacing = .karras
            parameters.originalSize = Float32(model.nativeSize)
            parameters.targetSize = Float32(model.nativeSize)
        }

        report.stage(.generating)
        report.progress(0)
        let family: CheckpointFamily = model.architecture == .stableDiffusionXL ? .sdxl : .sd15
        let images: [CGImage?]
        do {
            images = try pipeline.generateImages(configuration: parameters) { update in
                report.progress(Double(update.step) / Double(max(1, update.stepCount)))
                // Core ML hands over the latents each step; their linear
                // colour projection is the preview. `currentImages` would run
                // the whole VAE decoder every time.
                if update.step % 2 == 0, update.step < update.stepCount,
                   let latent = update.currentLatentSamples.first,
                   let preview = LocalDiffusion.preview(coreMLLatent: latent, family: family) {
                    report.preview(preview)
                }
                return report.shouldContinue()
            }
        } catch {
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }
        if !report.shouldContinue() { throw LocalDiffusionError.cancelled }
        guard let image = images.compactMap({ $0 }).first else {
            throw LocalDiffusionError.noImage
        }
        return image
    }
}

// MARK: - The app-facing side

/// Runs Stable Diffusion inside Ari.
@MainActor
final class LocalDiffusion: ObservableObject {

    static let shared = LocalDiffusion()

    enum Stage: Sendable, Equatable {
        case loading
        case generating
    }

    /// The model chat uses for "make a picture" when the selection is local.
    static let preferredModelKey = "LocalDiffusionModelID"

    @Published private(set) var stage: Stage?
    @Published private(set) var progress: Double?
    /// Fraction downloaded per model id while one is in flight.
    @Published private(set) var downloadProgress: [String: Double] = [:]
    /// Bumped whenever a model is installed, imported or removed.
    @Published private(set) var revision = 0
    /// Told each denoising step and each preview, for the chat's live
    /// progress row. Set by whoever started the generation.
    var progressHandler: (@MainActor (LocalGenerationProgress) -> Void)?
    private var currentCancel: CancelFlag?
    private var currentRunUsesGPU = false

    private let engine = LocalDiffusionEngine()
    private var downloads: [String: Task<Void, Error>] = [:]

    private init() {
        #if os(iOS)
        // Checkpoints run on the GPU, which iOS takes from an app the moment
        // it leaves the screen — and may end the app for using it. Stop at
        // the next step instead, and say why.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                let diffusion = LocalDiffusion.shared
                // Core ML runs on the Neural Engine here, which may carry on.
                if diffusion.currentRunUsesGPU { diffusion.currentCancel?.set(leftTheScreen: true) }
            }
        }
        #endif
    }

    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ari/DiffusionModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    nonisolated func location(of model: LocalDiffusionModel) -> URL {
        Self.directory.appendingPathComponent(model.id, isDirectory: true)
    }

    /// A model is present when its compiled resources are, which is what the
    /// pipeline actually needs — a folder that exists but holds half a download
    /// would otherwise read as installed.
    nonisolated func isInstalled(_ model: LocalDiffusionModel) -> Bool {
        if let checkpoint = model.checkpoint {
            return CheckpointFiles.resolve(checkpoint, in: location(of: model)) != nil
        }
        return LocalDiffusionResources.architecture(at: location(of: model)) != nil
    }

    // MARK: Imported models

    /// What the importer writes beside the resources, so an imported folder
    /// keeps the name it was given.
    struct ImportedManifest: Codable {
        var displayName: String
        var architecture: LocalDiffusionModel.Architecture
        var importedAt: Date
        /// Present for a single-file checkpoint.
        var checkpoint: CheckpointInfo?
    }

    nonisolated static let manifestName = ".ari-diffusion-model.json"

    /// Models brought in from the person's own files.
    nonisolated func importedModels() -> [LocalDiffusionModel] {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: Self.directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { folder -> LocalDiffusionModel? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.manifestName)),
                  let manifest = try? JSONDecoder().decode(ImportedManifest.self, from: data)
            else { return nil }
            if let checkpoint = manifest.checkpoint {
                return Self.checkpointModel(id: folder.lastPathComponent, manifest: manifest, info: checkpoint)
            }
            guard let architecture = LocalDiffusionResources.architecture(at: folder) else { return nil }
            return LocalDiffusionModel(
                id: folder.lastPathComponent,
                displayName: manifest.displayName,
                summary: String(localized: "Imported from your files."),
                architecture: architecture,
                repository: nil,
                resourcePath: "",
                resources: [],
                prefersNeuralEngine: true,
                approximateGigabytes: 0,
                nativeSize: architecture == .stableDiffusionXL ? 1024 : 512,
                licence: "",
                isImported: true
            )
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    nonisolated static func checkpointModel(id: String, manifest: ImportedManifest, info: CheckpointInfo) -> LocalDiffusionModel {
        var summary: String
        switch info.family {
        case .sdxl: summary = String(localized: "SDXL checkpoint, imported from your files.")
        case .sd15: summary = String(localized: "Stable Diffusion 1.5 checkpoint, imported from your files.")
        case .sd2: summary = String(localized: "Stable Diffusion 2 checkpoint, imported from your files.")
        }
        // Downloaded from the directory rather than imported.
        if let entry = LocalDiffusionCatalog.directory.models.first(where: { $0.id == id }) {
            summary = entry.localizedSummary()
        }
        return LocalDiffusionModel(
            id: id,
            displayName: manifest.displayName,
            summary: summary,
            architecture: info.family == .sdxl ? .stableDiffusionXL : .stableDiffusion,
            repository: nil,
            resourcePath: "",
            resources: [],
            prefersNeuralEngine: false,
            approximateGigabytes: Double(info.fileSize) / 1_000_000_000,
            nativeSize: info.family.nativeSize,
            licence: "",
            minimumMemoryGigabytes: CheckpointSupport.minimumMemoryGigabytes(info.family),
            isImported: true,
            checkpoint: info
        )
    }

    /// Every model the settings list shows: the catalog for this platform,
    /// then anything imported.
    nonisolated func listedModels() -> [LocalDiffusionModel] {
        LocalDiffusionCatalog.all + importedModels()
    }

    /// The model chat should generate with: the one picked in Settings when it
    /// is still here, otherwise the first one that is.
    var preferredInstalledModel: LocalDiffusionModel? {
        _ = revision
        let installed = listedModels().filter {
            isInstalled($0) && LocalDiffusionCatalog.unsupportedReason($0) == nil
        }
        if let chosen = UserDefaults.standard.string(forKey: Self.preferredModelKey),
           let match = installed.first(where: { $0.id == chosen }) {
            return match
        }
        return installed.first
    }

    func didImport() { revision += 1 }

    /// The conversation a generation is for: its picture model and its own
    /// settings. Set by whoever starts the generation, cleared after.
    struct PictureContext: Sendable {
        var modelID: String?
        var overrides: PictureOverrides?
    }
    var generationContext: PictureContext?

    /// A conversation's chosen local picture model, if it can run here. A
    /// remote tag naming this very device counts as local.
    func pictureModel(forID id: String?) -> LocalDiffusionModel? {
        guard var id else { return nil }
        if let remote = RemotePictureModel.parse(tag: id) {
            guard remote.deviceID == DeviceIdentification.deviceID else { return nil }
            id = remote.modelID
        }
        return selectableModels().first { $0.id == id }
    }

    /// The picture model a conversation makes pictures with here: its own
    /// choice when that runs on this device, else the default.
    func pictureModel(for conversation: Conversation?) -> LocalDiffusionModel? {
        _ = revision
        // A picture conversation uses exactly its model: never the default
        // in its place, which would quietly make the picture with another one.
        if let only = conversation?.picturesOnlyModelID {
            return pictureModel(forID: only)
        }
        if let chosen = conversation?.pictureModelID {
            if let model = pictureModel(forID: chosen) { return model }
            // Chosen, but on another device: nothing to make it with here.
            if RemotePictureModel.parse(tag: chosen) != nil { return nil }
        }
        return preferredInstalledModel
    }

    /// The model on another device a conversation's pictures go to: its own
    /// choice if it names one that is online, else the default's.
    func remotePictureModel(for conversation: Conversation?) -> RemotePictureModel? {
        let online = RemotePictureModel.available(on: AriHelpersRegistry.shared.registeredDevices, excluding: DeviceIdentification.deviceID)
        if let chosen = conversation?.effectivePictureModelID {
            guard let parsed = RemotePictureModel.parse(tag: chosen) else { return nil }
            return online.first { $0.deviceID == parsed.deviceID && $0.modelID == parsed.modelID }
        }
        return preferredRemotePictureModel
    }

    /// Every model a picture can be made with right now — what each picture
    /// picker offers. Core ML downloads, imported Core ML folders and
    /// checkpoints, copied or referenced, alike.
    nonisolated func selectableModels(
        unsupportedReason: (LocalDiffusionModel) -> String? = { LocalDiffusionCatalog.unsupportedReason($0) }
    ) -> [LocalDiffusionModel] {
        listedModels().filter { isInstalled($0) && unsupportedReason($0) == nil }
    }

    /// Where a checkpoint is read from, for showing: the resolved original
    /// for a referenced one, Ari's copy otherwise. Nil when it can't be found.
    nonisolated func checkpointFileURL(_ model: LocalDiffusionModel) -> URL? {
        guard let checkpoint = model.checkpoint else { return nil }
        return CheckpointFiles.resolve(checkpoint, in: location(of: model))?.url
    }

    /// "Locate…": point a referenced checkpoint whose file moved at the file
    /// the person picked.
    func relocate(_ model: LocalDiffusionModel, to url: URL) async throws {
        guard let checkpoint = model.checkpoint else { return }
        await engine.unload(id: model.id)
        let folder = location(of: model)
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            _ = try CheckpointFiles.relocate(checkpoint, in: folder, to: url)
        }.value
        revision += 1
    }

    nonisolated func diskUsage(of model: LocalDiffusionModel) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: location(of: model), includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total = 0
        for case let item as URL in enumerator {
            total += (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    func remove(_ model: LocalDiffusionModel) async {
        downloads[model.id]?.cancel()
        await engine.unload(id: model.id)
        let folder = location(of: model)
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: folder)
        }.value
        if UserDefaults.standard.string(forKey: Self.preferredModelKey) == model.id {
            UserDefaults.standard.removeObject(forKey: Self.preferredModelKey)
        }
        CheckpointGenerationSettings.reset(modelID: model.id)
        revision += 1
    }

    // MARK: Downloading a checkpoint from the directory

    /// Where a directory checkpoint goes: downloaded into a hidden staging
    /// folder beside the models, then renamed into place.
    struct CheckpointDownloadPlan: Equatable {
        var remote: URL
        var file: String
        var expectedBytes: Int64
        var staging: URL
        var destination: URL
    }

    nonisolated static func checkpointDownloadPlan(
        _ entry: PictureModelDirectory.Entry, in folder: URL = LocalDiffusion.directory
    ) -> CheckpointDownloadPlan? {
        guard entry.kind == .checkpoint, let remote = entry.downloadURL, let file = entry.file else { return nil }
        return CheckpointDownloadPlan(
            remote: remote, file: file, expectedBytes: entry.bytes,
            staging: folder.appendingPathComponent(".downloading-\(entry.id)", isDirectory: true),
            destination: folder.appendingPathComponent(entry.id, isDirectory: true)
        )
    }

    /// Downloads a single-file checkpoint from the directory: free-space
    /// check, byte progress, cancel, resume after a dropped connection, the
    /// header checked before it is installed. It then lists like an imported
    /// (copied) checkpoint, with its own settings.
    func downloadCheckpoint(_ entry: PictureModelDirectory.Entry) async throws {
        guard let plan = Self.checkpointDownloadPlan(entry) else { return }
        if downloads[entry.id] != nil { return }
        let manager = FileManager.default
        if manager.fileExists(atPath: plan.destination.path) { return }
        try await AriSuite.shared.authorizeModelInstall(named: entry.id)
        if let available = ModelImporter.availableCapacity(at: Self.directory),
           available < plan.expectedBytes + 500_000_000 {
            throw ModelImportError.notEnoughSpace(needed: plan.expectedBytes, available: available)
        }

        downloadProgress[entry.id] = 0
        let entryID = entry.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.downloadProgress[entryID] = fraction }
        }
        let task = Task<Void, Error>.detached(priority: .userInitiated) {
            try? manager.removeItem(at: plan.staging)
            try manager.createDirectory(at: plan.staging, withIntermediateDirectories: true)
            do {
                let target = plan.staging.appendingPathComponent(plan.file)
                let downloader = HFRepoDownloader { done, total, _ in
                    report(total > 0 ? Double(done) / Double(total) : 0)
                }
                try await downloader.download(
                    files: [.init(remoteURL: plan.remote, destination: target, expectedSize: plan.expectedBytes)],
                    hfToken: MLXModelDownloader.huggingFaceToken,
                    cancellationCheck: { Task.isCancelled }
                )
                let description: CheckpointDescription
                do {
                    description = try CheckpointInspector.inspect(fileAt: target)
                } catch let rejection as CheckpointRejection {
                    throw ModelImportError.checkpoint(rejection)
                }
                let info = CheckpointInfo(
                    family: description.family, prediction: description.prediction,
                    fileName: plan.file, bookmark: nil,
                    fileSize: description.fileSize, parameterCount: description.parameterCount
                )
                let manifest = ImportedManifest(
                    displayName: entry.name,
                    architecture: description.family == .sdxl ? .stableDiffusionXL : .stableDiffusion,
                    importedAt: Date(),
                    checkpoint: info
                )
                try JSONEncoder().encode(manifest).write(to: plan.staging.appendingPathComponent(LocalDiffusion.manifestName))
                try manager.moveItem(at: plan.staging, to: plan.destination)
            } catch {
                try? manager.removeItem(at: plan.staging)
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw LocalDiffusionError.cancelled
                }
                throw error
            }
        }
        downloads[entry.id] = task
        defer {
            downloads[entry.id] = nil
            downloadProgress[entry.id] = nil
            revision += 1
        }
        try await task.value
        if (UserDefaults.standard.string(forKey: Self.preferredModelKey) ?? "").isEmpty {
            UserDefaults.standard.set(entry.id, forKey: Self.preferredModelKey)
        }
    }

    func cancelDownload(id: String) {
        downloads[id]?.cancel()
    }

    // MARK: Downloading

    func cancelDownload(_ model: LocalDiffusionModel) {
        downloads[model.id]?.cancel()
    }

    /// Fetches the compiled resources for a model.
    ///
    /// Only the entries text-to-image needs are pulled, from the one variant
    /// folder — asking for the whole repository would drag down every variant
    /// and multiply a 2.5 GB download by four.
    func install(_ model: LocalDiffusionModel) async throws {
        if isInstalled(model) { return }
        if let reason = LocalDiffusionCatalog.unsupportedReason(model) {
            throw LocalDiffusionError.unsupportedDevice(reason)
        }
        guard let repository = model.repository else {
            throw LocalDiffusionError.notInstalled(model.displayName)
        }
        if let running = downloads[model.id] {
            return try await running.value
        }
        try await AriSuite.shared.authorizeModelInstall(named: model.id)

        downloadProgress[model.id] = 0
        let destination = location(of: model)
        let modelID = model.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.downloadProgress[modelID] = fraction }
        }
        let task = Task<Void, Error>.detached(priority: .userInitiated) {
            try await LocalDiffusion.download(
                model, repository: repository, to: destination, progress: report
            )
        }
        downloads[model.id] = task
        defer {
            downloads[model.id] = nil
            downloadProgress[model.id] = nil
            revision += 1
        }
        try await task.value

        guard isInstalled(model) else {
            throw LocalDiffusionError.notInstalled(model.displayName)
        }
        diffusionLog.notice("Installed \(model.id, privacy: .public)")
    }

    private nonisolated static func download(
        _ model: LocalDiffusionModel,
        repository: String,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)

        let hub = HubApi(downloadBase: destination)
        let patterns = model.resources.map { name -> String in
            name.hasSuffix(".mlmodelc")
                ? "\(model.resourcePath)/\(name)/*"
                : "\(model.resourcePath)/\(name)"
        }
        do {
            let downloaded = try await hub.snapshot(
                from: Hub.Repo(id: repository), matching: patterns
            ) { fraction in
                progress(fraction.fractionCompleted)
            }
            try Task.checkCancellation()
            // The resources land under the variant folder; the pipeline wants
            // them at the top of the model's own directory.
            let variantFolder = downloaded.appendingPathComponent(model.resourcePath)
            if manager.fileExists(atPath: variantFolder.path) {
                for item in try manager.contentsOfDirectory(
                    at: variantFolder, includingPropertiesForKeys: nil
                ) {
                    let target = destination.appendingPathComponent(item.lastPathComponent)
                    try? manager.removeItem(at: target)
                    try manager.moveItem(at: item, to: target)
                }
                // Everything the download left behind: the repository's own
                // wrapper folder, and Hub's `models/<owner>/<repo>` tree with
                // its .cache of per-file metadata. Small, but it is the sort of
                // residue that makes a model look installed twice and makes
                // "how much is this taking up" answer wrongly.
                try? manager.removeItem(at: downloaded)
                var prune = downloaded.deletingLastPathComponent()
                while prune.path.hasPrefix(destination.path), prune.path != destination.path {
                    let remaining = (try? manager.contentsOfDirectory(atPath: prune.path)) ?? []
                    guard remaining.isEmpty else { break }
                    try? manager.removeItem(at: prune)
                    prune = prune.deletingLastPathComponent()
                }
            }
        } catch is CancellationError {
            throw LocalDiffusionError.cancelled
        } catch let error as LocalDiffusionError {
            throw error
        } catch {
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }
    }

    // MARK: Generating

    func generate(
        prompt: String,
        negativePrompt: String = "",
        model: LocalDiffusionModel,
        steps: Int = 20,
        guidance: Float = 7.5,
        seed: UInt32? = nil
    ) async throws -> CGImage {
        guard isInstalled(model) else {
            throw LocalDiffusionError.notInstalled(model.displayName)
        }
        if let reason = LocalDiffusionCatalog.unsupportedReason(model) {
            throw LocalDiffusionError.unsupportedDevice(reason)
        }

        stage = .loading
        progress = nil
        let cancel = CancelFlag()
        currentCancel = cancel
        currentRunUsesGPU = model.checkpoint != nil
        defer { stage = nil; progress = nil; currentCancel = nil; currentRunUsesGPU = false }
        // Quitting waits for this run to leave MLX (see ActiveBotTracker).
        ActiveBotTracker.shared.diffusionStarted()
        defer { ActiveBotTracker.shared.diffusionFinished() }

        // conversation › model › architecture defaults.
        // Free tier: the model's own defaults. Steps, guidance, size, sampler, seed and negative prompt are Ari Pro.
        let customisable = AriSuite.shared.hasFullAccess
        var effective = customisable
            ? PictureSettingsResolution.effective(for: model, conversation: generationContext?.overrides).settings
            : PictureSettingsResolution.defaultSettings(for: model)
        if customisable, !negativePrompt.isEmpty { effective.negativePrompt = negativePrompt }
        let totalSteps = effective.steps
        let size = model.checkpoint != nil ? effective.size : model.nativeSize
        let pictureSeed = seed ?? effective.seed ?? UInt32.random(in: 0...UInt32.max)
        let decodeKey = "LocalDiffusionDecodeSeconds.\(model.id).\(size)"
        let storedDecode = UserDefaults.standard.double(forKey: decodeKey)
        let decodeEstimate = storedDecode > 0 ? storedDecode : Self.guessDecodeSeconds(size: size)
        let tracker = ProgressTracker(totalSteps: totalSteps, decodeEstimate: decodeEstimate)

        let report = DiffusionReporter(
            stage: { [weak self] value in
                Task { @MainActor in self?.stage = value }
            },
            progress: { [weak self] value in
                let snapshot = tracker.step(fraction: value)
                Task { @MainActor in
                    self?.progress = value
                    self?.progressHandler?(snapshot)
                }
            },
            preview: { [weak self] image in
                guard let png = LocalDiffusion.pngData(image) else { return }
                let snapshot = tracker.preview(png)
                Task { @MainActor in self?.progressHandler?(snapshot) }
            },
            shouldContinue: { !Task.isCancelled && !cancel.isSet && !ActiveBotTracker.shared.isTerminating }
        )

        let image: CGImage
        do {
        if UITestPictureStub.isActive {
            image = try await UITestPictureStub.run(steps: totalSteps, report: report)
        } else if let checkpoint = model.checkpoint {
            image = try await engine.generateFromCheckpoint(
                model: model,
                info: checkpoint,
                folder: location(of: model),
                prompt: prompt,
                settings: effective,
                seed: UInt64(pictureSeed),
                report: report
            )
        } else {
            image = try await engine.generate(
                model: model,
                resourcesAt: location(of: model),
                prompt: prompt,
                negativePrompt: effective.negativePrompt,
                steps: effective.steps,
                guidance: effective.guidance,
                seed: pictureSeed,
                report: report
            )
        }
        } catch LocalDiffusionError.cancelled where cancel.leftTheScreen {
            throw LocalDiffusionError.leftTheScreen
        } catch LocalDiffusionError.pipelineFailed(_) where cancel.leftTheScreen {
            throw LocalDiffusionError.leftTheScreen
        }
        // Remember how long the decode after the last step took, so the next
        // estimate includes it.
        if let decode = tracker.decodeSecondsSinceLastStep(), decode > 0.05, decode < 600 {
            UserDefaults.standard.set(decode, forKey: decodeKey)
        }
        return image
    }

    /// A first guess at the VAE decode, before one has been timed: about
    /// three seconds for a 1024-pixel picture, scaling with its area.
    nonisolated static func guessDecodeSeconds(size: Int) -> TimeInterval {
        3 * Double(size * size) / Double(1024 * 1024)
    }

    /// Stops the generation that is running, from a Cancel button. The chat's
    /// own stop cancels the task, which works too.
    func cancelGeneration() {
        currentCancel?.set()
    }

    /// The latent preview for a Core ML step, whose latents are [1, 4, H, W].
    nonisolated static func preview(coreMLLatent latent: MLShapedArray<Float32>, family: CheckpointFamily) -> CGImage? {
        let shape = latent.shape
        guard shape.count == 4, shape[1] == 4 else { return nil }
        let height = shape[2]
        let width = shape[3]
        let rgb = LatentPreview.rgb(latent: latent.scalars, width: width, height: height, family: family, channelsLast: false)
        return previewImage(rgb: rgb, width: width, height: height)
    }

    nonisolated static func previewImage(rgb: [UInt8], width: Int, height: Int) -> CGImage? {
        guard rgb.count == width * height * 3,
              let provider = CGDataProvider(data: Data(rgb) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: width * 3, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Generates with the preferred model and writes a PNG to a temp file —
    /// the shape every other image provider hands back to the chat.
    /// - Parameter negativePrompt: this run's negative prompt (the
    ///   conversation's Negative tab). Empty leaves the conversation/model
    ///   settings in charge, as before.
    func generatePNGFile(prompt: String, negativePrompt: String = "") async throws -> URL {
        guard let model = generationContext.flatMap({ pictureModel(forID: $0.modelID) }) ?? preferredInstalledModel else {
            throw LocalDiffusionError.notInstalled(String(localized: "An on-device image model"))
        }
        let image = try await generate(prompt: prompt, negativePrompt: negativePrompt, model: model)
        let url = TempFileManager.shared.createTempURL(filename: "generated_image", ext: "png")
        return try await Task.detached(priority: .userInitiated) {
            guard let data = LocalDiffusion.pngData(image) else {
                throw LocalDiffusionError.noImage
            }
            // Marked here, as the Draw Things path marks its own result: a
            // picture made on this device is as generated as one made on a
            // server, and the file the chat previews and exports is this one.
            // TempFileManager.write, not Data.write: a long generation that
            // ends while the Mac is locked or asleep can have the protected
            // write refused, and write() retries it (and may return a
            // different URL if it had to fall back).
            return try TempFileManager.shared.write(
                InvisibleWatermark.markIfEnabled(data),
                to: url,
                options: [.atomic, .completeFileProtection]
            )
        }.value
    }

    nonisolated static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Frees the loaded weights. Worth doing: a pipeline holds gigabytes, and
    /// nothing else on the machine can use that memory while it sits idle.
    func unload() async { await engine.unload() }
}

// MARK: - Picture models on another device

/// A picture model another of the person's devices can run — offered in the
/// picture picker as "<name> on <device>" and run there through remote
/// dispatch, with the picture coming back to this conversation.
struct RemotePictureModel: Identifiable, Hashable, Sendable {
    var deviceID: String
    var deviceName: String
    var modelID: String
    var name: String

    static let separator: Character = "\u{1F}"
    static let tagPrefix = "remote:"

    /// The picker tag, stored as the preferred picture model.
    var id: String { Self.tagPrefix + deviceID + "\n" + modelID }

    static func parse(tag: String) -> (deviceID: String, modelID: String)? {
        guard tag.hasPrefix(tagPrefix) else { return nil }
        let parts = tag.dropFirst(tagPrefix.count).split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (parts[0], parts[1])
    }

    /// What this device advertises in its heartbeat.
    static func advertised(_ models: [LocalDiffusionModel]) -> [String] {
        models.map { $0.id + String(separator) + $0.displayName }
    }

    /// Every picture model on the other online devices.
    static func available(on devices: [DeviceInfo], excluding currentDeviceID: String) -> [RemotePictureModel] {
        devices
            .filter { $0.id != currentDeviceID && $0.isOnline }
            .flatMap { device in
                (device.capabilities.availablePictureModels ?? []).compactMap { entry -> RemotePictureModel? in
                    let parts = entry.split(separator: separator, maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { return nil }
                    return RemotePictureModel(deviceID: device.id, deviceName: device.name, modelID: parts[0], name: parts[1])
                }
            }
    }
}

extension LocalDiffusion {
    /// The remote picture model chosen in the picker, if it is still offered
    /// by a device that is online.
    var preferredRemotePictureModel: RemotePictureModel? {
        guard let tag = UserDefaults.standard.string(forKey: Self.preferredModelKey),
              let parsed = RemotePictureModel.parse(tag: tag)
        else { return nil }
        return RemotePictureModel.available(
            on: AriHelpersRegistry.shared.registeredDevices, excluding: DeviceIdentification.deviceID
        ).first { $0.deviceID == parsed.deviceID && $0.modelID == parsed.modelID }
    }
}

// MARK: - Memory tier

/// Snaps the reported physical memory to the size the device is sold with.
enum DeviceMemoryTier {
    /// Every memory size Apple has shipped an iPhone, iPad or Mac with.
    static let tiers: [Double] = [1, 2, 3, 4, 6, 8, 12, 16, 18, 24, 32, 36, 48, 64, 96, 128, 192, 256, 512]

    /// The smallest standard size at or above `gibibytes` — the OS only ever
    /// reports less than what is installed, never more. Past the table,
    /// whole gigabytes rounded up.
    static func marketedGigabytes(gibibytes: Double) -> Double {
        let raw = max(gibibytes, 0)
        // A hair of tolerance so an exact 16.0 reading stays 16, not 18.
        return tiers.first { raw <= $0 + 0.01 } ?? raw.rounded(.up)
    }

    static func marketedGigabytes(physicalBytes: UInt64) -> Double {
        marketedGigabytes(gibibytes: Double(physicalBytes) / 1_073_741_824)
    }
}


/// UI tests only (`-AriStubPictureGenerator`, Debug builds; always off in
/// Release): a generator that walks the
/// same progress path as a real one — steps, previews, ETA — and returns a
/// flat picture, so the chat's picture flow can be driven on a simulator,
/// where Core ML pipelines can't load stand-in models and MLX aborts.
enum UITestPictureStub {
    static var isActive: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-AriStubPictureGenerator")
        #else
        false
        #endif
    }

    static func run(steps: Int, report: DiffusionReporter) async throws -> CGImage {
        let total = max(1, min(steps, 12))
        let picture = try solid(size: 64)
        report.stage(.generating)
        for step in 1...total {
            guard report.shouldContinue() else { throw LocalDiffusionError.cancelled }
            try await Task.sleep(nanoseconds: 450_000_000)
            report.progress(Double(step) / Double(total))
            if step % 3 == 0 { report.preview(picture) }
        }
        return picture
    }

    static func solid(size: Int) throws -> CGImage {
        let bytes = [UInt8](repeating: 0, count: size * size * 3).enumerated().map { index, _ in
            UInt8(truncatingIfNeeded: index % 3 == 0 ? 220 : index % 3 == 1 ? 120 : 160)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: size * 3, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { throw LocalDiffusionError.noImage }
        return image
    }
}
