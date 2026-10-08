// Copyright © 2024 Apple Inc.
// Adapted for Ari from ml-explore/mlx-swift-examples, Libraries/StableDiffusion
// (MIT; see ../../PROVENANCE.md and LICENSE-mlx-swift-examples.txt).
//
// The original decodes these from a diffusers repository's config.json files.
// A single-file checkpoint has none, so they are written out per family
// below instead — the values are Stability's published configurations.

import Foundation
import CheckpointKit
import MLX
import MLXNN

struct AutoencoderConfiguration {
    var inputChannels = 3
    var outputChannels = 3
    var latentChannelsIn = 4
    var latentChannelsOut: Int { latentChannelsIn * 2 }
    var blockOutChannels = [128, 256, 512, 512]
    var layersPerBlock = 2
    var normNumGroups = 32
    var scalingFactor: Float = 0.18215
}

struct CLIPTextModelConfiguration {

    enum ClipActivation {
        case fast
        case gelu

        var activation: (MLXArray) -> MLXArray {
            switch self {
            case .fast: MLXNN.geluFastApproximate
            case .gelu: MLXNN.gelu
            }
        }
    }

    var numLayers = 12
    var modelDimensions = 768
    var numHeads = 12
    var maxLength = 77
    var vocabularySize = 49408
    var projectionDimensions: Int? = nil
    var hiddenActivation: ClipActivation = .fast
}

struct UNetConfiguration {
    var inputChannels = 4
    var outputChannels = 4
    var convolutionInKernel = 3
    var convolutionOutKernel = 3
    var blockOutChannels = [320, 640, 1280, 1280]
    var layersPerBlock = [2, 2, 2, 2]
    var midBlockLayers = 2
    var transformerLayersPerBlock = [1, 1, 1, 1]
    var numHeads = [8, 8, 8, 8]
    var crossAttentionDimension = [768, 768, 768, 768]
    var normNumGroups = 32
    var downBlockTypes: [String] = []
    /// Indexed by resolution level, like `downBlockTypes` — the reverse of
    /// the order diffusers lists them in.
    var upBlockTypes: [String] = []
    var additionEmbedType: String? = nil
    var additionTimeEmbedDimension: Int? = nil
    var projectionClassEmbeddingsInputDimension: Int? = nil
}

/// The networks each family is made of.
enum FamilyConfiguration {

    static func unet(_ family: CheckpointFamily) -> UNetConfiguration {
        var configuration = UNetConfiguration()
        switch family {
        case .sdxl:
            configuration.blockOutChannels = [320, 640, 1280]
            configuration.layersPerBlock = [2, 2, 2]
            configuration.transformerLayersPerBlock = [1, 2, 10]
            configuration.numHeads = [5, 10, 20]
            configuration.crossAttentionDimension = [2048, 2048, 2048]
            configuration.downBlockTypes = ["DownBlock2D", "CrossAttnDownBlock2D", "CrossAttnDownBlock2D"]
            configuration.upBlockTypes = ["UpBlock2D", "CrossAttnUpBlock2D", "CrossAttnUpBlock2D"]
            configuration.additionEmbedType = "text_time"
            configuration.additionTimeEmbedDimension = 256
            configuration.projectionClassEmbeddingsInputDimension = 2816
        case .sd15, .sd2:
            configuration.blockOutChannels = [320, 640, 1280, 1280]
            configuration.layersPerBlock = [2, 2, 2, 2]
            configuration.transformerLayersPerBlock = [1, 1, 1, 1]
            // 1.x: eight heads everywhere. 2.x: 64-wide heads, so 5/10/20/20.
            configuration.numHeads = family == .sd15 ? [8, 8, 8, 8] : [5, 10, 20, 20]
            let context = family == .sd15 ? 768 : 1024
            configuration.crossAttentionDimension = [context, context, context, context]
            configuration.downBlockTypes = ["CrossAttnDownBlock2D", "CrossAttnDownBlock2D", "CrossAttnDownBlock2D", "DownBlock2D"]
            configuration.upBlockTypes = ["CrossAttnUpBlock2D", "CrossAttnUpBlock2D", "CrossAttnUpBlock2D", "UpBlock2D"]
        }
        return configuration
    }

    /// CLIP ViT-L/14, as SDXL's first encoder and 1.x's only one.
    static let clipL = CLIPTextModelConfiguration(
        numLayers: 12, modelDimensions: 768, numHeads: 12, hiddenActivation: .fast
    )

    /// OpenCLIP ViT-bigG/14, SDXL's second encoder, with its projection.
    static let clipG = CLIPTextModelConfiguration(
        numLayers: 32, modelDimensions: 1280, numHeads: 20, projectionDimensions: 1280, hiddenActivation: .gelu
    )

    /// OpenCLIP ViT-H/14 as 2.x uses it: the first 23 of 24 layers.
    static let clipH = CLIPTextModelConfiguration(
        numLayers: 23, modelDimensions: 1024, numHeads: 16, hiddenActivation: .gelu
    )

    static func autoencoder(_ family: CheckpointFamily) -> AutoencoderConfiguration {
        var configuration = AutoencoderConfiguration()
        configuration.scalingFactor = family.vaeScalingFactor
        return configuration
    }
}
