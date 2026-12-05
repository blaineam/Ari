//
//  Qwen4.swift
//  mlx-swift-lm
//
//  Port of https://github.com/ml-explore/mlx-lm/tree/main/mlx_lm/models/qwen4_exp
//  (text path only: no vision tower, no MTP head, no fused sparse-attention kernel).
//
//  Differences from the Python reference, all deliberate:
//  - Batch size 1 and no left padding (Ari's local inference is single-sequence).
//  - QSA sparse attention runs as masked dense attention: the indexer picks the same key
//    blocks, then they are applied as a boolean mask. Results are identical; decode reads
//    every key instead of only the picked ones.
//  - The n-gram embedding tables (12.8 GB at 4-bit) are never loaded into memory. They stay
//    memory-mapped on disk and only the rows each token needs are read (see Qwen4NGramStore).
//

import Foundation
import MLX
import MLXLMCommon
import MLXNN

// MARK: - Configuration

public struct Qwen4TextConfiguration: Codable, Sendable {
    var hiddenSize: Int
    var hiddenLayers: Int
    var attentionHeads: Int
    var kvHeads: Int
    var headDim: Int
    var vocabularySize: Int
    var rmsNormEps: Float
    var ropeTheta: Float
    var partialRotaryFactor: Float
    var eosTokenIds: [Int]
    var numExperts: Int
    var numExpertsPerTok: Int
    var moeIntermediateSize: Int
    var sharedExpertIntermediateSize: Int
    var linearNumKeyHeads: Int
    var linearNumValueHeads: Int
    var linearKeyHeadDim: Int
    var linearValueHeadDim: Int
    var linearConvKernelDim: Int
    var hcCount: Int
    var hcLowrank: Int
    var indexerHeads: Int
    var indexerKVHeads: Int
    var indexerHeadDim: Int
    var indexerBudget: Int
    var indexerCompressRatio: Int
    var ngramSize: Int
    var headsPerNgram: Int
    var ngramVocabSizeBase: Int
    var pleEmbedDim: Int
    var pleLayerIds: [Int]
    var pleConvKernelSize: Int
    var seed: Int
    var layerTypes: [String]
    var outputGateType: String
    var tieWordEmbeddings: Bool

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case hiddenLayers = "num_hidden_layers"
        case attentionHeads = "num_attention_heads"
        case kvHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case vocabularySize = "vocab_size"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case eosTokenId = "eos_token_id"
        case numExperts = "num_experts"
        case numExpertsPerTok = "num_experts_per_tok"
        case moeIntermediateSize = "moe_intermediate_size"
        case sharedExpertIntermediateSize = "shared_expert_intermediate_size"
        case linearNumKeyHeads = "linear_num_key_heads"
        case linearNumValueHeads = "linear_num_value_heads"
        case linearKeyHeadDim = "linear_key_head_dim"
        case linearValueHeadDim = "linear_value_head_dim"
        case linearConvKernelDim = "linear_conv_kernel_dim"
        case hcCount = "hc_count"
        case hcLowrank = "hc_lowrank"
        case indexerHeads = "indexer_n_heads"
        case indexerKVHeads = "indexer_kv_heads"
        case indexerHeadDim = "indexer_head_dim"
        case indexerBudget = "indexer_budget"
        case indexerCompressRatio = "indexer_compress_ratio"
        case ngramSize = "ngram_size"
        case headsPerNgram = "heads_per_ngram"
        case ngramVocabSizeBase = "ngram_vocab_size_base"
        case pleEmbedDim = "ple_embed_dim"
        case pleLayerIds = "ple_layer_ids"
        case pleConvKernelSize = "ple_conv_kernel_size"
        case seed
        case layerTypes = "layer_types"
        case fullAttentionInterval = "full_attention_interval"
        case outputGateType = "output_gate_type"
        case hiddenAct = "hidden_act"
        case tieWordEmbeddings = "tie_word_embeddings"
    }

    private struct RopeParameters: Codable {
        var ropeTheta: Float
        var partialRotaryFactor: Float?
        enum CodingKeys: String, CodingKey {
            case ropeTheta = "rope_theta"
            case partialRotaryFactor = "partial_rotary_factor"
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        hiddenLayers = try c.decode(Int.self, forKey: .hiddenLayers)
        attentionHeads = try c.decode(Int.self, forKey: .attentionHeads)
        kvHeads = try c.decode(Int.self, forKey: .kvHeads)
        headDim = try c.decode(Int.self, forKey: .headDim)
        vocabularySize = try c.decode(Int.self, forKey: .vocabularySize)
        rmsNormEps = try c.decode(Float.self, forKey: .rmsNormEps)
        let rope = try c.decode(RopeParameters.self, forKey: .ropeParameters)
        ropeTheta = rope.ropeTheta
        partialRotaryFactor = rope.partialRotaryFactor ?? 1.0
        if let many = try? c.decode([Int].self, forKey: .eosTokenId) {
            eosTokenIds = many
        } else {
            eosTokenIds = [try c.decode(Int.self, forKey: .eosTokenId)]
        }
        numExperts = try c.decode(Int.self, forKey: .numExperts)
        numExpertsPerTok = try c.decode(Int.self, forKey: .numExpertsPerTok)
        moeIntermediateSize = try c.decode(Int.self, forKey: .moeIntermediateSize)
        sharedExpertIntermediateSize = try c.decode(Int.self, forKey: .sharedExpertIntermediateSize)
        linearNumKeyHeads = try c.decode(Int.self, forKey: .linearNumKeyHeads)
        linearNumValueHeads = try c.decode(Int.self, forKey: .linearNumValueHeads)
        linearKeyHeadDim = try c.decode(Int.self, forKey: .linearKeyHeadDim)
        linearValueHeadDim = try c.decode(Int.self, forKey: .linearValueHeadDim)
        linearConvKernelDim = try c.decode(Int.self, forKey: .linearConvKernelDim)
        hcCount = try c.decode(Int.self, forKey: .hcCount)
        hcLowrank = try c.decode(Int.self, forKey: .hcLowrank)
        indexerHeads = try c.decode(Int.self, forKey: .indexerHeads)
        indexerKVHeads = try c.decode(Int.self, forKey: .indexerKVHeads)
        indexerHeadDim = try c.decode(Int.self, forKey: .indexerHeadDim)
        indexerBudget = try c.decode(Int.self, forKey: .indexerBudget)
        indexerCompressRatio = try c.decode(Int.self, forKey: .indexerCompressRatio)
        ngramSize = try c.decode(Int.self, forKey: .ngramSize)
        headsPerNgram = try c.decode(Int.self, forKey: .headsPerNgram)
        ngramVocabSizeBase = try c.decode(Int.self, forKey: .ngramVocabSizeBase)
        pleEmbedDim = try c.decode(Int.self, forKey: .pleEmbedDim)
        pleLayerIds = try c.decode([Int].self, forKey: .pleLayerIds)
        pleConvKernelSize = try c.decodeIfPresent(Int.self, forKey: .pleConvKernelSize) ?? 4
        seed = try c.decodeIfPresent(Int.self, forKey: .seed) ?? 1234
        let interval = try c.decodeIfPresent(Int.self, forKey: .fullAttentionInterval) ?? 4
        if let types = try c.decodeIfPresent([String].self, forKey: .layerTypes), !types.isEmpty {
            layerTypes = types
        } else {
            layerTypes = (0 ..< hiddenLayers).map {
                ($0 + 1) % interval == 0 ? "full_attention" : "linear_attention"
            }
        }
        let act = try c.decodeIfPresent(String.self, forKey: .hiddenAct) ?? "silu"
        outputGateType = try c.decodeIfPresent(String.self, forKey: .outputGateType) ?? act
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        // Configurations are only ever decoded.
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hiddenSize, forKey: .hiddenSize)
    }
}

public struct Qwen4Configuration: Codable, Sendable {
    var modelType: String
    var textConfig: Qwen4TextConfiguration
    var tieWordEmbeddings: Bool

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case textConfig = "text_config"
        case tieWordEmbeddings = "tie_word_embeddings"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen4_moe"
        textConfig = try c.decode(Qwen4TextConfiguration.self, forKey: .textConfig)
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? false
        textConfig.tieWordEmbeddings = tieWordEmbeddings
    }
}

// MARK: - Norms

/// RMSNorm whose `weight` already holds the folded `1 + w`, optionally per `groupSize` slice.
final class Qwen4RMSNorm: Module {
    @ParameterInfo(key: "weight") var weight: MLXArray
    let eps: Float
    let groupSize: Int?

    init(dimensions: Int, groupSize: Int? = nil, eps: Float = 1e-6) {
        self.eps = eps
        self.groupSize = groupSize
        self._weight.wrappedValue = MLXArray.ones([dimensions])
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        guard let groupSize else {
            return MLXFast.rmsNorm(x, weight: weight, eps: eps)
        }
        let shape = x.shape
        var grouped = x.reshaped(Array(shape.dropLast()) + [-1, groupSize])
        grouped = MLXFast.rmsNorm(grouped, weight: MLXArray.mlxNone, eps: eps)
        return grouped.reshaped(shape) * weight
    }
}

final class Qwen4RMSNormGated: Module {
    @ParameterInfo(key: "weight") var weight: MLXArray
    let eps: Float
    let sigmoidGate: Bool

    init(dimensions: Int, sigmoidGate: Bool, eps: Float) {
        self.eps = eps
        self.sigmoidGate = sigmoidGate
        self._weight.wrappedValue = MLXArray.ones([dimensions])
        super.init()
    }

    func callAsFunction(_ x: MLXArray, gate: MLXArray) -> MLXArray {
        let out = MLXFast.rmsNorm(x, weight: weight, eps: eps)
        let g = gate.asType(.float32)
        let act = sigmoidGate ? sigmoid(g) : silu(g)
        return (out * act).asType(x.dtype)
    }
}

// MARK: - Caches

/// Per-layer cache of the QSA indexer: the raw indexer keys, and the compressed key of each
/// complete block stored at the block's last row (the same layout as the Python reference).
final class Qwen4IndexerCache: BaseKVCache {
    var rawKeys: MLXArray?
    var blockKeys: MLXArray?

    override func innerState() -> [MLXArray] {
        [rawKeys, blockKeys].compactMap { $0 }
    }

    override var state: [MLXArray] {
        get { [rawKeys, blockKeys].compactMap { $0 } }
        set {
            if newValue.count == 2 {
                rawKeys = newValue[0]
                blockKeys = newValue[1]
                offset = newValue[0].dim(1)
            }
        }
    }

    /// Append raw keys [B, S, D]; returns all raw keys [B, T, D].
    func appendRaw(_ k: MLXArray) -> MLXArray {
        let all = rawKeys.map { concatenated([$0, k], axis: 1) } ?? k
        rawKeys = all
        offset = all.dim(1)
        return all
    }

    /// Write the block keys of the `count` newest rows.
    func appendBlock(_ blockRows: MLXArray) {
        blockKeys = blockKeys.map { concatenated([$0, blockRows], axis: 1) } ?? blockRows
    }

    override func copy() -> any KVCache {
        let new = Qwen4IndexerCache()
        new.rawKeys = rawKeys?[.ellipsis]
        new.blockKeys = blockKeys?[.ellipsis]
        new.offset = offset
        return new
    }
}

// MARK: - Layers

final class Qwen4GatedDeltaNet: Module {
    let nV: Int
    let nK: Int
    let dk: Int
    let dv: Int
    let keyDim: Int
    let valueDim: Int
    let convKernelSize: Int
    let convDim: Int

    @ModuleInfo(key: "conv1d") var conv1d: Conv1d
    @ModuleInfo(key: "in_proj_qkv") var inProjQKV: Linear
    @ModuleInfo(key: "in_proj_z") var inProjZ: Linear
    @ModuleInfo(key: "in_proj_b") var inProjB: Linear
    @ModuleInfo(key: "in_proj_a") var inProjA: Linear
    @ParameterInfo(key: "dt_bias") var dtBias: MLXArray
    @ParameterInfo(key: "A_log") var aLog: MLXArray
    @ModuleInfo(key: "norm") var norm: Qwen4RMSNormGated
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ args: Qwen4TextConfiguration) {
        nV = args.linearNumValueHeads
        nK = args.linearNumKeyHeads
        dk = args.linearKeyHeadDim
        dv = args.linearValueHeadDim
        keyDim = dk * nK
        valueDim = dv * nV
        convKernelSize = args.linearConvKernelDim
        convDim = keyDim * 2 + valueDim
        let d = args.hiddenSize

        _conv1d.wrappedValue = Conv1d(
            inputChannels: convDim, outputChannels: convDim, kernelSize: convKernelSize,
            stride: 1, padding: 0, dilation: 1, groups: convDim, bias: false)
        _inProjQKV.wrappedValue = Linear(d, convDim, bias: false)
        _inProjZ.wrappedValue = Linear(d, valueDim, bias: false)
        _inProjB.wrappedValue = Linear(d, nV, bias: false)
        _inProjA.wrappedValue = Linear(d, nV, bias: false)
        _dtBias.wrappedValue = MLXArray.ones([nV])
        _aLog.wrappedValue = MLXArray.zeros([nV])
        _norm.wrappedValue = Qwen4RMSNormGated(
            dimensions: dv, sigmoidGate: args.outputGateType == "sigmoid", eps: args.rmsNormEps)
        _outProj.wrappedValue = Linear(valueDim, d, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray?, cache: ArraysCache?) -> MLXArray {
        let B = x.dim(0)
        let S = x.dim(1)
        var mixed = inProjQKV(x)
        let z = inProjZ(x).reshaped(B, S, nV, dv)
        let b = inProjB(x)
        let a = inProjA(x)

        let convState =
            cache?[0] ?? MLXArray.zeros([B, convKernelSize - 1, convDim], dtype: x.dtype)
        if let mask {
            mixed = MLX.where(expandedDimensions(mask, axis: -1), mixed, MLXArray.zeros(like: mixed))
        }
        let convInput = concatenated([convState, mixed], axis: 1)
        if let cache {
            cache[0] = contiguous(convInput[0..., (1 - convKernelSize)..., 0...])
        }
        let convOut = silu(conv1d(convInput))
        let parts = MLX.split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = parts[0].reshaped(B, S, nK, dk)
        var k = parts[1].reshaped(B, S, nK, dk)
        let v = parts[2].reshaped(B, S, nV, dv)

        let invScale = pow(Float(dk), -0.5)
        q = MLXArray(invScale * invScale).asType(x.dtype)
            * MLXFast.rmsNorm(q, weight: MLXArray.mlxNone, eps: 1e-6)
        k = MLXArray(invScale).asType(x.dtype)
            * MLXFast.rmsNorm(k, weight: MLXArray.mlxNone, eps: 1e-6)

        let (out, newState) = gatedDeltaUpdate(
            q: q, k: k, v: v, a: a, b: b, aLog: aLog, dtBias: dtBias,
            state: cache?[1], mask: mask)
        if let cache {
            cache[1] = newState
            cache.advance(S)
        }
        return outProj(norm(out, gate: z).reshaped(B, S, -1))
    }
}

final class Qwen4QSAIndexer: Module {
    let nHeads: Int
    let headDim: Int
    let tokenBudget: Int
    let compressRatio: Int
    let blockTopK: Int

    @ModuleInfo(key: "index_qk_proj") var indexQKProj: Linear
    @ModuleInfo(key: "q_layernorm") var qLayerNorm: Qwen4RMSNorm
    @ModuleInfo(key: "k_layernorm") var kLayerNorm: Qwen4RMSNorm
    let rope: MLXNN.RoPE
    let blockRope: MLXNN.RoPE

    init(_ args: Qwen4TextConfiguration) {
        nHeads = args.indexerHeads
        headDim = args.indexerHeadDim
        tokenBudget = args.indexerBudget
        compressRatio = args.indexerCompressRatio
        blockTopK = tokenBudget / compressRatio
        _indexQKProj.wrappedValue = Linear(
            args.hiddenSize, (nHeads + args.indexerKVHeads) * headDim, bias: false)
        _qLayerNorm.wrappedValue = Qwen4RMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kLayerNorm.wrappedValue = Qwen4RMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        let rotary = Int(Float(args.headDim) * args.partialRotaryFactor)
        rope = MLXNN.RoPE(dimensions: rotary, traditional: false, base: args.ropeTheta)
        blockRope = MLXNN.RoPE(
            dimensions: rotary, traditional: false, base: args.ropeTheta,
            scale: Float(args.indexerCompressRatio))
        super.init()
    }

    /// Add the new raw keys to the cache and record the compressed key of each new row.
    private func updateCache(_ rawK: MLXArray, cache: Qwen4IndexerCache) -> MLXArray {
        let S = rawK.dim(1)
        let r = compressRatio
        let keys = cache.appendRaw(rawK)
        let n = keys.dim(1)
        // Each new row gets the mean of the r rows that end at it; rows before 0 are zeros.
        let start = n - S - (r - 1)
        var rows = keys[0..., max(start, 0)..., 0...]
        if start < 0 {
            rows = padded(rows, widths: [IntOrPair((0, 0)), IntOrPair((-start, 0)), IntOrPair((0, 0))])
        }
        // Window i covers rows i ..< i + r of `rows`.
        let windows = (0 ..< r).map { j in rows[0..., j ..< (j + S), 0...].asType(.float32) }
        let pooled = windows.dropFirst().reduce(windows[0]) { $0 + $1 } / Float(r)
        let blockRows = rope(kLayerNorm(pooled.asType(keys.dtype)), offset: start)
        cache.appendBlock(blockRows)
        return keys
    }

    /// Returns (token positions, validity) per query, or nil when every key fits the budget.
    func callAsFunction(_ x: MLXArray, cache: Qwen4IndexerCache?) -> (MLXArray, MLXArray)? {
        let B = x.dim(0)
        let S = x.dim(1)
        let r = compressRatio
        let qk = indexQKProj(x)
        let split = nHeads * headDim
        var q = qk[0..., 0..., ..<split].reshaped(B, S, nHeads, headDim)
        var rawK = qk[0..., 0..., split...].reshaped(B, S, headDim)

        let offset = cache?.offset ?? 0
        if let cache {
            rawK = updateCache(rawK, cache: cache)
        }
        let kvLen = rawK.dim(1)
        if kvLen <= tokenBudget { return nil }

        let nBlocks = kvLen / r
        let blockKeys: MLXArray
        if let cache, let stored = cache.blockKeys {
            blockKeys = stored[0..., .stride(from: r - 1, to: nBlocks * r, by: r), 0...]
        } else {
            let blocks = rawK[0..., ..<(nBlocks * r), 0...].reshaped(B, nBlocks, r, headDim)
            let pooled = blocks.asType(.float32).mean(axis: 2).asType(rawK.dtype)
            blockKeys = blockRope(kLayerNorm(pooled))
        }

        q = qLayerNorm(q).transposed(0, 2, 1, 3)
        q = rope(q, offset: offset).asType(.float32)

        let nComplete = broadcast(
            ((MLXArray(Int32(offset + 1)) + MLXArray(0 ..< Int32(S))) / Int32(r)).asType(.int32),
            to: [B, S])
        let allVisible = offset + 1 >= nBlocks * r

        let k = min(blockTopK, nBlocks)
        let step = S <= 16 ? nBlocks : max(4096, k)
        var best: MLXArray?
        var ids: MLXArray?
        var s0 = 0
        while s0 < nBlocks {
            let s1 = min(nBlocks, s0 + step)
            let kb = blockKeys[0..., s0 ..< s1, 0...]
            var scores = matmul(
                q, kb.asType(.float32)[0..., .newAxis, 0..., 0...].swappedAxes(-1, -2))
            scores = maximum(scores, 0).sum(axis: 1) / sqrt(Float(headDim))
            var cols = MLXArray(Int32(s0) ..< Int32(s1))
            if !allVisible {
                scores = MLX.where(
                    cols .< expandedDimensions(nComplete, axis: -1), scores,
                    MLXArray(-Float.infinity))
            }
            cols = broadcast(cols, to: scores.shape)
            if let b = best, let i = ids {
                scores = concatenated([b, scores], axis: -1)
                cols = concatenated([i, cols], axis: -1)
            }
            let kk = min(k, scores.dim(-1))
            let top = argPartition(-scores, kth: kk - 1, axis: -1)[.ellipsis, ..<kk]
            best = takeAlong(scores, top, axis: -1)
            ids = takeAlong(cols, top, axis: -1)
            s0 = s1
        }

        // The picked blocks, then the query's own partial block.
        var allIds = concatenated([ids!, expandedDimensions(nComplete, axis: -1)], axis: -1)
        allIds = allIds.asType(.int32)
        let tok = (expandedDimensions(allIds, axis: -1) * Int32(r) + MLXArray(0 ..< Int32(r)))
            .reshaped(B, S, -1)
        let picked = concatenated(
            [best! .> -Float.infinity, MLXArray.ones([B, S, 1], dtype: .bool)], axis: -1)
        let positions = MLXArray(Int32(kvLen - S) ..< Int32(kvLen))
        let valid =
            repeated(picked, count: r, axis: -1)
            & (tok .<= expandedDimensions(positions, axis: -1))
        return (minimum(tok, Int32(kvLen - 1)), valid)
    }
}

/// The selection as a dense boolean mask [B, 1, S, kvLen].
private func qsaKeyMask(tok: MLXArray, valid: MLXArray, kvLen: Int) -> MLXArray {
    let B = tok.dim(0)
    let S = tok.dim(1)
    let dropped = MLX.where(valid, tok, MLXArray(Int32(kvLen)))
    let keep = MLXArray.zeros([B, S, kvLen + 1], dtype: .bool)
    let filled = putAlong(keep, dropped, values: MLXArray(true), axis: -1)
    return expandedDimensions(filled[0..., 0..., ..<kvLen], axis: 1)
}

final class Qwen4Attention: Module {
    let nHeads: Int
    let nKVHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: Qwen4RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: Qwen4RMSNorm
    @ModuleInfo(key: "indexer") var indexer: Qwen4QSAIndexer
    let rope: MLXNN.RoPE

    init(_ args: Qwen4TextConfiguration) {
        nHeads = args.attentionHeads
        nKVHeads = args.kvHeads
        headDim = args.headDim
        scale = pow(Float(headDim), -0.5)
        let d = args.hiddenSize
        _qProj.wrappedValue = Linear(d, nHeads * headDim * 2, bias: false)
        _kProj.wrappedValue = Linear(d, nKVHeads * headDim, bias: false)
        _vProj.wrappedValue = Linear(d, nKVHeads * headDim, bias: false)
        _oProj.wrappedValue = Linear(nHeads * headDim, d, bias: false)
        _qNorm.wrappedValue = Qwen4RMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kNorm.wrappedValue = Qwen4RMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _indexer.wrappedValue = Qwen4QSAIndexer(args)
        rope = MLXNN.RoPE(
            dimensions: Int(Float(headDim) * args.partialRotaryFactor), traditional: false,
            base: args.ropeTheta)
        super.init()
    }

    func callAsFunction(
        _ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: CacheList?
    ) -> MLXArray {
        let B = x.dim(0)
        let S = x.dim(1)
        let kvCache = cache?[0]
        let idxCache = cache?[1] as? Qwen4IndexerCache
        let offset = kvCache?.offset ?? 0

        let qg = qProj(x).reshaped(B, S, nHeads, -1).split(parts: 2, axis: -1)
        let gate = qg[1].reshaped(B, S, -1)
        var q = qNorm(qg[0]).transposed(0, 2, 1, 3)
        var k = kNorm(kProj(x).reshaped(B, S, nKVHeads, -1)).transposed(0, 2, 1, 3)
        var v = vProj(x).reshaped(B, S, nKVHeads, -1).transposed(0, 2, 1, 3)

        q = rope(q, offset: offset)
        k = rope(k, offset: offset)
        if let kvCache {
            (k, v) = kvCache.update(keys: k, values: v)
        }

        var attnMask = mask
        if let (tok, valid) = indexer(x, cache: idxCache) {
            attnMask = .array(qsaKeyMask(tok: tok, valid: valid, kvLen: k.dim(2)))
        }
        let out = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: attnMask
        )
        .transposed(0, 2, 1, 3).reshaped(B, S, -1)
        return oProj(out * sigmoid(gate))
    }
}

final class Qwen4MLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(dimensions: Int, hiddenDimensions: Int) {
        _gateProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _upProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _downProj.wrappedValue = Linear(hiddenDimensions, dimensions, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class Qwen4SparseMoeBlock: Module {
    let topK: Int
    @ModuleInfo(key: "gate") var gate: Linear
    @ModuleInfo(key: "switch_mlp") var switchMLP: SwitchGLU
    @ModuleInfo(key: "shared_expert") var sharedExpert: Qwen4MLP
    @ModuleInfo(key: "shared_expert_gate") var sharedExpertGate: Linear

    init(_ args: Qwen4TextConfiguration) {
        topK = args.numExpertsPerTok
        _gate.wrappedValue = Linear(args.hiddenSize, args.numExperts, bias: false)
        _switchMLP.wrappedValue = SwitchGLU(
            inputDims: args.hiddenSize, hiddenDims: args.moeIntermediateSize,
            numExperts: args.numExperts)
        _sharedExpert.wrappedValue = Qwen4MLP(
            dimensions: args.hiddenSize, hiddenDimensions: args.sharedExpertIntermediateSize)
        _sharedExpertGate.wrappedValue = Linear(args.hiddenSize, 1, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let logits = gate(x.asType(.float32))
        let kth = logits.dim(-1) - topK
        let idx = argPartition(logits, kth: kth, axis: -1)[.ellipsis, kth...]
        // Softmax of the top-k logits (the reference's renormalised top-k).
        let w = softmax(takeAlong(logits, idx, axis: -1), axis: -1)
        let y = switchMLP(x, idx)
        let routed = (y * expandedDimensions(w, axis: -1)).sum(axis: -2).asType(x.dtype)
        return routed + sigmoid(sharedExpertGate(x)) * sharedExpert(x)
    }
}

final class Qwen4GatedResidual: Module {
    let hc: Int
    let d: Int
    let lowrank: Int
    let useCombine: Bool

    @ModuleInfo(key: "hc_norm") var hcNorm: Qwen4RMSNorm
    @ModuleInfo(key: "input_mix_weight_down") var down: Linear
    @ModuleInfo(key: "input_mix_weight_up") var up: Linear

    init(_ args: Qwen4TextConfiguration, useCombine: Bool = true) {
        hc = args.hcCount
        d = args.hiddenSize
        lowrank = args.hcLowrank
        self.useCombine = useCombine
        let hcDim = hc * d
        _hcNorm.wrappedValue = Qwen4RMSNorm(
            dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _down.wrappedValue = Linear(hcDim, lowrank + (useCombine ? hc : 0), bias: false)
        _up.wrappedValue = Linear(lowrank, hcDim, bias: false)
        super.init()
    }

    /// Returns (mixed, inject); `inject` is nil for the final mixer.
    func callAsFunction(_ hyper: MLXArray) -> (MLXArray, MLXArray?) {
        let normed = hcNorm(hyper)
        let downOut = down(normed)
        var w = silu(downOut[.ellipsis, ..<lowrank] / Float(hc))
        w = sigmoid(up(w))
        let lead = Array(w.shape.dropLast())
        w = w.reshaped(lead + [hc, d])
        let mixed = (w * normed.reshaped(lead + [hc, d])).mean(axis: -2)
        if !useCombine { return (mixed, nil) }
        let inject = 2 * sigmoid(downOut[.ellipsis, lowrank...] / Float(hc))
        return (mixed, inject)
    }
}

private func qwen4Inject(_ hyper: MLXArray, _ x: MLXArray, _ inject: MLXArray) -> MLXArray {
    let lead = Array(x.shape.dropLast())
    let scaled = expandedDimensions(x, axis: -2) * expandedDimensions(inject, axis: -1)
    return hyper + scaled.reshaped(lead + [-1])
}

final class Qwen4PLELayer: Module {
    let d: Int
    let hc: Int
    let layerIndex: Int
    let convStateLen: Int
    let ngramSize: Int
    let eosTokenId: Int
    let config: Qwen4TextConfiguration
    var store: Qwen4NGramStore?

    @ModuleInfo(key: "key_proj") var keyProj: Linear
    @ModuleInfo(key: "value_proj") var valueProj: Linear
    @ModuleInfo(key: "norm_key") var normKey: Qwen4RMSNorm
    @ModuleInfo(key: "norm_query") var normQuery: Qwen4RMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: Qwen4RMSNorm
    @ModuleInfo(key: "conv1d") var conv1d: Conv1d

    init(_ args: Qwen4TextConfiguration, pleIndex: Int, modelLayer: Int) {
        d = args.hiddenSize
        hc = args.hcCount
        layerIndex = modelLayer
        config = args
        ngramSize = args.ngramSize
        eosTokenId = args.eosTokenIds[0]
        let hcDim = d * hc
        let k = args.pleConvKernelSize
        let dilation = args.ngramSize
        convStateLen = (k - 1) * dilation
        self.pleIndex = pleIndex
        _keyProj.wrappedValue = Linear(args.pleEmbedDim, hcDim, bias: false)
        _valueProj.wrappedValue = Linear(args.pleEmbedDim, d, bias: false)
        _normKey.wrappedValue = Qwen4RMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _normQuery.wrappedValue = Qwen4RMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _normConv.wrappedValue = Qwen4RMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _conv1d.wrappedValue = Conv1d(
            inputChannels: hcDim, outputChannels: hcDim, kernelSize: k, stride: 1, padding: 0,
            dilation: dilation, groups: hcDim, bias: false)
        super.init()
    }

    let pleIndex: Int

    private func embedding(ids: MLXArray, cache: ArraysCache?) throws -> MLXArray {
        let n = ngramSize
        let eos = Int32(eosTokenId)
        let B = ids.dim(0)
        let prev: MLXArray
        if let cached = cache?[3] {
            prev = cached
        } else {
            prev = MLXArray.full([B, n - 1], values: MLXArray(eos), dtype: ids.dtype)
        }
        let history = concatenated([prev, ids.asType(ids.dtype)], axis: 1)
        if let cache {
            cache[3] = contiguous(history[0..., (-(n - 1))...])
        }
        if store == nil {
            store = try Qwen4NGramStore.make(config: config, pleIndex: pleIndex, modelLayer: layerIndex)
        }
        return try store!.embed(history: history.asType(.int32))
    }

    func callAsFunction(
        _ hidden: MLXArray, ids: MLXArray, cache: ArraysCache?, mask: MLXArray?
    ) throws -> MLXArray {
        var ids = ids
        if let mask {
            ids = MLX.where(mask, ids, MLXArray(Int32(eosTokenId)))
        }
        let emb = try embedding(ids: ids, cache: cache).asType(hidden.dtype)

        var key = normKey(keyProj(emb))
        let lead = Array(key.shape.dropLast())
        key = key.reshaped(lead + [hc, d])
        let value = valueProj(emb)
        let query = normQuery(hidden).reshaped(lead + [hc, d])

        var gate = (key * query).sum(axis: -1, keepDims: true) / sqrt(Float(d))
        gate = sqrt(maximum(abs(gate), 1e-6)) * sign(gate)
        var gated = sigmoid(gate) * expandedDimensions(value, axis: -2)
        gated = gated.reshaped(lead + [-1])
        if let mask {
            gated = MLX.where(expandedDimensions(mask, axis: -1), gated, MLXArray.zeros(like: gated))
        }
        return gated + shortConv(normConv(gated), cache: cache)
    }

    private func shortConv(_ x: MLXArray, cache: ArraysCache?) -> MLXArray {
        let n = convStateLen
        let state = cache?[2] ?? MLXArray.zeros([x.dim(0), n, x.dim(-1)], dtype: x.dtype)
        let full = concatenated([state, x], axis: 1)
        if let cache {
            cache[2] = contiguous(full[0..., (-n)..., 0...])
        }
        return silu(conv1d(full))
    }
}

final class Qwen4DecoderLayer: Module {
    let isLinear: Bool

    @ModuleInfo(key: "linear_attn") var linearAttn: Qwen4GatedDeltaNet?
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen4Attention?
    @ModuleInfo(key: "mlp") var mlp: Qwen4SparseMoeBlock
    @ModuleInfo(key: "ple") var ple: Qwen4PLELayer?
    @ModuleInfo(key: "attn_hyper_connection") var attnHyper: Qwen4GatedResidual
    @ModuleInfo(key: "mlp_hyper_connection") var mlpHyper: Qwen4GatedResidual

    init(_ args: Qwen4TextConfiguration, layerIdx: Int) {
        isLinear = args.layerTypes[layerIdx] == "linear_attention"
        if isLinear {
            _linearAttn.wrappedValue = Qwen4GatedDeltaNet(args)
        } else {
            _selfAttn.wrappedValue = Qwen4Attention(args)
        }
        _mlp.wrappedValue = Qwen4SparseMoeBlock(args)
        // `ple_layer_ids` counts layers from 1.
        if let pleIndex = args.pleLayerIds.firstIndex(of: layerIdx + 1) {
            _ple.wrappedValue = Qwen4PLELayer(args, pleIndex: pleIndex, modelLayer: layerIdx)
        }
        _attnHyper.wrappedValue = Qwen4GatedResidual(args)
        _mlpHyper.wrappedValue = Qwen4GatedResidual(args)
        super.init()
    }

    func callAsFunction(
        _ hIn: MLXArray,
        attentionMask: MLXFast.ScaledDotProductAttentionMaskMode,
        ssmMask: MLXArray?,
        cache: KVCache?,
        ids: MLXArray
    ) throws -> MLXArray {
        var h = hIn
        if let ple {
            h = h + (try ple(h, ids: ids, cache: cache as? ArraysCache, mask: ssmMask))
        }
        var (x, inject) = attnHyper(h)
        if isLinear {
            x = linearAttn!(x, mask: ssmMask, cache: cache as? ArraysCache)
        } else {
            x = selfAttn!(x, mask: attentionMask, cache: cache as? CacheList)
        }
        h = qwen4Inject(h, x, inject!)

        (x, inject) = mlpHyper(h)
        return qwen4Inject(h, mlp(x), inject!)
    }
}

// MARK: - Model

public class Qwen4ModelInner: Module {
    let hc: Int
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    fileprivate let layers: [Qwen4DecoderLayer]
    @ModuleInfo(key: "hyper_connection_mixer") var mixer: Qwen4GatedResidual
    let firstAttention: Int
    let firstLinear: Int

    init(_ args: Qwen4TextConfiguration) {
        hc = args.hcCount
        _embedTokens.wrappedValue = Embedding(
            embeddingCount: args.vocabularySize, dimensions: args.hiddenSize)
        layers = (0 ..< args.hiddenLayers).map { Qwen4DecoderLayer(args, layerIdx: $0) }
        _mixer.wrappedValue = Qwen4GatedResidual(args, useCombine: false)
        firstAttention = args.layerTypes.firstIndex(of: "full_attention") ?? 0
        firstLinear = args.layerTypes.firstIndex(of: "linear_attention") ?? 0
        super.init()
    }

    func callAsFunction(_ ids: MLXArray, cache: [KVCache?]?) throws -> MLXArray {
        var h = embedTokens(ids)
        let caches = cache ?? Array(repeating: nil as KVCache?, count: layers.count)

        let attnCache = (caches[firstAttention] as? CacheList)?[0]
        let attnMask = createAttentionMask(h: h, cache: attnCache)
        let ssmMask = (caches[firstLinear] as? ArraysCache)?.makeMask(N: h.dim(1))

        h = tiled(h, repetitions: [1, 1, hc])
        for (li, (layer, c)) in zip(layers, caches).enumerated() {
            if Qwen4Debug.trace { FileHandle.standardError.write(Data("layer \(li) linear=\(layer.isLinear)\n".utf8)) }
            h = try layer(
                h, attentionMask: attnMask, ssmMask: ssmMask, cache: c, ids: ids)
        }
        return mixer(h).0
    }
}

public class Qwen4TextModel: Module, LLMModel, KVCacheDimensionProvider {
    public let vocabularySize: Int
    public let kvHeads: [Int]
    let configuration: Qwen4TextConfiguration

    let model: Qwen4ModelInner
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    public init(_ args: Qwen4TextConfiguration) {
        configuration = args
        vocabularySize = args.vocabularySize
        kvHeads = (0 ..< args.hiddenLayers).map { _ in args.kvHeads }
        model = Qwen4ModelInner(args)
        if !args.tieWordEmbeddings {
            _lmHead.wrappedValue = Linear(args.hiddenSize, args.vocabularySize, bias: false)
        }
        super.init()
    }

    public func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        do {
            let out = try model(inputs, cache: cache)
            if let lmHead { return lmHead(out) }
            return model.embedTokens.asLinear(out)
        } catch {
            fatalError("Qwen4 forward failed: \(error)")
        }
    }

    public func newCache(parameters: GenerateParameters?) -> [KVCache] {
        model.layers.map { layer -> KVCache in
            if layer.isLinear {
                return ArraysCache(size: layer.ple == nil ? 2 : 4)
            }
            return CacheList(KVCacheSimple(), Qwen4IndexerCache())
        }
    }
}

extension Qwen4TextModel: LoRAModel {
    public var loraLayers: [Module] { model.layers }
}

public class Qwen4Model: Module, LLMModel, KVCacheDimensionProvider, ModelDirectoryAware {
    public let vocabularySize: Int
    public let kvHeads: [Int]
    let configuration: Qwen4TextConfiguration

    @ModuleInfo(key: "language_model") var languageModel: Qwen4TextModel

    public init(_ args: Qwen4Configuration) {
        configuration = args.textConfig
        let text = Qwen4TextModel(args.textConfig)
        vocabularySize = text.vocabularySize
        kvHeads = text.kvHeads
        _languageModel.wrappedValue = text
        super.init()
    }

    public func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        languageModel(inputs, cache: cache)
    }

    public func newCache(parameters: GenerateParameters?) -> [KVCache] {
        languageModel.newCache(parameters: parameters)
    }

    public func setModelDirectory(_ url: URL) {
        Qwen4NGramStore.modelDirectory = url
    }

    // Norms that the checkpoint stores as `w` for a `1 + w` scale.
    private static let foldOne = [
        "q_layernorm.weight", "k_layernorm.weight", "q_norm.weight", "k_norm.weight",
        "hc_norm.weight", "norm_key.weight", "norm_query.weight", "norm_conv.weight",
    ]

    public func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        // mlx-vlm style checkpoints (flat `language_model.` layout, `shards.N` tables) store
        // the norms as `w`; others already hold `1 + w`.
        let fold = weights.keys.contains {
            $0.hasPrefix("language_model.") && $0.contains(".ngram_embedding.shards.")
        }

        var out = [String: MLXArray]()
        for (key, value) in weights {
            // Not in the text-only port: the MTP head and the vision tower.
            if key.hasPrefix("mtp.") || key.hasPrefix("model.mtp.") { continue }
            if key.hasPrefix("vision_tower.") || key.hasPrefix("model.visual.")
                || key.hasPrefix("visual.")
            {
                continue
            }
            // The n-gram tables are read straight from disk, never loaded.
            if key.contains(".ngram_embedding.") || key.hasSuffix("ple_embedding.layer_multipliers")
                || key.hasSuffix("ple_embedding.ngram_heads_vocab_sizes")
                || key.hasSuffix("ple_embedding.ngram_heads_offsets")
            {
                continue
            }

            var k = key
            if k.hasPrefix("model.language_model.") {
                k = "language_model.model." + k.dropFirst("model.language_model.".count)
            } else if !k.hasPrefix("language_model.") {
                k = "language_model." + k
            }

            // Experts stacked as (E, out, in); gate_up_proj holds gate, then up.
            if k.hasSuffix("mlp.experts.gate_up_proj") {
                let base = String(k.dropLast("experts.gate_up_proj".count))
                let mid = value.dim(-2) / 2
                out[base + "switch_mlp.gate_proj.weight"] = value[.ellipsis, ..<mid, 0...]
                out[base + "switch_mlp.up_proj.weight"] = value[.ellipsis, mid..., 0...]
                continue
            }
            if k.hasSuffix("mlp.experts.down_proj") {
                let base = String(k.dropLast("experts.down_proj".count))
                out[base + "switch_mlp.down_proj.weight"] = value
                continue
            }

            var v = value
            // torch (C, 1, K) -> mlx (C, K, 1); a converted weight has shape[1] > 1.
            if k.hasSuffix("conv1d.weight"), v.ndim == 3, v.dim(1) == 1 {
                v = v.transposed(0, 2, 1)
            }
            if fold, Self.foldOne.contains(where: { k.hasSuffix($0) }) {
                v = 1.0 + v
            }
            out[k] = v
        }

        // Merge the checkpoint's block-inject linear into the mix-down linear.
        for k in out.keys.filter({ $0.hasSuffix("block_inject_weight.weight") }) {
            let p = String(k.dropLast("block_inject_weight.weight".count))
            let down = p + "input_mix_weight_down"
            for name in ["weight", "scales", "biases"] {
                if let a = out[down + "." + name], let b = out[p + "block_inject_weight." + name] {
                    out[down + "." + name] = concatenated([a, b], axis: -2)
                    out[p + "block_inject_weight." + name] = nil
                }
            }
        }
        return out
    }
}

extension Qwen4Model: LoRAModel {
    public var loraLayers: [Module] { languageModel.model.layers }
}

enum Qwen4Debug {
    static let trace = ProcessInfo.processInfo.environment["QWEN4_TRACE"] != nil
}
