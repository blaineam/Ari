//
//  CheckpointInspector.swift
//  CheckpointKit
//
//  What a single-file checkpoint is, from its tensor names and shapes alone.
//
//  Community models are shared as one `.safetensors` file in Stability's
//  original layout: `model.diffusion_model.*` for the U-Net, the text
//  encoders under `conditioner.embedders.*` (XL) or `cond_stage_model.*`
//  (1.x/2.x), and the VAE under `first_stage_model.*`. The same extension
//  also carries LoRAs, inpainting models, refiners, Flux and SD3 — none of
//  which this pipeline can run — so the decision is made from the header,
//  before a byte of weights is copied.
//

import Foundation

/// The network a checkpoint holds.
public enum CheckpointFamily: String, Codable, Sendable, CaseIterable {
    /// SDXL base, and everything built on it: Pony, Illustrious, NoobAI and
    /// the merges of those. Two text encoders, 1024-pixel native.
    case sdxl
    /// Stable Diffusion 1.x and its fine-tunes. CLIP ViT-L, 512-pixel native.
    case sd15
    /// Stable Diffusion 2.x. OpenCLIP ViT-H, 512 or 768 native.
    case sd2

    public var nativeSize: Int {
        switch self {
        case .sdxl: 1024
        case .sd15: 512
        case .sd2: 768
        }
    }

    /// What Stability trained each with; merges keep it.
    public var vaeScalingFactor: Float {
        self == .sdxl ? 0.13025 : 0.18215
    }

    /// Sensible defaults for a picture of this family.
    public var defaultSteps: Int { self == .sdxl ? 25 : 25 }
    public var defaultGuidance: Float { self == .sdxl ? 6 : 7.5 }
}

/// What the U-Net was trained to predict.
public enum CheckpointPrediction: String, Codable, Sendable {
    /// The noise (epsilon) — SD 1.x, SDXL and most merges.
    case epsilon
    /// The velocity — SD 2.x at 768, and the "v-pred" XL fine-tunes
    /// (NoobAI-XL V-Pred), which mark themselves with a `v_pred` tensor.
    case velocity
}

/// A checkpoint that was understood and can be run.
public struct CheckpointDescription: Equatable, Sendable {
    public var family: CheckpointFamily
    public var prediction: CheckpointPrediction
    /// The U-Net's stored precision (F16, BF16, F32).
    public var unetDType: String
    public var parameterCount: Int
    public var fileSize: Int64

    public init(family: CheckpointFamily, prediction: CheckpointPrediction, unetDType: String, parameterCount: Int, fileSize: Int64) {
        self.family = family
        self.prediction = prediction
        self.unetDType = unetDType
        self.parameterCount = parameterCount
        self.fileSize = fileSize
    }

    /// Float16 weights in memory, whatever the file stores.
    public var float16Bytes: Int64 { Int64(parameterCount) * 2 }

    /// Physical memory a Mac needs to run it at full precision without
    /// swapping: the weights, the VAE in float32, and the activations of a
    /// native-size picture with guidance (two U-Net passes at once).
    public var minimumMemoryGigabytes: Double {
        switch family {
        case .sdxl: 16
        case .sd15, .sd2: 8
        }
    }
}

/// Why a checkpoint was turned away.
public enum CheckpointRejection: Error, Equatable, Sendable {
    case notSafetensors
    case truncated(expected: Int64, actual: Int64)
    case lora
    case inpainting
    case instructPix2Pix
    case sdxlRefiner
    case flux
    case sd3
    case diffusersComponent
    case vaeOnly
    case textEncoderOnly
    /// A U-Net without the text encoders or VAE it needs.
    case missingComponents([String])
    case unrecognised
}

public enum CheckpointInspector {

    static let unetPrefix = "model.diffusion_model."
    static let inputConv = "model.diffusion_model.input_blocks.0.0.weight"
    static let labelEmbedding = "model.diffusion_model.label_emb.0.0.weight"
    static let sdxlClipL = "conditioner.embedders.0.transformer.text_model.embeddings.token_embedding.weight"
    static let sdxlClipG = "conditioner.embedders.1.model.token_embedding.weight"
    static let sd15ClipL = "cond_stage_model.transformer.text_model.embeddings.token_embedding.weight"
    static let sd15ClipLOld = "cond_stage_model.transformer.embeddings.token_embedding.weight"
    static let sd2ClipH = "cond_stage_model.model.token_embedding.weight"
    static let vaeDecoder = "first_stage_model.decoder.conv_in.weight"

    /// Reads only the header, then classifies.
    public static func inspect(fileAt url: URL) throws -> CheckpointDescription {
        let header: SafetensorsHeader
        do {
            header = try SafetensorsHeader.read(from: url)
        } catch SafetensorsHeader.ReadError.truncated(let expected, let actual) {
            throw CheckpointRejection.truncated(expected: expected, actual: actual)
        } catch {
            throw CheckpointRejection.notSafetensors
        }
        return try classify(header, fileName: url.lastPathComponent)
    }

    public static func classify(_ header: SafetensorsHeader, fileName: String = "") throws -> CheckpointDescription {
        let tensors = header.tensors
        let names = Array(tensors.keys)

        // Adapters first: their keys can mention the U-Net's.
        if names.contains(where: isAdapterKey) { throw CheckpointRejection.lora }
        if names.contains(where: { $0.contains("double_blocks.") || $0.contains("single_blocks.") }) {
            throw CheckpointRejection.flux
        }
        if names.contains(where: { $0.contains("joint_blocks.") }) { throw CheckpointRejection.sd3 }

        guard names.contains(where: { $0.hasPrefix(unetPrefix) }) else {
            if names.contains(where: { $0.hasPrefix("down_blocks.") || $0.hasPrefix("conv_in.") || $0.hasPrefix("time_embedding.") }) {
                throw CheckpointRejection.diffusersComponent
            }
            if names.contains(where: { $0.hasPrefix("encoder.down.") || $0.hasPrefix("decoder.up.") || $0.hasPrefix("first_stage_model.") }) {
                throw CheckpointRejection.vaeOnly
            }
            if names.contains(where: { $0.hasPrefix("text_model.") || $0.contains("text_model.encoder.") || $0.hasPrefix("conditioner.") || $0.hasPrefix("cond_stage_model.") }) {
                throw CheckpointRejection.textEncoderOnly
            }
            throw CheckpointRejection.unrecognised
        }

        guard let conv = tensors[inputConv], conv.shape.count == 4 else { throw CheckpointRejection.unrecognised }
        switch conv.shape[1] {
        case 4: break
        case 9: throw CheckpointRejection.inpainting
        case 8: throw CheckpointRejection.instructPix2Pix
        default: throw CheckpointRejection.unrecognised
        }

        let family: CheckpointFamily
        var missing: [String] = []
        if let label = tensors[labelEmbedding] {
            // XL's extra conditioning: pooled CLIP-G (1280) + six size/crop
            // embeddings of 256 = 2816. The refiner conditions on CLIP-G
            // alone plus an aesthetic score: 2560.
            guard label.shape.count == 2 else { throw CheckpointRejection.unrecognised }
            if label.shape[1] == 2560 { throw CheckpointRejection.sdxlRefiner }
            guard label.shape[1] == 2816 else { throw CheckpointRejection.unrecognised }
            family = .sdxl
            if tensors[sdxlClipL] == nil { missing.append("CLIP ViT-L text encoder") }
            if tensors[sdxlClipG] == nil { missing.append("OpenCLIP ViT-bigG text encoder") }
        } else {
            let contextKey = "model.diffusion_model.input_blocks.1.1.transformer_blocks.0.attn2.to_k.weight"
            guard let context = tensors[contextKey], context.shape.count == 2 else {
                throw CheckpointRejection.unrecognised
            }
            switch context.shape[1] {
            case 768:
                family = .sd15
                if tensors[sd15ClipL] == nil && tensors[sd15ClipLOld] == nil { missing.append("CLIP ViT-L text encoder") }
            case 1024:
                family = .sd2
                if tensors[sd2ClipH] == nil { missing.append("OpenCLIP ViT-H text encoder") }
            default:
                throw CheckpointRejection.unrecognised
            }
        }
        if tensors[vaeDecoder] == nil { missing.append("VAE") }
        guard missing.isEmpty else { throw CheckpointRejection.missingComponents(missing) }

        let parameters = tensors.reduce(0) { total, item in
            item.key.hasPrefix(unetPrefix) || item.key.hasPrefix("conditioner.")
                || item.key.hasPrefix("cond_stage_model.") || item.key.hasPrefix("first_stage_model.")
                ? total + item.value.elementCount : total
        }
        return CheckpointDescription(
            family: family,
            prediction: prediction(for: family, header: header, fileName: fileName),
            unetDType: conv.dtype,
            parameterCount: parameters,
            fileSize: header.fileSize
        )
    }

    /// LoRA, LyCORIS (LoHa/LoKr) and the diffusers PEFT spelling.
    static func isAdapterKey(_ key: String) -> Bool {
        key.hasPrefix("lora_") || key.contains(".lora_down.") || key.contains(".lora_up.")
            || key.contains(".lora_A.") || key.contains(".lora_B.") || key.contains("lora.down")
            || key.contains(".hada_w") || key.contains(".lokr_w")
    }

    /// Velocity prediction is not visible in the weights. XL fine-tunes that
    /// use it carry a `v_pred` marker tensor (the convention ComfyUI and Forge
    /// read); 2.x is velocity unless it is one of the 512-pixel base models.
    static func prediction(for family: CheckpointFamily, header: SafetensorsHeader, fileName: String) -> CheckpointPrediction {
        if header.tensors["v_pred"] != nil { return .velocity }
        let hints = (header.metadata.values.joined(separator: " ") + " " + fileName).lowercased()
        if hints.contains("v_pred") || hints.contains("vpred") || hints.contains("v-pred") || hints.contains("v-prediction") {
            return .velocity
        }
        if family == .sd2 {
            return hints.contains("512") || hints.contains("base") ? .epsilon : .velocity
        }
        return .epsilon
    }
}
