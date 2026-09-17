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

import Foundation
import CoreGraphics
import CoreML
import StableDiffusionKit
import Hub

/// A set of Core ML weights for on-device generation.
struct LocalDiffusionModel: Identifiable, Sendable, Equatable {
    var id: String
    var displayName: String
    /// What it is good for and what it costs, in the user's terms.
    var summary: String
    /// The Hugging Face repository holding the compiled resources.
    var repository: String
    /// Which variant inside the repository. `split_einsum` is the one that runs
    /// on the Neural Engine; `original` is faster on the GPU of a Mac with one
    /// worth using.
    var variant: String
    /// Path inside the repository holding the compiled resources.
    ///
    /// Stored rather than derived from the variant, because the repositories
    /// don't agree: 2.1 keeps them at `split_einsum/compiled`, while XL has no
    /// variant folder at all and puts `compiled` at the top. A formula would
    /// have been right for one of them and silently downloaded nothing for the
    /// other.
    var resourcePath: String
    var approximateGigabytes: Double
    var nativeSize: Int
    var licence: String

    var sourcePage: URL { URL(string: "https://huggingface.co/\(repository)")! }
}

enum LocalDiffusionCatalog {

    /// Small, quick, and the most forgiving about prompts of the three.
    static let sd21 = LocalDiffusionModel(
        id: "sd-2-1-base",
        displayName: "Stable Diffusion 2.1",
        summary: "512-pixel pictures in a few seconds. About 2.5 GB.",
        repository: "apple/coreml-stable-diffusion-2-1-base",
        variant: "split_einsum",
        resourcePath: "split_einsum/compiled",
        approximateGigabytes: 2.5,
        nativeSize: 512,
        licence: "CreativeML Open RAIL++-M"
    )

    /// Better pictures, considerably more of everything else.
    static let sdxl = LocalDiffusionModel(
        id: "sdxl-base",
        displayName: "Stable Diffusion XL",
        summary: "1024-pixel pictures, slower, and about 6 GB.",
        repository: "apple/coreml-stable-diffusion-xl-base",
        variant: "original",
        resourcePath: "compiled",
        approximateGigabytes: 6,
        nativeSize: 1024,
        licence: "CreativeML Open RAIL++-M"
    )

    static let all: [LocalDiffusionModel] = [sd21, sdxl]

    static func model(id: String) -> LocalDiffusionModel? { all.first { $0.id == id } }
}

enum LocalDiffusionError: LocalizedError {
    case notInstalled(String)
    case pipelineFailed(String)
    case noImage

    var errorDescription: String? {
        switch self {
        case .notInstalled(let name):
            return "\(name) isn't downloaded yet."
        case .pipelineFailed(let detail):
            return "On-device generation failed: \(detail)"
        case .noImage:
            return "The pipeline finished without producing a picture."
        }
    }
}

/// Runs Stable Diffusion inside Ari.
@MainActor
final class LocalDiffusion: ObservableObject {

    static let shared = LocalDiffusion()

    @Published private(set) var stage: String?
    @Published private(set) var progress: Double?

    private var loaded: (id: String, pipeline: StableDiffusionPipeline)?

    private init() {}

    private var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ari/DiffusionModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func location(of model: LocalDiffusionModel) -> URL {
        directory.appendingPathComponent(model.id, isDirectory: true)
    }

    /// A model is present when its compiled resources are, which is what the
    /// pipeline actually needs — a folder that exists but holds half a download
    /// would otherwise read as installed.
    func isInstalled(_ model: LocalDiffusionModel) -> Bool {
        let root = location(of: model)
        let required = ["TextEncoder.mlmodelc", "Unet.mlmodelc", "VAEDecoder.mlmodelc", "vocab.json"]
        return required.allSatisfy {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }
    }

    func diskUsage(of model: LocalDiffusionModel) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: location(of: model), includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total = 0
        for case let item as URL in enumerator {
            total += (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    func remove(_ model: LocalDiffusionModel) {
        if loaded?.id == model.id { loaded = nil }
        try? FileManager.default.removeItem(at: location(of: model))
    }

    // MARK: Downloading

    /// Fetches the compiled resources for a model.
    ///
    /// Apple publishes each variant in its own folder inside the repository, so
    /// only that folder is pulled — asking for the whole repository would drag
    /// down every variant and multiply a 2.5 GB download by four.
    func install(_ model: LocalDiffusionModel) async throws {
        if isInstalled(model) { return }

        stage = String(localized: "Downloading \(model.displayName)")
        progress = 0
        defer { stage = nil; progress = nil }

        let destination = location(of: model)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let hub = HubApi(downloadBase: destination)
        let repo = Hub.Repo(id: model.repository)
        do {
            let downloaded = try await hub.snapshot(
                from: repo, matching: ["\(model.resourcePath)/*"]
            ) { fraction in
                Task { @MainActor in self.progress = fraction.fractionCompleted }
            }
            // The resources land under the variant folder; the pipeline wants
            // them at the top of the model's own directory.
            let variantFolder = downloaded.appendingPathComponent(model.resourcePath)
            if FileManager.default.fileExists(atPath: variantFolder.path) {
                for item in try FileManager.default.contentsOfDirectory(
                    at: variantFolder, includingPropertiesForKeys: nil
                ) {
                    let target = destination.appendingPathComponent(item.lastPathComponent)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: item, to: target)
                }
                // Everything the download left behind: the repository's own
                // wrapper folder, and Hub's `models/<owner>/<repo>` tree with
                // its .cache of per-file metadata. Small, but it is the sort of
                // residue that makes a model look installed twice and makes
                // "how much is this taking up" answer wrongly.
                try? FileManager.default.removeItem(at: downloaded)
                var prune = downloaded.deletingLastPathComponent()
                while prune.path.hasPrefix(destination.path), prune.path != destination.path {
                    let remaining = (try? FileManager.default.contentsOfDirectory(
                        atPath: prune.path
                    )) ?? []
                    guard remaining.isEmpty else { break }
                    try? FileManager.default.removeItem(at: prune)
                    prune = prune.deletingLastPathComponent()
                }
            }
        } catch {
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }

        guard isInstalled(model) else {
            throw LocalDiffusionError.notInstalled(model.displayName)
        }
    }

    // MARK: Generating

    func generate(
        prompt: String,
        negativePrompt: String = "",
        model: LocalDiffusionModel = LocalDiffusionCatalog.sd21,
        steps: Int = 20,
        guidance: Float = 7.5,
        seed: UInt32? = nil
    ) async throws -> CGImage {
        guard isInstalled(model) else {
            throw LocalDiffusionError.notInstalled(model.displayName)
        }

        stage = String(localized: "Loading \(model.displayName)")
        progress = nil
        defer { stage = nil; progress = nil }

        let pipeline: StableDiffusionPipeline
        if let loaded, loaded.id == model.id {
            pipeline = loaded.pipeline
        } else {
            let configuration = MLModelConfiguration()
            // split_einsum is converted for the Neural Engine; the original
            // attention wants the GPU. Using the wrong one is not an error,
            // just markedly slower, so the choice follows the variant.
            configuration.computeUnits = model.variant == "split_einsum"
                ? .cpuAndNeuralEngine
                : .cpuAndGPU
            do {
                pipeline = try StableDiffusionPipeline(
                    resourcesAt: location(of: model),
                    controlNet: [],
                    configuration: configuration,
                    reduceMemory: true
                )
                try pipeline.loadResources()
            } catch {
                throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
            }
            loaded = (model.id, pipeline)
        }

        var parameters = StableDiffusionPipeline.Configuration(prompt: prompt)
        parameters.negativePrompt = negativePrompt
        parameters.stepCount = steps
        parameters.guidanceScale = guidance
        parameters.seed = seed ?? UInt32.random(in: 0...UInt32.max)
        parameters.disableSafety = false

        stage = String(localized: "Generating")
        let images: [CGImage?]
        do {
            images = try pipeline.generateImages(configuration: parameters) { update in
                Task { @MainActor in
                    self.progress = Double(update.step) / Double(max(1, update.stepCount))
                }
                return true
            }
        } catch {
            throw LocalDiffusionError.pipelineFailed(error.localizedDescription)
        }

        guard let image = images.compactMap({ $0 }).first else {
            throw LocalDiffusionError.noImage
        }
        return image
    }

    /// Frees the loaded weights. Worth doing: a pipeline holds gigabytes, and
    /// nothing else on the machine can use that memory while it sits idle.
    func unload() { loaded = nil }
}
