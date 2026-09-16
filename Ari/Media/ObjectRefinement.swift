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

        let object = Distribution(of: coreSamples, rgb: rgb)
        let background = Distribution(of: surroundSamples, rgb: rgb)

        // Two distributions this similar mean the stroke is sitting on one
        // uniform thing — a wall, a sky — and there is no object to find.
        guard object.separation(from: background) > 0.02 else { return nil }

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

        // Grown by one so the fill has the object's own edge to work against
        // rather than stopping exactly on it and leaving a fringe.
        let grown = dilate(connected, width: width, height: height, by: 1)
        return grown.map { $0 ? UInt8(255) : 0 }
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

        /// How far apart two distributions are, in plain squared colour
        /// distance. Used only to decide whether there is a difference worth
        /// acting on.
        func separation(from other: Distribution) -> Float {
            let delta = mean - other.mean
            return delta.x * delta.x + delta.y * delta.y + delta.z * delta.z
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
