//
//  TiledDecode.swift
//  MLXDiffusionKit
//
//  The VAE decode in tiles, for machines where the whole-picture decode
//  doesn't fit beside everything else.
//
//  A plain tiled decode (each tile through the whole decoder, overlaps
//  blended) changes the picture: the decoder's mid block attends over the
//  whole latent, and every GroupNorm normalizes with statistics of the whole
//  feature map. A tile sees only itself, so its colours and contrast drift.
//  This one matches the whole-picture decode:
//
//  1. The low-resolution front — conv_in, the mid block with its attention,
//     and the first up block — runs on the whole latent. It is small: at
//     1152 pixels its largest map is 288×288×512 in bfloat16, 85 MB.
//  2. The rest runs one layer at a time over a grid of tiles. The map
//     between layers is held as the grid's cores (no overlap, so no more
//     than the map itself); each step gathers a tile with the one-pixel
//     border its 3×3 convolution needs from the neighbouring cores, runs,
//     and keeps the core. Nothing is blended and there is no seam.
//  3. GroupNorm gets the WHOLE map's statistics: a norm's input is a grid
//     the step before finished, so its mean and variance are gathered over
//     every core first (Chan's parallel update), then applied per tile.
//     Gathering them from a locally-normalized pass and correcting does not
//     work — the last layers' variances run to tens of millions and every
//     early error is amplified (tried: 5/255 mean error after one
//     correction, 43/255 after two).
//
//  Peak: about three maps of the largest layer (a resnet's input, its
//  middle and its output) plus one tile's working set, instead of every
//  intermediate of the whole picture at once.
//

import Foundation
import MLX
import MLXNN

/// How the VAE decodes in tiles.
public struct VAETiling: Sendable, Equatable {
    /// A tile's side, in latent pixels (8 picture pixels each).
    public var tileSize: Int

    public init(tileSize: Int = 32) {
        self.tileSize = max(8, tileSize)
    }

    public static let standard = VAETiling()
}

/// Running per-group mean and variance over many tiles (Chan et al.'s
/// parallel update, in Double).
struct GroupStatistics {
    var count: Double = 0
    var mean: [Double] = []
    var m2: [Double] = []

    mutating func add(count n: Double, mean tileMean: [Float], variance tileVariance: [Float]) {
        guard n > 0 else { return }
        if count == 0 {
            count = n
            mean = tileMean.map(Double.init)
            m2 = tileVariance.map { Double($0) * n }
            return
        }
        let total = count + n
        for g in mean.indices {
            let delta = Double(tileMean[g]) - mean[g]
            mean[g] += delta * n / total
            m2[g] += Double(tileVariance[g]) * n + delta * delta * count * n / total
        }
        count = total
    }

    var variance: [Double] { m2.map { $0 / max(count, 1) } }
}

/// A feature map held as a grid of non-overlapping cores.
struct TileGrid {
    var cores: [[MLXArray]]

    var rows: Int { cores.count }
    var columns: Int { cores.first?.count ?? 0 }

    /// Cuts `map` ([1, H, W, C]) into cores of `size`.
    init(_ map: MLXArray, size: Int) {
        let height = map.dim(1)
        let width = map.dim(2)
        cores = stride(from: 0, to: height, by: size).map { top in
            stride(from: 0, to: width, by: size).map { left in
                map[0..., top ..< min(height, top + size), left ..< min(width, left + size), 0...]
            }
        }
    }

    init(cores: [[MLXArray]]) {
        self.cores = cores
    }

    /// Core (row, column) with `border` pixels of its neighbours around it
    /// (none past the map's edge), and where the core starts inside it.
    func gather(_ row: Int, _ column: Int, border: Int) -> (tile: MLXArray, top: Int, left: Int) {
        func band(_ r: Int) -> MLXArray {
            var pieces: [MLXArray] = []
            if column > 0 {
                let core = cores[r][column - 1]
                pieces.append(core[0..., 0..., (core.dim(2) - border)..., 0...])
            }
            pieces.append(cores[r][column])
            if column + 1 < columns {
                pieces.append(cores[r][column + 1][0..., 0..., ..<border, 0...])
            }
            return pieces.count == 1 ? pieces[0] : concatenated(pieces, axis: 2)
        }
        var bands: [MLXArray] = []
        if row > 0 {
            let above = band(row - 1)
            bands.append(above[0..., (above.dim(1) - border)..., 0..., 0...])
        }
        bands.append(band(row))
        if row + 1 < rows {
            bands.append(band(row + 1)[0..., ..<border, 0..., 0...])
        }
        let tile = bands.count == 1 ? bands[0] : concatenated(bands, axis: 1)
        return (tile, row > 0 ? border : 0, column > 0 ? border : 0)
    }

    /// Mean and variance per group over the whole map.
    func statistics(groups: Int) -> (mean: MLXArray, variance: MLXArray) {
        var total = GroupStatistics()
        for row in cores {
            for core in row {
                let (batch, height, width, channels) = core.shape4
                let values = core.asType(.float32).reshaped(batch, height * width, groups, channels / groups)
                let coreMean = mean(values, axes: [1, 3])
                let coreVariance = variance(values, axes: [1, 3])
                eval(coreMean, coreVariance)
                total.add(
                    count: Double(height * width * (channels / groups)),
                    mean: coreMean.asArray(Float.self), variance: coreVariance.asArray(Float.self)
                )
            }
        }
        return (MLXArray(total.mean.map(Float.init)), MLXArray(total.variance.map(Float.init)))
    }

    /// Runs `step` on every tile (with `border` pixels of context) and keeps
    /// each result's core; `scale` is how much the step enlarges the map.
    func map(
        border: Int, scale: Int = 1, shouldContinue: () -> Bool,
        _ step: (MLXArray, _ row: Int, _ column: Int) -> MLXArray
    ) throws -> TileGrid {
        var out: [[MLXArray]] = []
        for row in 0 ..< rows {
            var line: [MLXArray] = []
            for column in 0 ..< columns {
                guard shouldContinue() else { throw CheckpointPipelineError.cancelled }
                let (tile, top, left) = gather(row, column, border: border)
                let core = cores[row][column]
                let result = step(tile, row, column)
                let y0 = top * scale
                let x0 = left * scale
                let kept = result[0..., y0 ..< y0 + core.dim(1) * scale, x0 ..< x0 + core.dim(2) * scale, 0...]
                eval(kept)
                line.append(kept)
            }
            out.append(line)
        }
        return TileGrid(cores: out)
    }
}

/// GroupNorm with given statistics (bfloat16 in and out; the arithmetic in
/// float32, as MLXFast.layerNorm does it).
func groupNorm(_ x: MLXArray, _ norm: GroupNorm, mean groupMean: MLXArray, variance groupVariance: MLXArray) -> MLXArray {
    let (batch, height, width, channels) = x.shape4
    let groups = norm.groupCount
    var y = x.asType(.float32).reshaped(batch, height * width, groups, channels / groups)
    y = (y - groupMean.reshaped(1, 1, groups, 1)) * rsqrt(groupVariance.reshaped(1, 1, groups, 1) + norm.eps)
    y = y.reshaped(batch, height, width, channels).asType(x.dtype)
    if let weight = norm.weight { y = y * weight }
    if let bias = norm.bias { y = y + bias }
    return y
}

extension Autoencoder {

    /// The whole-latent front of the decoder: everything through the first
    /// up block. Returns the feature map the tiles are cut from.
    func decodeFront(_ z: MLXArray) -> MLXArray {
        var x = postQuantProjection(z / scalingFactor)
        x = decoder.convIn(x)
        x = decoder.midBlocks.0(x)
        x = decoder.midBlocks.1(x)
        x = decoder.midBlocks.2(x)
        eval(x)
        if let first = decoder.upBlocks.first {
            x = first(x)
            eval(x)
        }
        return x
    }

    /// Decodes `z` ([1, h, w, 4], latent scale) in tiles to 8-bit RGB,
    /// row-major, `h * 8` by `w * 8`. `shouldContinue` is asked between
    /// tiles; returning false throws `cancelled`.
    func decodeTiled(
        _ z: MLXArray, tiling: VAETiling, shouldContinue: () -> Bool = { true }
    ) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let front = decodeFront(z)
        let frontPerLatent = front.dim(1) / max(1, z.dim(1))
        var grid = TileGrid(front, size: tiling.tileSize * frontPerLatent)

        for block in decoder.upBlocks.dropFirst() {
            for resnet in block.resnets {
                let input = grid
                let norm1 = input.statistics(groups: resnet.norm1.groupCount)
                let middle = try input.map(border: 1, shouldContinue: shouldContinue) { tile, _, _ in
                    resnet.conv1(silu(groupNorm(tile, resnet.norm1, mean: norm1.mean, variance: norm1.variance)))
                }
                let norm2 = middle.statistics(groups: resnet.norm2.groupCount)
                grid = try middle.map(border: 1, shouldContinue: shouldContinue) { tile, row, column in
                    let y = resnet.conv2(silu(groupNorm(tile, resnet.norm2, mean: norm2.mean, variance: norm2.variance)))
                    // The shortcut is pointwise, so the input gathered with
                    // the same border lines up with y pixel for pixel.
                    let skip = input.gather(row, column, border: 1).tile
                    if let shortcut = resnet.convolutionShortcut {
                        return y + shortcut(skip)
                    }
                    return y + skip
                }
            }
            if let upsample = block.upsample {
                grid = try grid.map(border: 1, scale: 2, shouldContinue: shouldContinue) { tile, _, _ in
                    upsample(upsampleNearest(tile))
                }
            }
        }

        let normOut = grid.statistics(groups: decoder.convNormOut.groupCount)
        let cores = grid.cores
        let height = cores.reduce(0) { $0 + $1[0].dim(1) }
        let width = cores[0].reduce(0) { $0 + $1.dim(2) }
        var bytes = [UInt8](repeating: 0, count: width * height * 3)
        var top = 0
        for row in 0 ..< grid.rows {
            var left = 0
            for column in 0 ..< grid.columns {
                guard shouldContinue() else { throw CheckpointPipelineError.cancelled }
                let (tile, y0, x0) = grid.gather(row, column, border: 1)
                let core = cores[row][column]
                let h = core.dim(1)
                let w = core.dim(2)
                var pixels = decoder.convOut(silu(groupNorm(tile, decoder.convNormOut, mean: normOut.mean, variance: normOut.variance)))
                pixels = pixels[0, y0 ..< y0 + h, x0 ..< x0 + w, 0...].asType(.float32)
                pixels = clip((pixels + 1) / 2, min: 0, max: 1)
                pixels = (pixels * 255).round().asType(.uint8)
                eval(pixels)
                let tileBytes = pixels.asArray(UInt8.self)
                let rowBytes = w * 3
                for line in 0 ..< h {
                    let destination = ((top + line) * width + left) * 3
                    let source = line * rowBytes
                    bytes.replaceSubrange(destination ..< destination + rowBytes, with: tileBytes[source ..< source + rowBytes])
                }
                left += w
            }
            top += cores[row][0].dim(1)
        }
        return (bytes, width, height)
    }
}
