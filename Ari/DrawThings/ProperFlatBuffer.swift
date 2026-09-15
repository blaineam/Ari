//
//  ProperFlatBuffer.swift
//  Ari
//
//  Builds the FlatBuffer `GenerationConfiguration` that Draw Things expects in
//  ImageGenerationRequest.configuration, using the generated schema types.
//

import Foundation
import FlatBuffers

/// The FlatBuffers generator doesn't mark its enums `Sendable`; this one is a
/// plain Int8 enum, so it's safe to carry across concurrency domains.
extension SamplerType: @unchecked Sendable {}

/// The samplers worth offering in a picker, with names users recognise.
struct DrawThingsSamplerOption: Sendable {
    var rawValue: Int8
    var name: String

    static let all: [DrawThingsSamplerOption] = [
        .init(rawValue: SamplerType.dpmpp2mkarras.rawValue, name: "DPM++ 2M Karras"),
        .init(rawValue: SamplerType.eulera.rawValue, name: "Euler A"),
        .init(rawValue: SamplerType.dpmppsdekarras.rawValue, name: "DPM++ SDE Karras"),
        .init(rawValue: SamplerType.unipc.rawValue, name: "UniPC"),
        .init(rawValue: SamplerType.ddim.rawValue, name: "DDIM"),
        .init(rawValue: SamplerType.lcm.rawValue, name: "LCM"),
        .init(rawValue: SamplerType.tcd.rawValue, name: "TCD"),
        .init(rawValue: SamplerType.euleratrailing.rawValue, name: "Euler A Trailing"),
        .init(rawValue: SamplerType.dpmpp2mtrailing.rawValue, name: "DPM++ 2M Trailing")
    ]
}

/// A LoRA to apply to a generation, referenced by the file name the server knows.
struct DrawThingsLoRASelection: Sendable, Equatable, Codable {
    var file: String
    var weight: Float = 0.6

    init(file: String, weight: Float = 0.6) {
        self.file = file
        self.weight = weight
    }
}

/// Everything Ari can ask Draw Things to do in a single generation.
///
/// Sizes are in pixels; the FlatBuffer stores them as 64-pixel units, which is
/// what the server's `startWidth`/`startHeight` mean.
struct DrawThingsGenerationRequest: Sendable, Equatable {
    var prompt: String = ""
    var negativePrompt: String = ""
    /// The model **file name** as the server knows it (e.g. `ym_f16.ckpt`),
    /// never the human-readable display name.
    var modelFile: String?
    var refinerModelFile: String?
    /// Where in the schedule the refiner takes over.
    var refinerStart: Float?
    var stage2Steps: Int?
    var stage2Guidance: Float?
    var stage2Shift: Float?

    var width: Int = 1024
    var height: Int = 1024
    var steps: Int = 20
    var guidanceScale: Float = 7.0
    /// How much of the input image to discard (1.0 = ignore it entirely). Only
    /// meaningful when `inputImage` is set.
    var strength: Float = 1.0
    var seed: Int?
    var sampler: SamplerType = .dpmpp2mkarras
    var clipSkip: Int = 2
    var batchCount: Int = 1
    var batchSize: Int = 1

    // Image input / editing
    /// Encoded source image (PNG/JPEG/HEIC) for image-to-image and editing.
    var inputImage: Data?
    /// Encoded mask image for inpainting. White = repaint, black = keep.
    var maskImage: Data?
    var maskBlur: Float?

    // Video
    /// Frame count for video models (Wan, SVD, Hunyuan…). nil = still image.
    var numFrames: Int?
    var shift: Float?
    /// Whether the server may rescale `shift` by the latent token count. The
    /// server defaults this on, which is right for a single frame and wrong for
    /// a clip: the extra frames multiply the token count, the scaled-up shift
    /// crowds the whole schedule into the high-noise end, and the last steps
    /// never reach clean latents — the frames come back covered in confetti.
    var resolutionDependentShift: Bool?
    var causalInference: Int?
    var framesPerSecond: Int = 16
    /// Guidance applied to the frame the clip starts from, for a model that
    /// conditions on one rather than treating it as an image-to-image seed.
    var startFrameGuidance: Float?

    // Extras
    var loras: [DrawThingsLoRASelection] = []
    var upscaler: String?
    var hiresFix: Bool = false
    var hiresFixWidth: Int?
    var hiresFixHeight: Int?
    var hiresFixStrength: Float = 0.7
    var tiledDecoding: Bool = false

    /// Shift the video models want. The server's default of 1 is an
    /// image-model setting; Wan and friends are trained around 5.
    static let videoShift: Float = 5

    /// The samplers that follow a flow-matching schedule. Everything else in
    /// the list solves for epsilon on a Karras sigma curve, which a video model
    /// isn't trained for — pointing one at Wan returns shapes smothered in
    /// noise rather than an error.
    static let flowMatchingSamplers: Set<SamplerType> = [
        .euleratrailing, .dpmpp2mtrailing, .dpmppsdetrailing,
        .ddimtrailing, .unipctrailing, .tcd, .lcm
    ]

    /// Substitutes a flow-matching sampler for one that can't drive a video
    /// model, leaving a suitable choice alone.
    static func videoSampler(replacing sampler: SamplerType) -> SamplerType {
        flowMatchingSamplers.contains(sampler) ? sampler : .euleratrailing
    }

    var isVideo: Bool { (numFrames ?? 1) > 1 }
    var hasImageInput: Bool { inputImage != nil }

    /// Steps the sampler will actually run. Draw Things scales the schedule by
    /// `strength` for image-to-image, so a 20-step 0.5-strength edit only emits
    /// ~10 sampling signposts — progress math has to know that.
    var effectiveSteps: Int {
        guard hasImageInput, strength < 1.0 else { return steps }
        return max(1, Int((Float(steps) * strength).rounded()))
    }
}

/// Builds `GenerationConfiguration` FlatBuffers from a request.
enum ProperFlatBufferBuilder {

    /// Draw Things measures generation dimensions in 64-pixel units.
    static let sizeUnit = 64

    static func units(for pixels: Int) -> UInt16 {
        UInt16(max(1, min(Int(UInt16.max), pixels / sizeUnit)))
    }

    static func build(_ request: DrawThingsGenerationRequest) -> Data {
        var builder = FlatBufferBuilder(initialSize: 1024)

        // Every string / vector has to be laid down before the table is started.
        let modelOffset = (request.modelFile?.isEmpty == false)
            ? builder.create(string: request.modelFile!)
            : Offset()
        let refinerOffset = (request.refinerModelFile?.isEmpty == false)
            ? builder.create(string: request.refinerModelFile!)
            : Offset()
        let upscalerOffset = (request.upscaler?.isEmpty == false)
            ? builder.create(string: request.upscaler!)
            : Offset()

        var loraOffsets: [Offset] = []
        for lora in request.loras where !lora.file.isEmpty {
            let fileOffset = builder.create(string: lora.file)
            let start = LoRA.startLoRA(&builder)
            LoRA.add(file: fileOffset, &builder)
            LoRA.add(weight: lora.weight, &builder)
            loraOffsets.append(LoRA.endLoRA(&builder, start: start))
        }
        let lorasVector = loraOffsets.isEmpty
            ? Offset()
            : builder.createVector(ofOffsets: loraOffsets)

        let start = GenerationConfiguration.startGenerationConfiguration(&builder)

        GenerationConfiguration.add(startWidth: units(for: request.width), &builder)
        GenerationConfiguration.add(startHeight: units(for: request.height), &builder)
        GenerationConfiguration.add(
            seed: UInt32(truncatingIfNeeded: request.seed ?? Int.random(in: 0...Int(UInt32.max))),
            &builder
        )
        GenerationConfiguration.add(steps: UInt32(max(1, request.steps)), &builder)
        GenerationConfiguration.add(guidanceScale: request.guidanceScale, &builder)
        // Strength only applies when there's an image to work from; sending a
        // partial strength without an image starts the schedule mid-way through
        // the noise curve and produces mush.
        GenerationConfiguration.add(
            strength: request.hasImageInput ? request.strength : 1.0,
            &builder
        )
        if !modelOffset.isEmptyOffset {
            GenerationConfiguration.add(model: modelOffset, &builder)
        }
        GenerationConfiguration.add(sampler: request.sampler, &builder)
        GenerationConfiguration.add(batchCount: UInt32(max(1, request.batchCount)), &builder)
        GenerationConfiguration.add(batchSize: UInt32(max(1, request.batchSize)), &builder)

        if request.hiresFix {
            GenerationConfiguration.add(hiresFix: true, &builder)
            GenerationConfiguration.add(
                hiresFixStartWidth: units(for: request.hiresFixWidth ?? request.width / 2),
                &builder
            )
            GenerationConfiguration.add(
                hiresFixStartHeight: units(for: request.hiresFixHeight ?? request.height / 2),
                &builder
            )
            GenerationConfiguration.add(hiresFixStrength: request.hiresFixStrength, &builder)
        }

        if !upscalerOffset.isEmptyOffset {
            GenerationConfiguration.add(upscaler: upscalerOffset, &builder)
        }

        GenerationConfiguration.add(seedMode: .scalealike, &builder)
        GenerationConfiguration.add(clipSkip: UInt32(max(1, request.clipSkip)), &builder)

        if !lorasVector.isEmptyOffset {
            GenerationConfiguration.addVectorOf(loras: lorasVector, &builder)
        }
        if let maskBlur = request.maskBlur {
            GenerationConfiguration.add(maskBlur: maskBlur, &builder)
        }
        if !refinerOffset.isEmptyOffset {
            GenerationConfiguration.add(refinerModel: refinerOffset, &builder)
            if let refinerStart = request.refinerStart {
                GenerationConfiguration.add(refinerStart: refinerStart, &builder)
            }
            if let stage2Steps = request.stage2Steps {
                GenerationConfiguration.add(stage2Steps: UInt32(max(1, stage2Steps)), &builder)
            }
            if let stage2Guidance = request.stage2Guidance {
                GenerationConfiguration.add(stage2Cfg: stage2Guidance, &builder)
            }
            if let stage2Shift = request.stage2Shift {
                GenerationConfiguration.add(stage2Shift: stage2Shift, &builder)
            }
        }

        if let numFrames = request.numFrames, numFrames > 1 {
            GenerationConfiguration.add(numFrames: UInt32(numFrames), &builder)
            GenerationConfiguration.add(fpsId: UInt32(max(1, request.framesPerSecond)), &builder)
            if let causal = request.causalInference {
                GenerationConfiguration.add(causalInferenceEnabled: causal > 0, &builder)
                GenerationConfiguration.add(causalInference: Int32(causal), &builder)
            }
        }
        if let startFrameGuidance = request.startFrameGuidance {
            GenerationConfiguration.add(startFrameCfg: startFrameGuidance, &builder)
        }
        if let shift = request.shift {
            GenerationConfiguration.add(shift: shift, &builder)
        }
        if let resolutionDependentShift = request.resolutionDependentShift {
            GenerationConfiguration.add(
                resolutionDependentShift: resolutionDependentShift,
                &builder
            )
        }
        if request.tiledDecoding {
            GenerationConfiguration.add(tiledDecoding: true, &builder)
        }

        let config = GenerationConfiguration.endGenerationConfiguration(&builder, start: start)
        builder.finish(offset: config)
        return Data(builder.sizedByteArray)
    }

    /// Legacy entry point kept for older call sites.
    static func createGenerationConfig(
        width: Int = 1024,
        height: Int = 1024,
        seed: Int? = nil,
        steps: Int = 16,
        guidanceScale: Float = 7.0,
        strength: Float = 1.0,
        model: String = "",
        clipSkip: Int = 2
    ) -> Data {
        var request = DrawThingsGenerationRequest()
        request.width = width
        request.height = height
        request.seed = seed
        request.steps = steps
        request.guidanceScale = guidanceScale
        request.strength = strength
        request.modelFile = model.isEmpty ? nil : model
        request.clipSkip = clipSkip
        return build(request)
    }
}

private extension Offset {
    var isEmptyOffset: Bool { o == 0 }
}
