//
//  CompactCache.swift
//  CheckpointKit
//
//  The "on-device copy" of a checkpoint: the networks with a quantized U-Net,
//  saved in the MLX network's own layout. Its safetensors metadata says what
//  it is, so it can be recognised from the header alone.
//

import Foundation

public struct CompactCacheInfo: Equatable, Sendable {
    public static let format = "ari-mlx-checkpoint-cache"
    public static let version = "1"

    public var family: CheckpointFamily
    public var prediction: CheckpointPrediction
    public var unetBits: Int

    public init(family: CheckpointFamily, prediction: CheckpointPrediction, unetBits: Int) {
        self.family = family
        self.prediction = prediction
        self.unetBits = unetBits
    }

    public var metadata: [String: String] {
        [
            "ari.format": Self.format,
            "ari.version": Self.version,
            "ari.family": family.rawValue,
            "ari.prediction": prediction.rawValue,
            "ari.unet_bits": String(unetBits),
        ]
    }

    public init?(metadata: [String: String]) {
        guard metadata["ari.format"] == Self.format,
              metadata["ari.version"] == Self.version,
              let family = metadata["ari.family"].flatMap(CheckpointFamily.init(rawValue:)),
              let prediction = metadata["ari.prediction"].flatMap(CheckpointPrediction.init(rawValue:)),
              let bits = metadata["ari.unet_bits"].flatMap(Int.init), [4, 8].contains(bits)
        else { return nil }
        self.init(family: family, prediction: prediction, unetBits: bits)
    }

    /// Reads only the header of a cache file.
    public static func read(fileAt url: URL) -> CompactCacheInfo? {
        guard let header = try? SafetensorsHeader.read(from: url) else { return nil }
        return CompactCacheInfo(metadata: header.metadata)
    }

    /// About how big the cache of a checkpoint will be: the U-Net (≈74 % of
    /// an XL checkpoint's parameters) at `bits` plus group scales, the rest at
    /// 16 bits.
    public static func estimatedBytes(parameterCount: Int, family: CheckpointFamily, bits: Int) -> Int64 {
        let unetShare = family == .sdxl ? 0.74 : 0.80
        let unet = Double(parameterCount) * unetShare
        let rest = Double(parameterCount) - unet
        let unetBytes = unet * Double(bits) / 8 * 1.07  // scales and biases per group of 64
        // Measured: an XL cache at 4 bits is 3.5 GB (VAE kept whole, both encoders).
        return Int64((unetBytes + rest * 2) * 1.17)
    }
}
