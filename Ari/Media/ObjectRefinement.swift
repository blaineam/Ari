//
//  ObjectRefinement.swift
//  Ari
//
//  Tightening a brush stroke onto the thing inside it.
//
//  Brushing over a leash and healing gives you a healed *brush stroke*, not a
//  removed leash: the mask is the shape of your hand, so the fill is asked to
//  invent a band several times wider than the object, and it invents a smear.
//  The thin thing you were pointing at is a fraction of what you marked, and
//  everything else in the stroke was fine already.
//
//  Snapping the stroke to an edge does not fix this. That pulls the *line* you
//  drew toward a boundary; it still leaves a line, and healing a line is the
//  same problem.
//
//  So the stroke is treated as a hint rather than as the answer. What you
//  painted over is mostly the object, what lies just outside it is mostly not,
//  and those two facts are enough to learn the difference in colour and
//  reclassify every pixel in between. This is the cheap relative of GrabCut,
//  and for the case it exists to serve — a rope, a wire, a strap, a sign — it
//  is enough.
//

import Foundation
import CoreGraphics

enum ObjectRefinement {

    /// How far outside the stroke to look for background samples, in pixels.
    ///
    /// Wide enough to describe what surrounds the object, narrow enough that
    /// it is still the *local* background — a leash crossing grass and sky
    /// should be judged against whatever it happens to cross.
    static let surroundMargin = 6
    /// How far inside the stroke to go for object samples.
    static let coreInset = 2
    /// How unlike the surroundings a pixel has to be to count as the object:
    /// three standard deviations per channel, summed over three channels.
    static let outlierDistance: Float = 27

    /// Tightens a coverage mask onto the object the stroke was drawn over.
    ///
    /// Returns nil when there is nothing to tighten onto — a stroke on flat
    /// sky, or a result so close to the stroke that refining it would be
    /// pretending. The caller heals the stroke as drawn in that case, which
    /// is the right answer for a scratch on a wall.
    static func tighten(mask: [UInt8],
                        rgb: [Float],
                        width: Int,
                        height: Int) -> [UInt8]? {
        guard mask.count == width * height, rgb.count == width * height * 3 else { return nil }
        let marked = mask.lazy.filter { $0 > 127 }.count
        guard marked > 16, marked < mask.count / 2 else { return nil }

        let binary = mask.map { $0 > 127 }
        let core = erode(binary, width: width, height: height, by: coreInset)
        let band = dilate(binary, width: width, height: height, by: surroundMargin)

        // Samples: the middle of the stroke is the object, the ring outside
        // it is the background. Neither is certain, which is why this
        // classifies rather than trusts them.
        let coreSamples = (0..<binary.count).filter { core[$0] }
        let surroundSamples = (0..<binary.count).filter { band[$0] && !binary[$0] }
        guard coreSamples.count > 8, surroundSamples.count > 8 else { return nil }

        // The background is learned first, and the object is whatever inside
        // the stroke does not fit it. Averaging the whole stroke instead made
        // the object model mostly background whenever the object was thin —
        // a 40-pixel leash under a 400-pixel finger is a tenth of the stroke,
        // its mean barely moved, and the refinement gave up on exactly the
        // case it exists for.
        let background = Distribution(of: surroundSamples, rgb: rgb)
        let objectSamples = coreSamples.filter {
            background.distance(to: $0, rgb: rgb) > outlierDistance
        }

        // Nothing in the stroke unlike its surroundings means the stroke is
        // sitting on one uniform thing — a wall, a sky — and there is no
        // object to find.
        guard objectSamples.count > 8,
              objectSamples.count * 50 >= coreSamples.count else { return nil }
        let object = Distribution(of: objectSamples, rgb: rgb)

        var refined = [Bool](repeating: false, count: binary.count)
        for index in 0..<binary.count where band[index] {
            refined[index] = object.distance(to: index, rgb: rgb)
                < background.distance(to: index, rgb: rgb)
        }

        // Only what the stroke actually touched. Without this a leash the
        // same colour as a distant fence takes the fence with it.
        let connected = keepComponentsTouching(core, in: refined, width: width, height: height)
        let kept = connected.lazy.filter { $0 }.count
        guard kept > 8 else { return nil }

        // Refining should make the mask smaller. A result bigger than the
        // stroke means the classification ran away into the background, and
        // healing that is worse than healing the stroke.
        guard kept < marked else { return nil }

        // A stroke drawn along something says the thing runs the length of
        // the stroke. A result that covers only a stretch of it found the
        // part of the object that stands out — the red end of a grey leash on
        // grey dirt — and healing that alone leaves the rest in the picture
        // while the brushed selection disappears. The stroke as drawn is the
        // better answer then.
        guard spanFraction(of: connected, along: binary, width: width, height: height)
                >= minimumSpan else { return nil }

        // Grown by one so the fill has the object's own edge to work against
        // rather than stopping exactly on it and leaving a fringe.
        let grown = dilate(connected, width: width, height: height, by: 1)
        return grown.map { $0 ? UInt8(255) : 0 }
    }

    /// How much of the stroke's length a refinement has to cover.
    static let minimumSpan = 0.6

    /// The result's extent over the stroke's, along the stroke's longer side.
    static func spanFraction(of result: [Bool], along stroke: [Bool],
                             width: Int, height: Int) -> Double {
        func extent(_ mask: [Bool]) -> (Int, Int)? {
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0..<height {
                for x in 0..<width where mask[y * width + x] {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= minX else { return nil }
            return (maxX - minX + 1, maxY - minY + 1)
        }
        guard let drawn = extent(stroke), let found = extent(result) else { return 0 }
        return drawn.0 >= drawn.1
            ? Double(found.0) / Double(drawn.0)
            : Double(found.1) / Double(drawn.1)
    }

    /// The longest side the refinement ever works at.
    ///
    /// The margins above are in working pixels, so this is also what makes
    /// them mean something: six pixels of surround on a 48-megapixel frame is
    /// a hairline, and the classification had no background to learn from.
    static let workingLimit = 640

    /// Tightens a full-resolution selection against the picture it was drawn on.
    ///
    /// Works on a bounded crop around the stroke, scaled to `workingLimit`.
    /// It used to be handed the whole frame as floats — on a 48-megapixel
    /// photograph that is well over half a gigabyte, enough on its own to get
    /// the Photos editing extension killed the moment Heal was tapped.
    static func tighten(mask: [UInt8],
                        width: Int,
                        height: Int,
                        image: CGImage) -> [UInt8]? {
        guard width > 0, height > 0, mask.count == width * height else { return nil }

        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where mask[row + x] > 127 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        // Real surroundings, not just room for the ring: a crop that hugs the
        // stroke is mostly stroke, and the refinement rightly refuses a
        // stroke that covers half of what it can see. A quarter of the span
        // on each side keeps even a filled rectangle under that.
        let span = max(maxX - minX + 1, maxY - minY + 1)
        let roughScale = min(1, Double(workingLimit) / Double(span + span / 2))
        let pad = max(Int((Double(surroundMargin + 4) / roughScale).rounded(.up)), span / 4)
        let x0 = max(0, minX - pad), y0 = max(0, minY - pad)
        let x1 = min(width, maxX + 1 + pad), y1 = min(height, maxY + 1 + pad)
        let regionWidth = x1 - x0, regionHeight = y1 - y0
        let scale = min(1, Double(workingLimit) / Double(max(regionWidth, regionHeight)))
        let workWidth = max(1, Int((Double(regionWidth) * scale).rounded()))
        let workHeight = max(1, Int((Double(regionHeight) * scale).rounded()))

        // The picture is in image space; the mask shares its size. A mask
        // made for a different size would be a caller bug — refuse it.
        guard image.width == width, image.height == height,
              let crop = image.cropping(to: CGRect(x: x0, y: y0,
                                                   width: regionWidth, height: regionHeight))
        else { return nil }

        var pixels = [UInt8](repeating: 0, count: workWidth * workHeight * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: workWidth, height: workHeight,
                bitsPerComponent: 8, bytesPerRow: workWidth * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: workWidth, height: workHeight))
            return true
        }
        guard drawn else { return nil }

        var rgb = [Float](repeating: 0, count: workWidth * workHeight * 3)
        for i in 0..<(workWidth * workHeight) {
            rgb[i * 3] = Float(pixels[i * 4]) / 255
            rgb[i * 3 + 1] = Float(pixels[i * 4 + 1]) / 255
            rgb[i * 3 + 2] = Float(pixels[i * 4 + 2]) / 255
        }
        pixels = []

        // CGContext rows run top-down in memory, matching the mask.
        var workMask = [UInt8](repeating: 0, count: workWidth * workHeight)
        for row in 0..<workHeight {
            let sy = y0 + min(regionHeight - 1, Int((Double(row) + 0.5) / scale))
            for column in 0..<workWidth {
                let sx = x0 + min(regionWidth - 1, Int((Double(column) + 0.5) / scale))
                workMask[row * workWidth + column] = mask[sy * width + sx]
            }
        }

        guard let refined = tighten(mask: workMask, rgb: rgb,
                                    width: workWidth, height: workHeight) else { return nil }

        // Back to full size. Nothing outside the region was marked, so the
        // region is the only part that can change.
        var result = [UInt8](repeating: 0, count: width * height)
        for y in y0..<y1 {
            let wy = min(workHeight - 1, Int(Double(y - y0) * scale))
            for x in x0..<x1 {
                let wx = min(workWidth - 1, Int(Double(x - x0) * scale))
                result[y * width + x] = refined[wy * workWidth + wx]
            }
        }
        return result
    }

    // MARK: - Colour

    /// A diagonal Gaussian over RGB: enough to tell a leash from grass, and
    /// cheap enough to build twice per stroke.
    private struct Distribution {
        var mean = SIMD3<Float>(repeating: 0)
        var inverseVariance = SIMD3<Float>(repeating: 1)

        init(of indices: [Int], rgb: [Float]) {
            var total = SIMD3<Float>(repeating: 0)
            for index in indices {
                total += SIMD3(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2])
            }
            mean = total / Float(indices.count)

            var variance = SIMD3<Float>(repeating: 0)
            for index in indices {
                let delta = SIMD3(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2]) - mean
                variance += delta * delta
            }
            variance /= Float(indices.count)
            // Floored: a perfectly uniform sample would otherwise divide by
            // zero and make every distance infinite.
            inverseVariance = 1 / SIMD3(max(variance.x, 0.0004),
                                        max(variance.y, 0.0004),
                                        max(variance.z, 0.0004))
        }

        func distance(to index: Int, rgb: [Float]) -> Float {
            let delta = SIMD3(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2]) - mean
            let weighted = delta * delta * inverseVariance
            return weighted.x + weighted.y + weighted.z
        }
    }

    // MARK: - Shape

    static func dilate(_ mask: [Bool], width: Int, height: Int, by radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        var result = mask
        for _ in 0..<radius {
            var next = result
            for y in 0..<height {
                for x in 0..<width where !result[y * width + x] {
                    if neighbourIsSet(result, x: x, y: y, width: width, height: height) {
                        next[y * width + x] = true
                    }
                }
            }
            result = next
        }
        return result
    }

    static func erode(_ mask: [Bool], width: Int, height: Int, by radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        var result = mask
        for _ in 0..<radius {
            var next = result
            for y in 0..<height {
                for x in 0..<width where result[y * width + x] {
                    if neighbourIsClear(result, x: x, y: y, width: width, height: height) {
                        next[y * width + x] = false
                    }
                }
            }
            result = next
        }
        return result
    }

    @inline(__always)
    private static func neighbourIsSet(_ mask: [Bool], x: Int, y: Int,
                                       width: Int, height: Int) -> Bool {
        for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
            let nx = x + dx, ny = y + dy
            guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
            if mask[ny * width + nx] { return true }
        }
        return false
    }

    @inline(__always)
    private static func neighbourIsClear(_ mask: [Bool], x: Int, y: Int,
                                         width: Int, height: Int) -> Bool {
        for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
            let nx = x + dx, ny = y + dy
            // Off the edge counts as clear, so a stroke running off the
            // picture erodes from that side too.
            guard nx >= 0, nx < width, ny >= 0, ny < height else { return true }
            if !mask[ny * width + nx] { return true }
        }
        return false
    }

    /// Keeps only the parts of `candidate` reachable from a seed pixel.
    static func keepComponentsTouching(_ seeds: [Bool],
                                       in candidate: [Bool],
                                       width: Int,
                                       height: Int) -> [Bool] {
        var kept = [Bool](repeating: false, count: candidate.count)
        var frontier: [Int] = []
        for index in 0..<candidate.count where seeds[index] && candidate[index] {
            kept[index] = true
            frontier.append(index)
        }
        while let index = frontier.popLast() {
            let x = index % width, y = index / width
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                let neighbour = ny * width + nx
                guard candidate[neighbour], !kept[neighbour] else { continue }
                kept[neighbour] = true
                frontier.append(neighbour)
            }
        }
        return kept
    }
}
