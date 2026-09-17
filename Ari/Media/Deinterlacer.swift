//
//  Deinterlacer.swift
//  Ari
//
//  Turning interlaced footage back into whole frames.
//
//  There is no model for this and there doesn't need to be one. Interlaced
//  video carries half the lines of one instant and half of another, and the
//  problem is deciding, for each missing line, whether to rebuild it from the
//  lines above and below it in the same field — which is safe when something is
//  moving — or from the frames either side of it, which is sharper when nothing
//  is. That decision is what yadif does, and it is arithmetic, not inference.
//
//  What an "AI deinterlacer" usually means in practice is this followed by a
//  restoration pass, which is why this sits beside the Core ML models rather
//  than replacing them: deinterlace first, then upscale or denoise the result.
//

import Foundation
import AVFoundation
import CoreGraphics

/// Which half of each frame was sampled first.
enum FieldOrder: String, Sendable, CaseIterable {
    /// Rows 0, 2, 4… are the earlier instant. The usual order for DV and HDV.
    case topFieldFirst
    /// Rows 1, 3, 5… are the earlier instant. Standard-definition DVD.
    case bottomFieldFirst

    var label: String {
        switch self {
        case .topFieldFirst: return String(localized: "Top field first")
        case .bottomFieldFirst: return String(localized: "Bottom field first")
        }
    }
}

/// Motion-adaptive deinterlacing over planar images.
///
/// Written against planes of `Float` in 0…1 so it shares the representation the
/// Core ML processors use, which means a clip can be deinterlaced and then
/// handed straight to the upscaler without a conversion in between.
enum Deinterlacer {

    /// Rebuilds one full frame from the field that is present in `current`.
    ///
    /// - Parameters:
    ///   - current: the frame being rebuilt, planar RGB, row-major.
    ///   - previous: the frame before it, or nil at the start of the clip.
    ///   - next: the frame after it, or nil at the end.
    ///   - keepEvenRows: true when the rows to keep are 0, 2, 4…
    static func deinterlaceFrame(
        current: [Float],
        previous: [Float]?,
        next: [Float]?,
        width: Int,
        height: Int,
        keepEvenRows: Bool
    ) -> [Float] {
        var output = current
        let plane = width * height

        for channel in 0..<3 {
            let base = channel * plane
            for row in 0..<height {
                // A row from the field we are keeping is already correct.
                let isKept = (row % 2 == 0) == keepEvenRows
                if isKept { continue }

                for column in 0..<width {
                    output[base + row * width + column] = rebuild(
                        current: current, previous: previous, next: next,
                        base: base, width: width, height: height,
                        row: row, column: column
                    )
                }
            }
        }
        return output
    }

    /// One missing pixel.
    ///
    /// The spatial guess follows an edge rather than averaging straight down,
    /// because averaging across a diagonal line turns it into a staircase. The
    /// temporal guess is what the same pixel was in the frames either side. The
    /// spatial answer is then clamped to a range the neighbourhood allows,
    /// which is what stops a wrong edge direction from inventing a bright
    /// speck in the middle of flat colour.
    private static func rebuild(
        current: [Float],
        previous: [Float]?,
        next: [Float]?,
        base: Int,
        width: Int,
        height: Int,
        row: Int,
        column: Int
    ) -> Float {
        func pixel(_ plane: [Float], _ r: Int, _ c: Int) -> Float {
            let clampedRow = min(height - 1, max(0, r))
            let clampedColumn = min(width - 1, max(0, c))
            return plane[base + clampedRow * width + clampedColumn]
        }

        let above = pixel(current, row - 1, column)
        let below = pixel(current, row + 1, column)
        let spatial = edgeDirectedAverage(
            current: current, base: base, width: width, height: height,
            row: row, column: column, fallback: (above + below) / 2
        )

        // With no neighbouring frames there is nothing to compare against, so
        // the spatial guess stands on its own.
        guard let previous, let next else { return spatial }

        let before = pixel(previous, row, column)
        let after = pixel(next, row, column)
        let temporal = (before + after) / 2

        // How much this pixel is moving. Where the two frames agree, the
        // temporal answer is the true one and the spatial guess is a blur.
        let motion = abs(before - after) / 2
        let spatialSpread = max(
            abs(above - below) / 2,
            max(abs(before - above), abs(after - below))
        )
        let tolerance = max(motion, spatialSpread)

        let low = min(above, below) - tolerance
        let high = max(above, below) + tolerance
        return min(high, max(low, motion < 0.004 ? temporal : spatial))
    }

    /// Interpolates along whichever diagonal matches best, so a sloping edge
    /// stays a sloping edge instead of becoming a staircase.
    private static func edgeDirectedAverage(
        current: [Float],
        base: Int,
        width: Int,
        height: Int,
        row: Int,
        column: Int,
        fallback: Float
    ) -> Float {
        func pixel(_ r: Int, _ c: Int) -> Float {
            let clampedRow = min(height - 1, max(0, r))
            let clampedColumn = min(width - 1, max(0, c))
            return current[base + clampedRow * width + clampedColumn]
        }

        var best = fallback
        var bestScore = Float.greatestFiniteMagnitude
        for offset in -2...2 {
            let up = pixel(row - 1, column + offset)
            let down = pixel(row + 1, column - offset)
            // Score the whole little neighbourhood, not just the pair: a single
            // matching pair happens by chance in noise all the time.
            let score = abs(up - down)
                + abs(pixel(row - 1, column + offset - 1) - pixel(row + 1, column - offset - 1))
                + abs(pixel(row - 1, column + offset + 1) - pixel(row + 1, column - offset + 1))
                // Prefer straight down when nothing clearly wins, since a wrong
                // diagonal is more visible than a slightly soft vertical.
                + Float(abs(offset)) * 0.008
            if score < bestScore {
                bestScore = score
                best = (up + down) / 2
            }
        }
        return best
    }

    /// Whether a clip looks interlaced at all, so the action can be offered
    /// only when it would do something.
    ///
    /// Combing shows up as rows that disagree with both their neighbours while
    /// those neighbours agree with each other — a comb tooth. Flat footage and
    /// ordinary detail don't produce that pattern in quantity.
    static func combingScore(
        _ frame: [Float], width: Int, height: Int
    ) -> Float {
        guard height > 4 else { return 0 }
        var combed = 0
        var counted = 0
        for row in stride(from: 2, to: height - 2, by: 2) {
            for column in stride(from: 0, to: width, by: 4) {
                let above = frame[(row - 1) * width + column]
                let here = frame[row * width + column]
                let below = frame[(row + 1) * width + column]
                counted += 1
                let neighboursAgree = abs(above - below) < 0.05
                let rowDisagrees = abs(here - above) > 0.12 && abs(here - below) > 0.12
                if neighboursAgree && rowDisagrees { combed += 1 }
            }
        }
        return counted == 0 ? 0 : Float(combed) / Float(counted)
    }
}
