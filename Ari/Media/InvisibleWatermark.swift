//
//  InvisibleWatermark.swift
//  Ari
//
//  A mark that says "this came out of a generator", carried by the pixels.
//
//  Metadata is the wrong place for this: a re-save strips it, and anything that
//  can be removed by accident cannot be relied on when it matters. So the mark
//  goes into the image itself, in the frequency domain, where JPEG's own
//  quantisation is least likely to destroy it.
//
//  The scheme is a coefficient pair per 8×8 block. Each block carries one bit,
//  expressed as which of two mid-frequency coefficients is the larger. Mid
//  frequencies are the choice because the high ones are quantised away first
//  and the low ones are where visible structure lives; the blocks are aligned
//  to JPEG's own grid so a re-encode quantises the same coefficients this wrote.
//  The payload is repeated across every block in the picture and recovered by
//  majority vote, so damage has to be widespread rather than merely present
//  before the mark is lost.
//
//  What this is not: a signature. It shows a picture carries Ari's mark; it
//  does not prove who made it, and anyone who knows the scheme can write one.
//  It answers "was this generated" honestly and claims nothing further.
//

import Foundation
import CoreGraphics
import ImageIO

struct WatermarkPayload: Equatable, Sendable {
    /// Identifies the scheme and tells a detector it has found a real mark
    /// rather than noise that happened to correlate.
    static let magic: UInt32 = 0x4152_4931  // "ARI1"

    /// Distinguishes one marked image from another without identifying anyone.
    var identifier: UInt32

    var bits: [Bool] {
        (0..<32).map { (Self.magic >> (31 - $0)) & 1 == 1 }
            + (0..<32).map { (identifier >> (31 - $0)) & 1 == 1 }
    }

    static func from(bits: [Bool]) -> WatermarkPayload? {
        guard bits.count >= 64 else { return nil }
        var magic: UInt32 = 0
        for index in 0..<32 { magic = (magic << 1) | (bits[index] ? 1 : 0) }
        guard magic == Self.magic else { return nil }
        var identifier: UInt32 = 0
        for index in 32..<64 { identifier = (identifier << 1) | (bits[index] ? 1 : 0) }
        return WatermarkPayload(identifier: identifier)
    }
}

enum InvisibleWatermark {

    static let bitCount = 64
    private static let block = 8

    /// The two mid-frequency coefficients whose order carries the bit.
    ///
    /// Symmetric about the diagonal so they are quantised by similar amounts —
    /// a pair with very different quantisation steps would drift apart on
    /// re-encode all on its own and read as a bit that was never written.
    private static let first = (u: 3, v: 1)
    private static let second = (u: 1, v: 3)

    /// How far apart to push the pair, in DCT units on a 0…255 luma scale.
    ///
    /// Enough to survive the quantiser at middling quality, small enough that
    /// the difference is a fraction of a level once it is spread back over 64
    /// pixels. Raising it buys robustness and costs invisibility.
    private static let strength: Float = 16

    /// Whether newly generated pictures are marked. On by default: a mark
    /// nobody remembers to enable is a mark that isn't there when it matters.
    static let settingsKey = "Watermark_GeneratedImages"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: settingsKey) as? Bool ?? true
    }

    /// Marks encoded image data on its way to disk, or hands it back unchanged.
    ///
    /// Never fails a generation: an image that couldn't be marked — one smaller
    /// than a block, an encoder that declined — is still the image the user
    /// asked for, and losing it to a provenance feature would be the wrong
    /// trade entirely.
    static func markIfEnabled(_ encoded: Data, identifier: UInt32? = nil) -> Data {
        guard isEnabled,
              let source = CGImageSourceCreateWithData(encoded as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let marked = embed(
                WatermarkPayload(identifier: identifier ?? UInt32.random(in: 1...UInt32.max)),
                into: image
              ),
              let data = marked.drawThingsPNGData()
        else { return encoded }
        return data
    }

    // MARK: Embedding

    static func embed(_ payload: WatermarkPayload, into image: CGImage) -> CGImage? {
        guard var pixels = Pixels(image) else { return nil }
        let bits = payload.bits
        var index = 0

        pixels.forEachBlock { luma in
            let bit = bits[index % bits.count]
            index += 1
            var coefficients = dct(luma)
            let a = coefficients[first.v * block + first.u]
            let b = coefficients[second.v * block + second.u]
            // Nudge whichever way makes the order say the bit, centring the
            // change on the pair's mean so overall brightness is untouched.
            let mean = (a + b) / 2
            let half = strength / 2
            coefficients[first.v * block + first.u] = bit ? mean + half : mean - half
            coefficients[second.v * block + second.u] = bit ? mean - half : mean + half
            return inverseDCT(coefficients)
        }
        return pixels.image()
    }

    // MARK: Detection

    /// The payload if one is there, plus how clearly — 1 means every block
    /// agreed, 0.5 is a coin toss.
    static func detect(in image: CGImage) -> (payload: WatermarkPayload, confidence: Float)? {
        guard let pixels = Pixels(image) else { return nil }
        var votesFor = [Int](repeating: 0, count: bitCount)
        var votesAgainst = [Int](repeating: 0, count: bitCount)
        var index = 0

        pixels.forEachBlockReadOnly { luma in
            let coefficients = dct(luma)
            let difference = coefficients[first.v * block + first.u]
                - coefficients[second.v * block + second.u]
            let slot = index % bitCount
            index += 1
            if difference > 0 { votesFor[slot] += 1 } else { votesAgainst[slot] += 1 }
        }

        guard index >= bitCount else { return nil }
        var bits = [Bool](repeating: false, count: bitCount)
        var agreement: Float = 0
        for slot in 0..<bitCount {
            let total = votesFor[slot] + votesAgainst[slot]
            guard total > 0 else { return nil }
            bits[slot] = votesFor[slot] >= votesAgainst[slot]
            agreement += Float(max(votesFor[slot], votesAgainst[slot])) / Float(total)
        }

        guard let payload = WatermarkPayload.from(bits: bits) else { return nil }
        return (payload, agreement / Float(bitCount))
    }

    // MARK: DCT

    /// Separable 8-point DCT-II, the one JPEG uses.
    private static let basis: [Float] = {
        var table = [Float](repeating: 0, count: 64)
        for frequency in 0..<8 {
            let scale: Float = frequency == 0 ? sqrtf(1.0 / 8) : sqrtf(2.0 / 8)
            for position in 0..<8 {
                table[frequency * 8 + position] = scale * cosf(
                    Float.pi * Float(frequency) * (2 * Float(position) + 1) / 16
                )
            }
        }
        return table
    }()

    static func dct(_ samples: [Float]) -> [Float] {
        var rows = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for frequency in 0..<8 {
                var sum: Float = 0
                for position in 0..<8 {
                    sum += samples[row * 8 + position] * basis[frequency * 8 + position]
                }
                rows[row * 8 + frequency] = sum
            }
        }
        var result = [Float](repeating: 0, count: 64)
        for column in 0..<8 {
            for frequency in 0..<8 {
                var sum: Float = 0
                for position in 0..<8 {
                    sum += rows[position * 8 + column] * basis[frequency * 8 + position]
                }
                result[frequency * 8 + column] = sum
            }
        }
        return result
    }

    static func inverseDCT(_ coefficients: [Float]) -> [Float] {
        var columns = [Float](repeating: 0, count: 64)
        for column in 0..<8 {
            for position in 0..<8 {
                var sum: Float = 0
                for frequency in 0..<8 {
                    sum += coefficients[frequency * 8 + column] * basis[frequency * 8 + position]
                }
                columns[position * 8 + column] = sum
            }
        }
        var result = [Float](repeating: 0, count: 64)
        for row in 0..<8 {
            for position in 0..<8 {
                var sum: Float = 0
                for frequency in 0..<8 {
                    sum += columns[row * 8 + frequency] * basis[frequency * 8 + position]
                }
                result[row * 8 + position] = sum
            }
        }
        return result
    }
}

// MARK: - Pixel access

/// RGBA pixels with luma read and written in place.
///
/// The mark rides on brightness rather than on a colour channel: chroma is
/// subsampled by most encoders before anything else happens, so a mark in blue
/// is gone at the first JPEG.
private struct Pixels {
    var rgba: [UInt8]
    let width: Int
    let height: Int

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        guard width >= 8, height >= 8 else { return nil }
        rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func luma(_ index: Int) -> Float {
        0.299 * Float(rgba[index * 4])
            + 0.587 * Float(rgba[index * 4 + 1])
            + 0.114 * Float(rgba[index * 4 + 2])
    }

    /// Applies a delta in brightness to a pixel, leaving its colour alone.
    private mutating func shiftLuma(_ index: Int, by delta: Float) {
        for channel in 0..<3 {
            let value = Float(rgba[index * 4 + channel]) + delta
            rgba[index * 4 + channel] = UInt8(max(0, min(255, value.rounded())))
        }
    }

    mutating func forEachBlock(_ body: ([Float]) -> [Float]) {
        for blockY in stride(from: 0, to: height - 7, by: 8) {
            for blockX in stride(from: 0, to: width - 7, by: 8) {
                var patch = [Float](repeating: 0, count: 64)
                for row in 0..<8 {
                    for column in 0..<8 {
                        patch[row * 8 + column] = luma((blockY + row) * width + blockX + column)
                    }
                }
                let updated = body(patch)
                for row in 0..<8 {
                    for column in 0..<8 {
                        let index = (blockY + row) * width + blockX + column
                        shiftLuma(index, by: updated[row * 8 + column] - patch[row * 8 + column])
                    }
                }
            }
        }
    }

    func forEachBlockReadOnly(_ body: ([Float]) -> Void) {
        for blockY in stride(from: 0, to: height - 7, by: 8) {
            for blockX in stride(from: 0, to: width - 7, by: 8) {
                var patch = [Float](repeating: 0, count: 64)
                for row in 0..<8 {
                    for column in 0..<8 {
                        patch[row * 8 + column] = luma((blockY + row) * width + blockX + column)
                    }
                }
                body(patch)
            }
        }
    }

    func image() -> CGImage? {
        var copy = rgba
        return CGContext(
            data: &copy, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }
}
