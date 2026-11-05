//
//  CheckpointPipeline.swift
//  MLXDiffusionKit
//
//  Text to image from a single-file Stable Diffusion checkpoint.
//
//  The checkpoint is read with MLX's safetensors loader, which maps tensors
//  lazily: a weight is read from disk when it is first evaluated, so loading
//  one component at a time keeps the peak close to the size of the networks
//  rather than twice it.
//

import Foundation
import CoreGraphics
import CheckpointKit
import MLX
import MLXNN

public struct CheckpointLoadOptions: Sendable {
    /// Quantize the U-Net's linear layers to this many bits after loading
    /// (8 or 4), or keep float16 when nil. The U-Net is two thirds of an XL
    /// checkpoint; at 8 bits it drops from about 5.1 GB to 2.7 GB.
    public var unetBits: Int?

    public init(unetBits: Int? = nil) {
        self.unetBits = unetBits
    }
}

/// What a generation may do to stay inside a memory budget. The defaults
/// change nothing: every network stays loaded and the VAE decodes the whole
/// picture at once, the fastest way when memory is plentiful.
public struct CheckpointMemoryPolicy: Sendable {
    /// Drop the text encoders once the prompt is encoded (about 1.6 GB for
    /// XL). They are read back from the on-device copy for the next picture.
    public var releaseTextEncodersAfterEncoding: Bool
    /// Drop the U-Net before the VAE decodes. It is read back from the
    /// on-device copy for the next picture; a pipeline loaded from an
    /// original checkpoint can't, and must be loaded again.
    public var releaseUNetBeforeDecode: Bool
    /// Decode in tiles instead of the whole picture at once.
    public var tiling: VAETiling?
    /// MLX's buffer cache, for the duration of the generation. Left alone it
    /// grows to the size of the GPU working set, and none of it is free
    /// memory as far as iOS is concerned.
    public var cacheLimitBytes: Int?
    /// MLX's memory limit for the duration: above it, MLX reclaims its cache
    /// and waits for work in flight before allocating more.
    public var memoryLimitBytes: Int?
    /// What the process can still allocate before the system ends it
    /// (`os_proc_available_memory` on iOS). Asked right before the decode;
    /// when it is short the generation throws `notEnoughMemoryToDecode`
    /// instead of being killed.
    public var availableBytes: (@Sendable () -> Int64)?
    /// Told at every stage boundary ("encoded", "denoised", "decode start"…),
    /// for a memory log.
    public var stageLog: (@Sendable (String) -> Void)?

    public init(
        releaseTextEncodersAfterEncoding: Bool = false,
        releaseUNetBeforeDecode: Bool = false,
        tiling: VAETiling? = nil,
        cacheLimitBytes: Int? = nil,
        memoryLimitBytes: Int? = nil,
        availableBytes: (@Sendable () -> Int64)? = nil,
        stageLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.releaseTextEncodersAfterEncoding = releaseTextEncodersAfterEncoding
        self.releaseUNetBeforeDecode = releaseUNetBeforeDecode
        self.tiling = tiling
        self.cacheLimitBytes = cacheLimitBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.availableBytes = availableBytes
        self.stageLog = stageLog
    }

    public static let unconstrained = CheckpointMemoryPolicy()

    /// The phone's: hold one network at a time where possible, decode in
    /// tiles, keep MLX's cache small and stay inside `budgetBytes`.
    public static func constrained(
        budgetBytes: Int?, availableBytes: (@Sendable () -> Int64)?, stageLog: (@Sendable (String) -> Void)? = nil
    ) -> CheckpointMemoryPolicy {
        CheckpointMemoryPolicy(
            releaseTextEncodersAfterEncoding: true,
            releaseUNetBeforeDecode: true,
            tiling: .standard,
            cacheLimitBytes: 128 << 20,
            memoryLimitBytes: budgetBytes,
            availableBytes: availableBytes,
            stageLog: stageLog
        )
    }
}

public struct CheckpointGenerationParameters: Sendable {
    public var prompt: String
    public var negativePrompt: String
    public var width: Int
    public var height: Int
    public var steps: Int
    public var guidance: Float
    public var seed: UInt64
    public var sampler: DiffusionSampler

    public init(
        prompt: String, negativePrompt: String = "", width: Int, height: Int,
        steps: Int, guidance: Float, seed: UInt64, sampler: DiffusionSampler = .dpmPlusPlus2MKarras
    ) {
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.steps = steps
        self.guidance = guidance
        self.seed = seed
        self.sampler = sampler
    }
}

public enum CheckpointPipelineError: LocalizedError, Equatable {
    case unsupportedDevice
    case missingWeights(CheckpointComponent, [String])
    case invalidSize(Int, Int)
    case cancelled
    case blankImage
    case notEnoughMemoryToDecode(needed: Int64, available: Int64)
    case networksReleased

    public var errorDescription: String? {
        switch self {
        case .unsupportedDevice:
            return "This device can't run MLX image generation."
        case .missingWeights(let component, let names):
            let sample = names.prefix(3).joined(separator: ", ")
            return "The checkpoint's \(component.rawValue) is missing \(names.count) weights (\(sample)…)."
        case .invalidSize(let width, let height):
            return "\(width)×\(height) isn't a size this model can make; use multiples of 64."
        case .cancelled:
            return "Generation was cancelled."
        case .blankImage:
            return "The model produced an empty picture."
        case .notEnoughMemoryToDecode(let needed, let available):
            let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .memory)
            let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .memory)
            return "Not enough free memory to finish the picture: it needs about \(neededText) and \(availableText) is free."
        case .networksReleased:
            return "The model was unloaded to save memory; load it again."
        }
    }
}

/// Loaded networks for one checkpoint. Not thread-safe: own it from one
/// actor or queue.
public final class CheckpointPipeline: @unchecked Sendable {

    /// MLX aborts the process when it is touched in the iOS Simulator.
    public static var isSupported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    public let checkpoint: CheckpointDescription
    // Optional so a memory policy can drop them between uses; see
    // `CheckpointMemoryPolicy`. A compact cache reads them back on demand.
    private(set) var unet: UNetModel?
    private(set) var textEncoder: CLIPTextModel?
    private(set) var textEncoder2: CLIPTextModel?
    let autoencoder: Autoencoder
    /// The on-device copy this was loaded from: released networks are read
    /// back from it.
    private let compactCacheURL: URL?
    private let compactBits: Int
    let tokenizer: CLIPTokenizer
    let schedule = NoiseSchedule()
    let modelDType: DType = .float16

    /// Loads every network from the checkpoint. Takes tens of seconds for XL.
    public init(
        checkpointAt url: URL,
        checkpoint: CheckpointDescription,
        options: CheckpointLoadOptions = .init(),
        progress: (Double) -> Void = { _ in }
    ) throws {
        guard Self.isSupported else { throw CheckpointPipelineError.unsupportedDevice }
        self.checkpoint = checkpoint
        self.compactCacheURL = nil
        self.compactBits = options.unetBits ?? 16
        let family = checkpoint.family
        self.tokenizer = try CLIPTokenizer.bundled()

        progress(0)
        var buckets: [CheckpointComponent: [(String, MLXArray)]] = [:]
        do {
            let arrays = try loadArrays(url: url)
            for (key, value) in arrays {
                for mapped in CheckpointKeyMap.map(key, family: family) {
                    var tensor = value
                    switch mapped.transform {
                    case .none: break
                    case .squeeze: tensor = tensor.squeezed()
                    case .splitQKV(let index): tensor = split(tensor, parts: 3, axis: 0)[index]
                    case .transpose: tensor = tensor.transposed()
                    }
                    buckets[mapped.component, default: []].append((mapped.key, tensor))
                }
            }
        }

        let unet = UNetModel(configuration: FamilyConfiguration.unet(family))
        try Self.load(unet, from: buckets[.unet] ?? [], component: .unet, dtype: modelDType, remap: unetRemap)
        buckets[.unet] = nil
        if let bits = options.unetBits {
            quantize(model: unet, groupSize: 64, bits: bits, filter: { _, module in module is Linear })
        }
        eval(unet)
        self.unet = unet
        progress(0.7)

        let textEncoder: CLIPTextModel
        switch family {
        case .sdxl, .sd15:
            textEncoder = CLIPTextModel(configuration: FamilyConfiguration.clipL)
        case .sd2:
            textEncoder = CLIPTextModel(configuration: FamilyConfiguration.clipH)
        }
        try Self.load(textEncoder, from: buckets[.textEncoder] ?? [], component: .textEncoder, dtype: modelDType, remap: clipRemap)
        buckets[.textEncoder] = nil
        eval(textEncoder)
        self.textEncoder = textEncoder

        if family == .sdxl {
            let second = CLIPTextModel(configuration: FamilyConfiguration.clipG)
            try Self.load(second, from: buckets[.textEncoder2] ?? [], component: .textEncoder2, dtype: modelDType, remap: clipRemap)
            buckets[.textEncoder2] = nil
            eval(second)
            self.textEncoder2 = second
        } else {
            self.textEncoder2 = nil
        }
        progress(0.9)

        // The VAE runs in bfloat16. XL's VAE overflows float16 at its larger
        // activations and decodes to black (or NaN) — the reason a separate
        // "fp16-fix" VAE exists — and bfloat16 has float32's range. Float32
        // would be safe too, but a 1024-pixel decode then needs about 10 GB
        // on top of the weights; bfloat16 halves that, which is the
        // difference on a 16 GB Mac.
        let autoencoder = Autoencoder(configuration: FamilyConfiguration.autoencoder(family))
        try Self.load(autoencoder, from: buckets[.vae] ?? [], component: .vae, dtype: .bfloat16, remap: vaeRemap)
        buckets[.vae] = nil
        eval(autoencoder)
        self.autoencoder = autoencoder
        progress(1)
    }

    // MARK: Compact cache

    /// Builds the networks from a single-file checkpoint with the U-Net
    /// quantized to `bits`, and writes them to `destination` as one
    /// safetensors file in this network's own layout — the "on-device copy"
    /// an iPhone runs, about half the size of the original. Peak memory is
    /// close to the compact size: tensors are read lazily and quantized as
    /// they are evaluated.
    public static func writeCompactCache(
        from url: URL,
        checkpoint: CheckpointDescription,
        bits: Int = 4,
        to destination: URL,
        progress: (Double) -> Void = { _ in }
    ) throws {
        let pipeline = try CheckpointPipeline(
            checkpointAt: url, checkpoint: checkpoint,
            options: CheckpointLoadOptions(unetBits: bits),
            progress: { progress($0 * 0.85) }
        )
        var arrays: [String: MLXArray] = [:]
        func add(_ prefix: String, _ module: Module) {
            for (key, value) in module.parameters().flattened() { arrays[prefix + key] = value }
        }
        add("unet.", pipeline.unet!)
        add("te.", pipeline.textEncoder!)
        if let second = pipeline.textEncoder2 { add("te2.", second) }
        add("vae.", pipeline.autoencoder)
        let metadata = CompactCacheInfo(family: checkpoint.family, prediction: checkpoint.prediction, unetBits: bits).metadata
        try save(arrays: arrays, metadata: metadata, url: destination)
        progress(1)
    }

    /// Loads a compact cache written by `writeCompactCache`.
    public init(compactCacheAt url: URL, progress: (Double) -> Void = { _ in }) throws {
        guard Self.isSupported else { throw CheckpointPipelineError.unsupportedDevice }
        guard let info = CompactCacheInfo.read(fileAt: url) else {
            throw CheckpointPipelineError.missingWeights(.unet, ["ari cache metadata"])
        }
        let family = info.family
        self.checkpoint = CheckpointDescription(
            family: family, prediction: info.prediction, unetDType: "Q\(info.unetBits)",
            parameterCount: 0, fileSize: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        )
        self.tokenizer = try CLIPTokenizer.bundled()
        self.compactCacheURL = url
        self.compactBits = info.unetBits

        progress(0)
        // The arrays are lazy: each network reads only its own tensors.
        let (arrays, _) = try loadArraysAndMetadata(url: url)
        self.unet = try Self.compactUNet(arrays, family: family, bits: info.unetBits)
        progress(0.6)
        let encoders = try Self.compactTextEncoders(arrays, family: family)
        self.textEncoder = encoders.0
        self.textEncoder2 = encoders.1
        let autoencoder = Autoencoder(configuration: FamilyConfiguration.autoencoder(family))
        try Self.fill(autoencoder, Self.part(arrays, "vae."), .vae)
        self.autoencoder = autoencoder
        progress(1)
    }

    private static func part(_ arrays: [String: MLXArray], _ prefix: String) -> [String: MLXArray] {
        var out: [String: MLXArray] = [:]
        for (key, value) in arrays where key.hasPrefix(prefix) { out[String(key.dropFirst(prefix.count))] = value }
        return out
    }

    private static func fill(_ model: Module, _ weights: [String: MLXArray], _ component: CheckpointComponent) throws {
        let expected = Set(model.parameters().flattened().map(\.0))
        let missing = expected.subtracting(weights.keys).sorted()
        guard missing.isEmpty else { throw CheckpointPipelineError.missingWeights(component, missing) }
        try model.update(parameters: ModuleParameters.unflattened(weights.filter { expected.contains($0.key) }), verify: [.shapeMismatch])
        eval(model)
    }

    private static func compactUNet(_ arrays: [String: MLXArray], family: CheckpointFamily, bits: Int) throws -> UNetModel {
        let unet = UNetModel(configuration: FamilyConfiguration.unet(family))
        quantize(model: unet, groupSize: 64, bits: bits, filter: { _, module in module is Linear })
        try fill(unet, part(arrays, "unet."), .unet)
        return unet
    }

    private static func compactTextEncoders(_ arrays: [String: MLXArray], family: CheckpointFamily) throws -> (CLIPTextModel, CLIPTextModel?) {
        let first = CLIPTextModel(configuration: family == .sd2 ? FamilyConfiguration.clipH : FamilyConfiguration.clipL)
        try fill(first, part(arrays, "te."), .textEncoder)
        guard family == .sdxl else { return (first, nil) }
        let second = CLIPTextModel(configuration: FamilyConfiguration.clipG)
        try fill(second, part(arrays, "te2."), .textEncoder2)
        return (first, second)
    }

    // MARK: Releasing networks

    /// Whether `generate` can run without loading anything again.
    public var isFullyLoaded: Bool { unet != nil && textEncoder != nil }

    /// Whether released networks can be read back (only from a compact cache).
    public var canReloadReleasedNetworks: Bool { compactCacheURL != nil }

    /// Drops the U-Net and text encoders, keeping the VAE. Their memory
    /// returns to MLX's cache; clear it to hand it back to the system.
    public func releaseDenoiser() {
        unet = nil
        releaseTextEncoders()
    }

    public func releaseTextEncoders() {
        textEncoder = nil
        textEncoder2 = nil
    }

    /// Reads the text encoders back from the compact cache.
    func reloadTextEncoders() throws {
        guard textEncoder == nil else { return }
        guard let url = compactCacheURL else { throw CheckpointPipelineError.networksReleased }
        let (arrays, _) = try loadArraysAndMetadata(url: url)
        let encoders = try Self.compactTextEncoders(arrays, family: checkpoint.family)
        textEncoder = encoders.0
        textEncoder2 = encoders.1
    }

    /// Reads the U-Net back from the compact cache.
    func reloadUNet() throws {
        guard unet == nil else { return }
        guard let url = compactCacheURL else { throw CheckpointPipelineError.networksReleased }
        let (arrays, _) = try loadArraysAndMetadata(url: url)
        unet = try Self.compactUNet(arrays, family: checkpoint.family, bits: compactBits)
    }

    static func load(
        _ model: Module,
        from tensors: [(String, MLXArray)],
        component: CheckpointComponent,
        dtype: DType,
        remap: (String, MLXArray) -> [(String, MLXArray)]
    ) throws {
        let weights = tensors.flatMap { remap($0.0, $0.1.asType(dtype)) }
        let expected = Set(model.parameters().flattened().map(\.0))
        let provided = Set(weights.map(\.0))
        let missing = expected.subtracting(provided).sorted()
        guard missing.isEmpty else { throw CheckpointPipelineError.missingWeights(component, missing) }
        // Shapes are checked by `update` per parameter; extra names (the VAE
        // encoder of a decoder-only use, EMA leftovers) are ignored.
        let wanted = weights.filter { expected.contains($0.0) }
        try model.update(parameters: ModuleParameters.unflattened(wanted), verify: [.shapeMismatch])
    }

    // MARK: Text

    struct Conditioning {
        /// [batch, chunks × 77, context]: positive first, then negative when
        /// guided. One 77-position window per `CLIPTokenizer.chunkLength`
        /// prompt tokens, so a long prompt is read in full.
        var context: MLXArray
        /// SDXL only: pooled CLIP-G and the size/crop ids.
        var textTime: (MLXArray, MLXArray)?
    }

    func encode(prompt: String, negative: String, guided: Bool, width: Int, height: Int) -> Conditioning {
        let texts = guided ? [prompt, negative] : [prompt]
        // Tokenize once; the two SDXL encoders only differ in padding.
        let bodies = texts.map { tokenizer.promptChunks($0) }
        // Both sides of a guided batch need the same context length, so the
        // shorter prompt is padded out with empty windows.
        let chunks = bodies.map(\.count).max() ?? 1
        let window = CLIPTokenizer.maximumLength

        func batch(_ padding: CLIPTokenizer.Padding) -> (MLXArray, MLXArray) {
            let rows: [[Int32]] = bodies.flatMap { body in
                (0 ..< chunks).map { tokenizer.window($0 < body.count ? body[$0] : [], padding: padding) }
            }
            let ids = MLXArray(rows.flatMap { $0 }).reshaped(rows.count, window)
            let ends = MLXArray(rows.map { Int32(CLIPTokenizer.endIndex(of: $0)) })
            return (ids, ends)
        }
        /// [texts × chunks, 77, D] → [texts, chunks × 77, D]: each text's
        /// windows laid end to end along the sequence axis.
        func joined(_ x: MLXArray) -> MLXArray {
            x.reshaped(texts.count, chunks * window, x.dim(-1))
        }
        /// The pooled vector is the FIRST window's (as Automatic1111 does):
        /// it summarises the prompt's opening, and the U-Net is conditioned
        /// on one pooled vector per image.
        func firstWindow(_ pooled: MLXArray) -> MLXArray {
            pooled.reshaped(texts.count, chunks, pooled.dim(-1))[0..., 0]
        }

        switch checkpoint.family {
        case .sdxl:
            let (ids1, ends1) = batch(.endToken)
            let (ids2, ends2) = batch(.zero)
            let first = textEncoder!(ids1, endIndices: ends1)
            let second = textEncoder2!(ids2, endIndices: ends2)
            // Both from the penultimate layer, without the final norm.
            let context = concatenated(
                [joined(first.hiddenStates[first.hiddenStates.count - 2]),
                 joined(second.hiddenStates[second.hiddenStates.count - 2])],
                axis: -1
            )
            let pooled = firstWindow(second.pooledOutput)
            let ids: [Float] = [Float(height), Float(width), 0, 0, Float(height), Float(width)]
            let timeIds = repeated(MLXArray(ids).reshaped(1, 6), count: texts.count, axis: 0)
            return Conditioning(context: context, textTime: (pooled, timeIds))
        case .sd15:
            let (ids, ends) = batch(.endToken)
            return Conditioning(context: joined(textEncoder!(ids, endIndices: ends).lastHiddenState), textTime: nil)
        case .sd2:
            let (ids, ends) = batch(.zero)
            return Conditioning(context: joined(textEncoder!(ids, endIndices: ends).lastHiddenState), textTime: nil)
        }
    }

    // MARK: Generating

    /// Generates one picture. `onStep(done, total)` is called after every
    /// denoising step; returning false cancels. `onPreview` receives a
    /// one-eighth-size picture of the current estimate every `previewEvery`
    /// steps — a linear projection of the latent, not the VAE, so it costs
    /// next to nothing. `onDecode` is called as the VAE starts, and
    /// `shouldContinue` between decode tiles.
    public func generate(
        _ parameters: CheckpointGenerationParameters,
        memory policy: CheckpointMemoryPolicy = .unconstrained,
        previewEvery: Int = 2,
        onPreview: ((Int, CGImage) -> Void)? = nil,
        onDecode: () -> Void = {},
        shouldContinue: () -> Bool = { true },
        onStep: (Int, Int) -> Bool = { _, _ in true }
    ) throws -> CGImage {
        let width = parameters.width
        let height = parameters.height
        guard width >= 256, height >= 256, width <= 2048, height <= 2048,
              width % 64 == 0, height % 64 == 0
        else { throw CheckpointPipelineError.invalidSize(width, height) }

        let previousCacheLimit = policy.cacheLimitBytes.map { limit in
            let previous = Memory.cacheLimit
            Memory.cacheLimit = limit
            return previous
        }
        let previousMemoryLimit = policy.memoryLimitBytes.map { limit in
            let previous = Memory.memoryLimit
            Memory.memoryLimit = limit
            return previous
        }
        defer {
            if let previousCacheLimit { Memory.cacheLimit = previousCacheLimit }
            if let previousMemoryLimit { Memory.memoryLimit = previousMemoryLimit }
        }

        // Denoising in its own scope, so the conditioning and the sampler's
        // history are gone before the VAE allocates.
        let latent = try denoise(parameters, policy: policy, previewEvery: previewEvery, onPreview: onPreview, onStep: onStep)

        policy.stageLog?("denoised")
        if policy.releaseUNetBeforeDecode { releaseDenoiser() }
        Memory.clearCache()
        policy.stageLog?("before decode (U-Net \(unet == nil ? "released" : "kept"))")
        if let available = policy.availableBytes {
            let needed = Self.decodeBytes(width: width, height: height, tiling: policy.tiling)
            let free = available()
            guard free >= needed else {
                throw CheckpointPipelineError.notEnoughMemoryToDecode(needed: needed, available: free)
            }
        }
        guard shouldContinue() else { throw CheckpointPipelineError.cancelled }
        onDecode()
        let image = try decode(latent, tiling: policy.tiling, shouldContinue: shouldContinue)
        policy.stageLog?("decoded (\(policy.tiling == nil ? "whole" : "tiled"))")
        Memory.clearCache()
        return image
    }

    /// The denoising loop; returns the final latent ([1, h/8, w/8, 4], float32).
    func denoise(
        _ parameters: CheckpointGenerationParameters,
        policy: CheckpointMemoryPolicy,
        previewEvery: Int,
        onPreview: ((Int, CGImage) -> Void)?,
        onStep: (Int, Int) -> Bool
    ) throws -> MLXArray {
        let width = parameters.width
        let height = parameters.height
        let steps = max(1, parameters.steps)
        let guided = parameters.guidance > 1

        policy.stageLog?("start")
        try reloadTextEncoders()
        let conditioning = encode(
            prompt: parameters.prompt, negative: parameters.negativePrompt,
            guided: guided, width: width, height: height
        )
        eval(conditioning.context)
        if let textTime = conditioning.textTime { eval(textTime.0, textTime.1) }
        policy.stageLog?("encoded")
        if policy.releaseTextEncodersAfterEncoding {
            releaseTextEncoders()
            Memory.clearCache()
        }
        try reloadUNet()
        policy.stageLog?("U-Net ready")
        guard let unet else { throw CheckpointPipelineError.networksReleased }

        let sigmas = schedule.sigmas(for: parameters.sampler, steps: steps)
        let key = MLXRandom.key(parameters.seed)
        var x = MLXRandom.normal([1, height / 8, width / 8, 4], key: key) * Float(sigmas[0])
        eval(x)

        var previousDenoised: MLXArray?
        for index in 0..<steps {
            let sigma = sigmas[index]
            let input = (x * Float(DiffusionStep.inputScale(sigma: sigma))).asType(modelDType)
            let unetInput = guided ? concatenated([input, input], axis: 0) : input
            let timestep = MLXArray(Array(repeating: Float(schedule.timestep(forSigma: sigma)), count: unetInput.dim(0)))
            var prediction = unet(
                unetInput, timestep: timestep, encoderX: conditioning.context,
                textTime: conditioning.textTime
            ).asType(.float32)
            if guided {
                let parts = split(prediction, parts: 2, axis: 0)
                prediction = parts[1] + parameters.guidance * (parts[0] - parts[1])
            }
            let coefficients = DiffusionStep.denoisingCoefficients(sigma: sigma, prediction: checkpoint.prediction)
            let denoised = x * Float(coefficients.skip) + prediction * Float(coefficients.out)
            let update = DiffusionStep.update(
                sampler: parameters.sampler, sigma: sigma, nextSigma: sigmas[index + 1],
                previousSigma: index > 0 ? sigmas[index - 1] : nil
            )
            var next = x * Float(update.a) + denoised * Float(update.b)
            if update.c != 0, let previousDenoised {
                next = next + previousDenoised * Float(update.c)
            }
            x = next
            eval(x, denoised)
            previousDenoised = denoised
            if let onPreview, previewEvery > 0, (index + 1) % previewEvery == 0, index + 1 < steps,
               let preview = Self.preview(of: denoised, family: checkpoint.family) {
                onPreview(index + 1, preview)
            }
            if index == 0 { policy.stageLog?("first step") }
            if !onStep(index + 1, steps) { throw CheckpointPipelineError.cancelled }
        }
        return x
    }

    /// Latent → picture, whole or in tiles.
    func decode(_ latent: MLXArray, tiling: VAETiling?, shouldContinue: () -> Bool = { true }) throws -> CGImage {
        if let tiling {
            let rgb = try autoencoder.decodeTiled(latent.asType(.bfloat16), tiling: tiling, shouldContinue: shouldContinue)
            return try Self.cgImage(rgb: rgb.bytes, width: rgb.width, height: rgb.height, requireContent: true)
        }
        var pixels = autoencoder.decode(latent.asType(.bfloat16)).asType(.float32)
        pixels = clip((pixels + 1) / 2, min: 0, max: 1)
        pixels = (pixels * 255).round().asType(.uint8)
        eval(pixels)
        return try Self.cgImage(from: pixels[0])
    }

    /// What the decode needs on top of what is already allocated, from
    /// the process footprint measured on the Mac with the on-device copy
    /// (DecodeMemoryLiveTests): whole-picture decodes rose by 1.4, 3.0 and
    /// 4.8 GB at 512, 768 and 1024 pixels, tiled ones by at most 0.5, 0.7
    /// and 1.2 GB. A margin for the picture's own buffers is added.
    public static func decodeBytes(width: Int, height: Int, tiling: VAETiling?) -> Int64 {
        let megapixels = Double(width * height) / 1_048_576
        let gigabytes = tiling != nil ? megapixels * 1.2 + 0.25 : megapixels * 5.5
        let bytes = gigabytes * 1_073_741_824
        return Int64(bytes) + (256 << 20)
    }

    /// The latent's linear colour projection as a small CGImage.
    static func preview(of latent: MLXArray, family: CheckpointFamily) -> CGImage? {
        let height = latent.dim(1)
        let width = latent.dim(2)
        let values = latent[0].asType(.float32).asArray(Float.self)
        let rgb = LatentPreview.rgb(latent: values, width: width, height: height, family: family)
        return try? cgImage(rgb: rgb, width: width, height: height, requireContent: false)
    }

    /// [height, width, 3] uint8 → CGImage.
    static func cgImage(from pixels: MLXArray) throws -> CGImage {
        let height = pixels.dim(0)
        let width = pixels.dim(1)
        return try cgImage(rgb: pixels.asArray(UInt8.self), width: width, height: height, requireContent: true)
    }

    static func cgImage(rgb bytes: [UInt8], width: Int, height: Int, requireContent: Bool) throws -> CGImage {
        if requireContent {
            guard bytes.contains(where: { $0 > 2 }) else { throw CheckpointPipelineError.blankImage }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: width * 3, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { throw CheckpointPipelineError.blankImage }
        return image
    }
}
