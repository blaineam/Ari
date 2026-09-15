//
//  PhotoSelection.swift
//  Ari
//
//  Selecting things by what they are, not by tracing them.
//
//  A brush and a lasso are how you select a region; neither is how you select a
//  dog. Vision already carries the two models that make the difference — one
//  that separates foreground subjects from their background, and one that finds
//  the edges in a picture — and both ship with the system, so this costs no
//  download, no licence and no weights in the app.
//
//  The two do different jobs and are both here for that reason. Subject
//  selection answers "that thing", and is the right tool when what you want has
//  an outline of its own. Contour snapping answers "follow this edge I am
//  roughly tracing", and is the right tool when what you want is a boundary
//  inside a subject — the line between a wall and a path, a tear across a
//  photograph — which no segmenter will find for you.
//

import Foundation
import CoreGraphics
import CoreImage
import Vision

enum PhotoSelection {

    enum Failure: LocalizedError {
        case noSubjects
        case unsupported

        var errorDescription: String? {
            switch self {
            case .noSubjects: return "Couldn't find a distinct subject in this picture."
            case .unsupported: return "Subject selection needs macOS 14 or iOS 17."
            }
        }
    }

    // MARK: Subjects

    /// A mask covering every foreground subject Vision can find.
    ///
    /// Soft-edged by nature — the request returns coverage rather than a
    /// cut-out — which is exactly what the compositor wants, so the values come
    /// through unquantised rather than being thresholded into a hard stencil.
    static func subjects(in image: CGImage) async throws -> PhotoMask {
        try await mask(in: image, instances: nil)
    }

    /// The single subject under a point, for "select this one, not all of them".
    static func subject(in image: CGImage, at point: CGPoint) async throws -> PhotoMask {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            throw Failure.noSubjects
        }

        // Vision numbers its instances but will not say which one contains a
        // given pixel, so each is rendered and tested. There are rarely more
        // than a handful, and picking the wrong subject is worse than the cost.
        for instance in result.allInstances {
            let buffer = try result.generateScaledMaskForImage(
                forInstances: [instance], from: handler
            )
            let candidate = try mask(from: buffer, width: image.width, height: image.height)
            let x = Int(point.x), y = Int(point.y)
            guard x >= 0, x < candidate.width, y >= 0, y < candidate.height else { continue }
            if candidate.bytes[y * candidate.width + x] > 127 { return candidate }
        }
        throw Failure.noSubjects
    }

    private static func mask(in image: CGImage, instances: IndexSet?) async throws -> PhotoMask {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            throw Failure.noSubjects
        }
        let buffer = try result.generateScaledMaskForImage(
            forInstances: instances ?? result.allInstances, from: handler
        )
        return try mask(from: buffer, width: image.width, height: image.height)
    }

    /// Vision hands back a one-channel float buffer at the picture's size.
    private static func mask(
        from buffer: CVPixelBuffer, width: Int, height: Int
    ) throws -> PhotoMask {
        let image = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        // Straight to 8-bit grey at the picture's own size, which is the shape
        // PhotoMask stores and saves a conversion pass either side.
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(width) / image.extent.width,
            y: CGFloat(height) / image.extent.height
        ))
        guard let rendered = context.createCGImage(
            scaled, from: CGRect(x: 0, y: 0, width: width, height: height)
        ), let rgba = FrameBytes.rgba(from: rendered) else {
            throw Failure.unsupported
        }

        var mask = PhotoMask(width: width, height: height)
        var bytes = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            bytes[index] = rgba[index * 4]
        }
        mask.replace(with: bytes)
        return mask
    }

    // MARK: Painting up to an edge

    /// What a stroke covers when it is not allowed to cross a boundary.
    ///
    /// The previous version of this moved the stroke's *points* onto the
    /// nearest strong gradient and then stamped the usual discs at the moved
    /// positions. That was the wrong thing twice over: it computed luminance
    /// for the entire photograph on every stroke — ninety megabytes of floats
    /// for a 24-megapixel picture, which is the beachball — and shifting the
    /// centre line of a brush does nothing to stop the brush painting across
    /// the edge anyway, which is why it never confined anything.
    ///
    /// This does what tracing an edge actually asks for. The stroke is a seed;
    /// coverage grows outward from it up to the brush radius and stops where
    /// the picture changes sharply. Brush along the top of a wall and the mask
    /// fills the wall and halts at the skyline. Brush across flat sky, where
    /// there is no boundary to find, and it spreads the full radius in every
    /// direction — the same as an ordinary brush, which is the right answer
    /// when there is nothing to snap to.
    ///
    /// Everything happens inside the stroke's own bounding box, so the cost is
    /// set by how far the hand moved and not by how large the photograph is.
    static func edgeLimitedCoverage(
        points: [CGPoint],
        radius: Double,
        in image: CGImage
    ) -> (rect: CGRect, coverage: [UInt8])? {
        guard !points.isEmpty, radius >= 1 else { return nil }

        let pad = Int(radius.rounded(.up)) + 2
        let minX = max(0, Int(points.map(\.x).min()!) - pad)
        let maxX = min(image.width - 1, Int(points.map(\.x).max()!) + pad)
        let minY = max(0, Int(points.map(\.y).min()!) - pad)
        let maxY = min(image.height - 1, Int(points.map(\.y).max()!) + pad)
        guard maxX > minX, maxY > minY else { return nil }

        let width = maxX - minX + 1
        let height = maxY - minY + 1
        let rect = CGRect(x: minX, y: minY, width: width, height: height)

        guard let crop = image.cropping(to: rect), let luma = luminance(of: crop),
              luma.count == width * height else { return nil }

        // Gradient magnitude, and a threshold read from this region's own
        // distribution rather than a constant: "sharp" in a foggy landscape and
        // "sharp" in a studio portrait are different numbers, and a fixed one is
        // wrong in both.
        var gradient = [Float](repeating: 0, count: width * height)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let dx = luma[i + 1] - luma[i - 1]
                let dy = luma[i + width] - luma[i - width]
                gradient[i] = (dx * dx + dy * dy).squareRoot()
            }
        }
        var sorted = gradient
        sorted.sort()
        let percentile = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.88))]
        // A floor, so a perfectly flat region does not turn its own sensor noise
        // into a wall the brush cannot cross.
        let barrier = max(0.045, percentile)

        // Seed: the core of the stroke, which is always painted whatever the
        // gradients say. Someone who drew over a line meant to include it.
        let core = max(1.0, radius * 0.3)
        var distance = [Float](repeating: .greatestFiniteMagnitude, count: width * height)
        var frontier: [Int] = []

        for index in points.indices {
            let a = points[index]
            let b = points[min(points.count - 1, index + 1)]
            let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y)))
            for step in 0...steps {
                let t = Double(step) / Double(steps)
                let px = a.x + (b.x - a.x) * t - Double(minX)
                let py = a.y + (b.y - a.y) * t - Double(minY)
                let r = Int(core.rounded(.up))
                for dy in -r...r {
                    for dx in -r...r where Double(dx * dx + dy * dy) <= core * core {
                        let x = Int(px) + dx, y = Int(py) + dy
                        guard x >= 0, x < width, y >= 0, y < height else { continue }
                        let i = y * width + x
                        if distance[i] != 0 {
                            distance[i] = 0
                            frontier.append(i)
                        }
                    }
                }
            }
        }
        guard !frontier.isEmpty else { return nil }

        // Breadth-first growth, refusing to step onto a pixel the picture says
        // is a boundary.
        //
        // The budget is the radius LESS the seed core, because the seed has
        // already spent that much: growing a full radius on top of it reached
        // about a quarter further than the brush outline drawn under the cursor
        // promised, and a cursor that lies about its own coverage is worse than
        // no cursor at all.
        let budget = Float(max(1, radius - core))
        var head = 0
        while head < frontier.count {
            let index = frontier[head]
            head += 1
            let here = distance[index]
            guard here < budget else { continue }
            let x = index % width, y = index / width

            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                let neighbour = ny * width + nx
                guard distance[neighbour] > here + 1 else { continue }
                guard gradient[neighbour] < barrier else { continue }
                distance[neighbour] = here + 1
                frontier.append(neighbour)
            }
        }

        // Coverage, feathered over the outer quarter so the composite has a
        // soft edge to blend through exactly as a free brush would.
        let solid = budget * 0.75
        let feather = max(1, budget - solid)
        var coverage = [UInt8](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            let d = distance[index]
            guard d <= budget else { continue }
            let strength = d <= solid ? 1 : max(0, 1 - (d - solid) / feather)
            coverage[index] = UInt8(strength * 255)
        }
        return (rect, coverage)
    }

    private static func luminance(of image: CGImage) -> [Float]? {
        guard let rgba = FrameBytes.rgba(from: image) else { return nil }
        let count = image.width * image.height
        var luma = [Float](repeating: 0, count: count)
        for index in 0..<count {
            luma[index] = (0.299 * Float(rgba[index * 4])
                           + 0.587 * Float(rgba[index * 4 + 1])
                           + 0.114 * Float(rgba[index * 4 + 2])) / 255
        }
        return luma
    }
}
