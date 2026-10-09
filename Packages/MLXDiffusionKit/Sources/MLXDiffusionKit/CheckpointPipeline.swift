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
    let unet: UNetModel
    let textEncoder: CLIPTextModel
    let textEncoder2: CLIPTextModel?
    let autoencoder: Autoencoder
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
        add("unet.", pipeline.unet)
        add("te.", pipeline.textEncoder)
        if let second = pipeline.textEncoder2 { add("te2.", second) }
        add("vae.", pipeline.autoencoder)
        let metadata = CompactCacheInfo(family: checkpoint.family, prediction: checkpoint.prediction, unetBits: bits).metadata
        try save(arrays: arrays, metadata: metadata, url: destination)
        progress(1)
    }

    /// Loads a compact cache written by `writeCompactCache`.
    public init(compactCacheAt url: URL, progress: (Double) -> Void = { _ in }) throws {
        guard Self.isSupported else { throw CheckpointPipelineError.unsupportedDevice }
        let (arrays, metadata) = try loadArraysAndMetadata(url: url)
        guard let info = CompactCacheInfo(metadata: metadata) else {
            throw CheckpointPipelineError.missingWeights(.unet, ["ari cache metadata"])
        }
        let family = info.family
        self.checkpoint = CheckpointDescription(
            family: family, prediction: info.prediction, unetDType: "Q\(info.unetBits)",
            parameterCount: 0, fileSize: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        )
        self.tokenizer = try CLIPTokenizer.bundled()

        func part(_ prefix: String) -> [String: MLXArray] {
            var out: [String: MLXArray] = [:]
            for (key, value) in arrays where key.hasPrefix(prefix) { out[String(key.dropFirst(prefix.count))] = value }
            return out
        }
        func fill(_ model: Module, _ weights: [String: MLXArray], _ component: CheckpointComponent) throws {
            let expected = Set(model.parameters().flattened().map(\.0))
            let missing = expected.subtracting(weights.keys).sorted()
            guard missing.isEmpty else { throw CheckpointPipelineError.missingWeights(component, missing) }
            try model.update(parameters: ModuleParameters.unflattened(weights.filter { expected.contains($0.key) }), verify: [.shapeMismatch])
            eval(model)
        }

        progress(0)
        let unet = UNetModel(configuration: FamilyConfiguration.unet(family))
        quantize(model: unet, groupSize: 64, bits: info.unetBits, filter: { _, module in module is Linear })
        try fill(unet, part("unet."), .unet)
        self.unet = unet
        progress(0.6)

        let textEncoder = CLIPTextModel(configuration: family == .sd2 ? FamilyConfiguration.clipH : FamilyConfiguration.clipL)
        try fill(textEncoder, part("te."), .textEncoder)
        self.textEncoder = textEncoder
        if family == .sdxl {
            let second = CLIPTextModel(configuration: FamilyConfiguration.clipG)
            try fill(second, part("te2."), .textEncoder2)
            self.textEncoder2 = second
        } else {
            self.textEncoder2 = nil
        }
        let autoencoder = Autoencoder(configuration: FamilyConfiguration.autoencoder(family))
        try fill(autoencoder, part("vae."), .vae)
        self.autoencoder = autoencoder
        progress(1)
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
        /// [batch, 77, context]: positive first, then negative when guided.
        var context: MLXArray
        /// SDXL only: pooled CLIP-G and the size/crop ids.
        var textTime: (MLXArray, MLXArray)?
    }

    func encode(prompt: String, negative: String, guided: Bool, width: Int, height: Int) -> Conditioning {
        let texts = guided ? [prompt, negative] : [prompt]
        func batch(_ padding: CLIPTokenizer.Padding) -> (MLXArray, MLXArray) {
            let rows = texts.map { tokenizer.tokenize($0, padding: padding) }
            let ids = MLXArray(rows.flatMap { $0 }).reshaped(rows.count, CLIPTokenizer.maximumLength)
            let ends = MLXArray(rows.map { Int32(CLIPTokenizer.endIndex(of: $0)) })
            return (ids, ends)
        }

        switch checkpoint.family {
        case .sdxl:
            let (ids1, ends1) = batch(.endToken)
            let (ids2, ends2) = batch(.zero)
            let first = textEncoder(ids1, endIndices: ends1)
            let second = textEncoder2!(ids2, endIndices: ends2)
            // Both from the penultimate layer, without the final norm.
            let context = concatenated(
                [first.hiddenStates[first.hiddenStates.count - 2],
                 second.hiddenStates[second.hiddenStates.count - 2]],
                axis: -1
            )
            let pooled = second.pooledOutput
            let ids: [Float] = [Float(height), Float(width), 0, 0, Float(height), Float(width)]
            let timeIds = repeated(MLXArray(ids).reshaped(1, 6), count: texts.count, axis: 0)
            return Conditioning(context: context, textTime: (pooled, timeIds))
        case .sd15:
            let (ids, ends) = batch(.endToken)
            return Conditioning(context: textEncoder(ids, endIndices: ends).lastHiddenState, textTime: nil)
        case .sd2:
            let (ids, ends) = batch(.zero)
            return Conditioning(context: textEncoder(ids, endIndices: ends).lastHiddenState, textTime: nil)
        }
    }

    // MARK: Generating

    /// Generates one picture. `onStep(done, total)` is called after every
    /// denoising step; returning false cancels. `onPreview` receives a
    /// one-eighth-size picture of the current estimate every `previewEvery`
    /// steps — a linear projection of the latent, not the VAE, so it costs
    /// next to nothing.
    public func generate(
        _ parameters: CheckpointGenerationParameters,
        previewEvery: Int = 2,
        onPreview: ((Int, CGImage) -> Void)? = nil,
        onStep: (Int, Int) -> Bool = { _, _ in true }
    ) throws -> CGImage {
        let width = parameters.width
        let height = parameters.height
        guard width >= 256, height >= 256, width <= 2048, height <= 2048,
              width % 64 == 0, height % 64 == 0
        else { throw CheckpointPipelineError.invalidSize(width, height) }
        let steps = max(1, parameters.steps)
        let guided = parameters.guidance > 1

        let conditioning = encode(
            prompt: parameters.prompt, negative: parameters.negativePrompt,
            guided: guided, width: width, height: height
        )
        eval(conditioning.context)
        if let textTime = conditioning.textTime { eval(textTime.0, textTime.1) }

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
            if !onStep(index + 1, steps) { throw CheckpointPipelineError.cancelled }
        }

        var pixels = autoencoder.decode(x.asType(.bfloat16)).asType(.float32)
        pixels = clip((pixels + 1) / 2, min: 0, max: 1)
        pixels = (pixels * 255).round().asType(.uint8)
        eval(pixels)
        return try Self.cgImage(from: pixels[0])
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
