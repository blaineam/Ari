//
//  Qwen4NGramStore.swift
//  mlx-swift-lm
//
//  Reads Qwen4's n-gram embedding rows straight from the memory-mapped safetensors files.
//
//  The n-gram tables are 12.8 GB at 4-bit but each token touches only (ngram_size - 1) *
//  heads_per_ngram rows, so the tables never need to be resident. This is the "SSD n-gram
//  offload": the OS pages in just the rows that are read, and can drop them again under
//  memory pressure. Resident weights fall from ~35 GB to ~22 GB.
//

import Foundation
import MLX

enum Qwen4NGramError: Error, CustomStringConvertible {
    case missingModelDirectory
    case missingTensor(String)
    case badHeader(String)
    case unsupportedDType(String)

    var description: String {
        switch self {
        case .missingModelDirectory:
            return "Qwen4 n-gram store: model directory was not provided before the first forward pass"
        case .missingTensor(let k): return "Qwen4 n-gram store: tensor not found: \(k)"
        case .badHeader(let f): return "Qwen4 n-gram store: unreadable safetensors header in \(f)"
        case .unsupportedDType(let d): return "Qwen4 n-gram store: unsupported dtype \(d)"
        }
    }
}

/// One memory-mapped safetensors file and its parsed header.
private final class SafetensorsFile: @unchecked Sendable {
    struct Entry {
        let dtype: String
        let shape: [Int]
        let start: Int  // absolute byte offset in the file
        let end: Int
    }

    let data: Data
    let entries: [String: Entry]

    init(url: URL) throws {
        // `.alwaysMapped` keeps the file on disk; pages are loaded on first touch.
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count > 8 else { throw Qwen4NGramError.badHeader(url.lastPathComponent) }
        let headerLength = data.withUnsafeBytes { raw -> Int in
            Int(raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self).littleEndian)
        }
        guard 8 + headerLength <= data.count,
            let json = try JSONSerialization.jsonObject(
                with: data.subdata(in: 8 ..< 8 + headerLength)) as? [String: Any]
        else { throw Qwen4NGramError.badHeader(url.lastPathComponent) }
        let base = 8 + headerLength
        var parsed = [String: Entry]()
        for (name, value) in json where name != "__metadata__" {
            guard let info = value as? [String: Any],
                let dtype = info["dtype"] as? String,
                let shape = info["shape"] as? [Int],
                let offsets = info["data_offsets"] as? [Int], offsets.count == 2
            else { continue }
            parsed[name] = Entry(
                dtype: dtype, shape: shape, start: base + offsets[0], end: base + offsets[1])
        }
        entries = parsed
    }
}

/// Process-wide cache of mapped files, so every PLE layer shares one mapping per file.
private final class SafetensorsCache: @unchecked Sendable {
    static let shared = SafetensorsCache()
    private let lock = NSLock()
    private var files = [URL: SafetensorsFile]()

    func file(_ url: URL) throws -> SafetensorsFile {
        lock.lock()
        defer { lock.unlock() }
        if let f = files[url] { return f }
        let f = try SafetensorsFile(url: url)
        files[url] = f
        return f
    }
}

// MARK: - Hash helpers (match mlx_lm/models/qwen4_exp/layers.py)

private let gamma: UInt64 = 0x9E37_79B9_7F4A_7C15
private let mix1: UInt64 = 0xBF58_476D_1CE4_E5B9
private let mix2: UInt64 = 0x94D0_49BB_1331_11EB
private let prime1: UInt64 = 10007

private func splitmix64(_ x: UInt64) -> UInt64 {
    var v = x &+ gamma
    v = (v ^ (v >> 30)) &* mix1
    v = (v ^ (v >> 27)) &* mix2
    return v ^ (v >> 31)
}

private func isPrime(_ v: Int) -> Bool {
    if v < 2 { return false }
    if v % 2 == 0 { return v == 2 }
    var d = 3
    while d * d <= v {
        if v % d == 0 { return false }
        d += 2
    }
    return true
}

private func nthPrimeAfter(_ start: Int, count: Int) -> Int {
    var p = start
    for _ in 0 ..< count {
        p += 1
        while !isPrime(p) { p += 1 }
    }
    return p
}

// MARK: - Store

final class Qwen4NGramStore: @unchecked Sendable {
    /// Set by `loadWeights` (through `ModelDirectoryAware`) before the first forward pass.
    nonisolated(unsafe) static var modelDirectory: URL?

    private let ngramSize: Int
    private let headsPerNgram: Int
    private let ngramHeads: Int
    private let eos: Int64
    private let headDim: Int
    private let sizes: [Int64]
    private let offsets: [Int]
    private let mults: [Int64]

    private let rowsPerShard: Int
    private let shards: [Shard]
    private let bits: Int
    private let groupSize: Int
    private let packedCols: Int
    private let scaleCols: Int

    private struct Shard {
        let weight: SafetensorsFile
        let weightEntry: SafetensorsFile.Entry
        let scales: SafetensorsFile.Entry
        let biases: SafetensorsFile.Entry
        let file: SafetensorsFile
    }

    static func make(config: Qwen4TextConfiguration, pleIndex: Int, modelLayer: Int) throws
        -> Qwen4NGramStore
    {
        guard let dir = modelDirectory else { throw Qwen4NGramError.missingModelDirectory }
        return try Qwen4NGramStore(
            config: config, pleIndex: pleIndex, modelLayer: modelLayer, directory: dir)
    }

    init(config: Qwen4TextConfiguration, pleIndex: Int, modelLayer: Int, directory: URL) throws {
        ngramSize = config.ngramSize
        headsPerNgram = config.headsPerNgram
        ngramHeads = (ngramSize - 1) * headsPerNgram
        eos = Int64(config.eosTokenIds[0])
        headDim = config.pleEmbedDim / ngramHeads

        var sizes = [Int64]()
        var offsets = [Int]()
        var total = 0
        for h in 0 ..< ngramHeads {
            let g = pleIndex * ngramHeads + h
            let s = nthPrimeAfter(config.ngramVocabSizeBase - 1, count: g + 1)
            sizes.append(Int64(s))
            offsets.append(total)
            total += s
        }
        self.sizes = sizes
        self.offsets = offsets

        let seed = UInt64(config.seed) &+ prime1 &* UInt64(pleIndex)
        let half = max(1, Int64.max / Int64(max(config.vocabularySize, 1)) / 2)
        self.mults = (0 ..< ngramSize).map { i in
            let h = splitmix64(seed &+ gamma &* UInt64(i + 1))
            return Int64(2 * (h % UInt64(half)) + 1)
        }

        // Locate every shard of this layer's table through the checkpoint index.
        let indexURL = directory.appendingPathComponent("model.safetensors.index.json")
        let indexJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: indexURL))
        guard let weightMap = (indexJSON as? [String: Any])?["weight_map"] as? [String: String]
        else { throw Qwen4NGramError.badHeader("model.safetensors.index.json") }

        let prefix = "language_model.model.layers.\(modelLayer).ple.ple_embedding.ngram_embedding.shards."
        var shardFiles = [(Int, String)]()
        for (key, file) in weightMap where key.hasPrefix(prefix) && key.hasSuffix(".weight") {
            let middle = key.dropFirst(prefix.count).dropLast(".weight".count)
            if let i = Int(middle) { shardFiles.append((i, file)) }
        }
        shardFiles.sort { $0.0 < $1.0 }
        guard !shardFiles.isEmpty else { throw Qwen4NGramError.missingTensor(prefix + "0.weight") }

        var built = [Shard]()
        for (i, fileName) in shardFiles {
            let file = try SafetensorsCache.shared.file(directory.appendingPathComponent(fileName))
            guard let w = file.entries[prefix + "\(i).weight"],
                let s = file.entries[prefix + "\(i).scales"],
                let b = file.entries[prefix + "\(i).biases"]
            else { throw Qwen4NGramError.missingTensor(prefix + "\(i).*") }
            built.append(Shard(weight: file, weightEntry: w, scales: s, biases: b, file: file))
        }
        shards = built
        let first = built[0]
        rowsPerShard = first.weightEntry.shape[0]
        packedCols = first.weightEntry.shape[1]
        scaleCols = first.scales.shape[1]
        // weight is uint32 packed: cols * 32 / bits == headDim
        bits = packedCols * 32 / headDim
        groupSize = headDim / scaleCols
        guard first.weightEntry.dtype == "U32",
            first.scales.dtype == "BF16" || first.scales.dtype == "F16"
        else { throw Qwen4NGramError.unsupportedDType(first.weightEntry.dtype) }
    }

    /// `history` is [B, (ngramSize - 1) + S] int32: the previous tokens, then the new ones.
    /// Returns [B, S, ngramHeads * headDim].
    func embed(history: MLXArray) throws -> MLXArray {
        let B = history.dim(0)
        let n = ngramSize
        let total = history.dim(1)
        let S = total - (n - 1)
        let flat = history.asArray(Int32.self).map { Int64($0) }

        // rows[b][s][head] -> row index inside that head's table.
        var rowIndex = [Int](repeating: 0, count: B * S * ngramHeads)
        for b in 0 ..< B {
            for s in 0 ..< S {
                // tokens[0] = x[t], tokens[1] = x[t-1], ...; older tokens past an EOS read as EOS.
                var tokens = [Int64](repeating: 0, count: n)
                tokens[0] = flat[b * total + (n - 1) + s]
                tokens[1] = flat[b * total + (n - 2) + s]
                if n > 2 {
                    for k in 2 ..< n {
                        let older = flat[b * total + (n - 1 - k) + s]
                        tokens[k] = tokens[k - 1] == eos ? eos : older
                    }
                }
                var mixed = tokens[0] &* mults[0]
                for k in 1 ..< n {
                    mixed ^= tokens[k] &* mults[k]
                    let lo = (k - 1) * headsPerNgram
                    for h in 0 ..< headsPerNgram {
                        rowIndex[(b * S + s) * ngramHeads + lo + h] = Int(mixed % sizes[lo + h])
                    }
                }
            }
        }

        let count = rowIndex.count
        let wRow = packedCols * 4
        let sRow = scaleCols * 2
        var wBytes = Data(count: count * wRow)
        var sBytes = Data(count: count * sRow)
        var bBytes = Data(count: count * sRow)
        wBytes.withUnsafeMutableBytes { wDst in
            sBytes.withUnsafeMutableBytes { sDst in
                bBytes.withUnsafeMutableBytes { bDst in
                    for i in 0 ..< count {
                        let head = i % ngramHeads
                        let global = offsets[head] + rowIndex[i]
                        let shard = shards[global / rowsPerShard]
                        let local = global % rowsPerShard
                        copyRow(shard.weight.data, shard.weightEntry.start + local * wRow, wRow, wDst, i * wRow)
                        copyRow(shard.file.data, shard.scales.start + local * sRow, sRow, sDst, i * sRow)
                        copyRow(shard.file.data, shard.biases.start + local * sRow, sRow, bDst, i * sRow)
                    }
                }
            }
        }

        let scaleType: DType = shards[0].scales.dtype == "BF16" ? .bfloat16 : .float16
        let w = MLXArray(wBytes, [count, packedCols], dtype: .uint32)
        let sc = MLXArray(sBytes, [count, scaleCols], dtype: scaleType)
        let bi = MLXArray(bBytes, [count, scaleCols], dtype: scaleType)
        let rows = dequantized(w, scales: sc, biases: bi, groupSize: groupSize, bits: bits)
        return rows.reshaped(B, S, ngramHeads * headDim)
    }

    private func copyRow(
        _ src: Data, _ srcOffset: Int, _ length: Int, _ dst: UnsafeMutableRawBufferPointer,
        _ dstOffset: Int
    ) {
        src.withUnsafeBytes { raw in
            dst.baseAddress!.advanced(by: dstOffset).copyMemory(
                from: raw.baseAddress!.advanced(by: srcOffset), byteCount: length)
        }
    }
}
