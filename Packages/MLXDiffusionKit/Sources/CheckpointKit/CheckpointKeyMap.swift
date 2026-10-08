//
//  CheckpointKeyMap.swift
//  CheckpointKit
//
//  From Stability's original tensor names to the diffusers names the MLX
//  network is written against.
//
//  A single-file checkpoint is the training repository's state dict as-is:
//  `input_blocks.4.1.transformer_blocks.0.attn1.to_q.weight`, OpenCLIP's fused
//  `in_proj_weight`, the VAE's `mid.attn_1.q` as a 1×1 convolution. The
//  network expects `down_blocks.1.attentions.0…`, separate query/key/value
//  projections and linear layers. This is the same translation diffusers'
//  single-file loader performs, written as pure string work so it can be
//  tested without loading a weight.
//

import Foundation

/// Which network a tensor belongs to.
public enum CheckpointComponent: String, Sendable, CaseIterable {
    case unet
    /// CLIP ViT-L (XL's first encoder; 1.x's only one).
    case textEncoder
    /// OpenCLIP ViT-bigG (XL's second encoder) or ViT-H (2.x's only one,
    /// which is mapped as `textEncoder` — see `CheckpointKeyMap.map`).
    case textEncoder2
    case vae
}

/// What has to happen to a tensor's value on the way, beyond the
/// network-level conversion every U-Net/VAE weight gets.
public enum CheckpointTransform: Equatable, Sendable {
    case none
    /// Drop size-1 axes: a 1×1 convolution stored where the network has a
    /// linear layer.
    case squeeze
    /// Take one third of a fused query/key/value projection along axis 0.
    case splitQKV(Int)
    /// OpenCLIP stores the text projection as `x @ W`; a linear layer
    /// wants `W.T`.
    case transpose
}

public struct MappedTensor: Equatable, Sendable {
    public var component: CheckpointComponent
    /// The diffusers-style name, relative to the component.
    public var key: String
    public var transform: CheckpointTransform

    public init(component: CheckpointComponent, key: String, transform: CheckpointTransform) {
        self.component = component
        self.key = key
        self.transform = transform
    }
}

/// The shape of a U-Net, as far as naming is concerned.
public struct UNetLayout: Sendable, Equatable {
    public var levels: Int
    public var layersPerBlock: Int

    public static let sdxl = UNetLayout(levels: 3, layersPerBlock: 2)
    public static let sd = UNetLayout(levels: 4, layersPerBlock: 2)
}

public enum CheckpointKeyMap {

    /// Every target a source tensor feeds. Empty for tensors nothing uses
    /// (EMA bookkeeping, position ids, the logit scale, the sampler's own
    /// sigma table, the VAE encoder's moments).
    public static func map(_ key: String, family: CheckpointFamily) -> [MappedTensor] {
        if key.hasPrefix("model.diffusion_model.") {
            let rest = String(key.dropFirst("model.diffusion_model.".count))
            let layout: UNetLayout = family == .sdxl ? .sdxl : .sd
            return unet(rest, layout: layout).map { [MappedTensor(component: .unet, key: $0, transform: .none)] } ?? []
        }
        if key.hasPrefix("first_stage_model.") {
            return vae(String(key.dropFirst("first_stage_model.".count))).map { [$0] } ?? []
        }
        switch family {
        case .sdxl:
            if key.hasPrefix("conditioner.embedders.0.transformer.") {
                return hfCLIP(String(key.dropFirst("conditioner.embedders.0.transformer.".count)), component: .textEncoder)
            }
            if key.hasPrefix("conditioner.embedders.1.model.") {
                return openCLIP(String(key.dropFirst("conditioner.embedders.1.model.".count)),
                                component: .textEncoder2, keepLayers: nil)
            }
        case .sd15:
            if key.hasPrefix("cond_stage_model.transformer.") {
                return hfCLIP(String(key.dropFirst("cond_stage_model.transformer.".count)), component: .textEncoder)
            }
        case .sd2:
            if key.hasPrefix("cond_stage_model.model.") {
                // 2.x conditions on the penultimate layer of ViT-H *after* the
                // final layer norm; diffusers ships it as a 23-layer encoder
                // whose last hidden state is that, so the 24th block is unused.
                return openCLIP(String(key.dropFirst("cond_stage_model.model.".count)),
                                component: .textEncoder, keepLayers: 23)
            }
        }
        return []
    }

    // MARK: U-Net

    static let resnetNames: [(String, String)] = [
        ("in_layers.0.", "norm1."),
        ("in_layers.2.", "conv1."),
        ("emb_layers.1.", "time_emb_proj."),
        ("out_layers.0.", "norm2."),
        ("out_layers.3.", "conv2."),
        ("skip_connection.", "conv_shortcut."),
    ]

    static func resnet(_ rest: String) -> String? {
        for (from, to) in resnetNames where rest.hasPrefix(from) {
            return to + rest.dropFirst(from.count)
        }
        return nil
    }

    /// `rest` is the name after `model.diffusion_model.`.
    public static func unet(_ rest: String, layout: UNetLayout) -> String? {
        let simple: [(String, String)] = [
            ("time_embed.0.", "time_embedding.linear_1."),
            ("time_embed.2.", "time_embedding.linear_2."),
            ("label_emb.0.0.", "add_embedding.linear_1."),
            ("label_emb.0.2.", "add_embedding.linear_2."),
            ("input_blocks.0.0.", "conv_in."),
            ("out.0.", "conv_norm_out."),
            ("out.2.", "conv_out."),
        ]
        for (from, to) in simple where rest.hasPrefix(from) {
            return to + rest.dropFirst(from.count)
        }

        let parts = rest.split(separator: ".", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let index = Int(parts[1]) else { return nil }
        let tail = parts[3]
        let perLevel = layout.layersPerBlock + 1

        if parts[0] == "middle_block" {
            switch index {
            case 0: return resnet(parts[2] + "." + tail).map { "mid_block.resnets.0." + $0 }
            case 1: return "mid_block.attentions.0." + parts[2] + "." + tail
            case 2: return resnet(parts[2] + "." + tail).map { "mid_block.resnets.1." + $0 }
            default: return nil
            }
        }
        guard let sub = Int(parts[2]) else { return nil }

        switch parts[0] {
        case "input_blocks":
            guard index >= 1 else { return nil }
            let level = (index - 1) / perLevel
            let layer = (index - 1) % perLevel
            guard level < layout.levels else { return nil }
            if layer == layout.layersPerBlock {
                // The downsampler closes each level but the last.
                guard sub == 0, tail.hasPrefix("op.") else { return nil }
                return "down_blocks.\(level).downsamplers.0.conv." + tail.dropFirst(3)
            }
            if sub == 0 { return resnet(tail).map { "down_blocks.\(level).resnets.\(layer)." + $0 } }
            if sub == 1 { return "down_blocks.\(level).attentions.\(layer)." + tail }
            return nil

        case "output_blocks":
            let level = index / perLevel
            let layer = index % perLevel
            guard level < layout.levels else { return nil }
            if sub == 0 { return resnet(tail).map { "up_blocks.\(level).resnets.\(layer)." + $0 } }
            // After the resnet comes the attention (when the level has one),
            // then the upsampler (on the level's last layer). The upsampler is
            // the only one whose weights sit directly under `conv.`.
            if tail.hasPrefix("conv.") {
                return "up_blocks.\(level).upsamplers.0.conv." + tail.dropFirst(5)
            }
            if sub == 1 { return "up_blocks.\(level).attentions.\(layer)." + tail }
            return nil

        default:
            return nil
        }
    }

    // MARK: Text encoders

    /// Hugging Face's CLIPTextModel layout, already what the network expects.
    static func hfCLIP(_ rest: String, component: CheckpointComponent) -> [MappedTensor] {
        var name = rest
        // Some 1.x checkpoints predate the `text_model.` level.
        if !name.hasPrefix("text_model.") { name = "text_model." + name }
        if name.hasSuffix("position_ids") { return [] }
        return [MappedTensor(component: component, key: name, transform: .none)]
    }

    /// OpenCLIP's layout, rewritten as Hugging Face's.
    static func openCLIP(_ rest: String, component: CheckpointComponent, keepLayers: Int?) -> [MappedTensor] {
        func one(_ key: String, _ transform: CheckpointTransform = .none) -> [MappedTensor] {
            [MappedTensor(component: component, key: key, transform: transform)]
        }
        switch rest {
        case "token_embedding.weight": return one("text_model.embeddings.token_embedding.weight")
        case "positional_embedding": return one("text_model.embeddings.position_embedding.weight")
        case "ln_final.weight": return one("text_model.final_layer_norm.weight")
        case "ln_final.bias": return one("text_model.final_layer_norm.bias")
        case "text_projection": return one("text_projection.weight", .transpose)
        case "logit_scale": return []
        default: break
        }
        let prefix = "transformer.resblocks."
        guard rest.hasPrefix(prefix) else { return [] }
        let after = rest.dropFirst(prefix.count)
        guard let dot = after.firstIndex(of: "."), let layer = Int(after[..<dot]) else { return [] }
        if let keepLayers, layer >= keepLayers { return [] }
        let tail = String(after[after.index(after: dot)...])
        let base = "text_model.encoder.layers.\(layer)."
        switch tail {
        case "attn.in_proj_weight", "attn.in_proj_bias":
            let kind = tail.hasSuffix("weight") ? "weight" : "bias"
            return ["q_proj", "k_proj", "v_proj"].enumerated().map { index, name in
                MappedTensor(component: component, key: base + "self_attn.\(name).\(kind)", transform: .splitQKV(index))
            }
        default:
            let renames: [(String, String)] = [
                ("attn.out_proj.", "self_attn.out_proj."),
                ("ln_1.", "layer_norm1."),
                ("ln_2.", "layer_norm2."),
                ("mlp.c_fc.", "mlp.fc1."),
                ("mlp.c_proj.", "mlp.fc2."),
            ]
            for (from, to) in renames where tail.hasPrefix(from) {
                return one(base + to + tail.dropFirst(from.count))
            }
            return []
        }
    }

    // MARK: VAE

    /// `rest` is the name after `first_stage_model.`. Four resolution levels.
    static func vae(_ rest: String) -> MappedTensor? {
        func out(_ key: String, _ transform: CheckpointTransform = .none) -> MappedTensor {
            MappedTensor(component: .vae, key: key, transform: transform)
        }
        if rest.hasPrefix("quant_conv.") || rest.hasPrefix("post_quant_conv.") { return out(rest) }
        let side: String
        if rest.hasPrefix("encoder.") { side = "encoder" } else if rest.hasPrefix("decoder.") { side = "decoder" } else { return nil }
        let inner = String(rest.dropFirst(side.count + 1))

        if inner.hasPrefix("conv_in.") || inner.hasPrefix("conv_out.") { return out(side + "." + inner) }
        if inner.hasPrefix("norm_out.") { return out(side + ".conv_norm_out." + inner.dropFirst("norm_out.".count)) }

        if inner.hasPrefix("mid.") {
            let mid = String(inner.dropFirst(4))
            if mid.hasPrefix("block_1.") { return out(side + ".mid_block.resnets.0." + vaeResnet(String(mid.dropFirst(8)))) }
            if mid.hasPrefix("block_2.") { return out(side + ".mid_block.resnets.1." + vaeResnet(String(mid.dropFirst(8)))) }
            if mid.hasPrefix("attn_1.") {
                let attention = String(mid.dropFirst(7))
                let renames: [(String, String)] = [
                    ("norm.", "group_norm."), ("q.", "to_q."), ("k.", "to_k."), ("v.", "to_v."), ("proj_out.", "to_out.0."),
                ]
                for (from, to) in renames where attention.hasPrefix(from) {
                    let transform: CheckpointTransform = from == "norm." ? .none : .squeeze
                    return out(side + ".mid_block.attentions.0." + to + attention.dropFirst(from.count), transform)
                }
            }
            return nil
        }

        // encoder.down.L.block.J / encoder.down.L.downsample.conv
        // decoder.up.L.block.J / decoder.up.L.upsample.conv — numbered from
        // the lowest resolution, the reverse of diffusers' up_blocks.
        let isEncoder = side == "encoder"
        let word = isEncoder ? "down." : "up."
        guard inner.hasPrefix(word) else { return nil }
        let parts = inner.dropFirst(word.count).split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count == 3, let level = Int(parts[0]) else { return nil }
        let block = isEncoder ? "down_blocks.\(level)" : "up_blocks.\(3 - level)"
        if parts[1] == "block" {
            let pieces = parts[2].split(separator: ".", maxSplits: 1).map(String.init)
            guard pieces.count == 2, let layer = Int(pieces[0]) else { return nil }
            return out("\(side).\(block).resnets.\(layer)." + vaeResnet(pieces[1]))
        }
        if parts[1] == "downsample" || parts[1] == "upsample" {
            guard parts[2].hasPrefix("conv.") else { return nil }
            let sampler = isEncoder ? "downsamplers" : "upsamplers"
            return out("\(side).\(block).\(sampler).0.conv." + parts[2].dropFirst(5))
        }
        return nil
    }

    static func vaeResnet(_ tail: String) -> String {
        tail.hasPrefix("nin_shortcut.") ? "conv_shortcut." + tail.dropFirst("nin_shortcut.".count) : tail
    }
}
