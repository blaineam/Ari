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

    // MARK: Snapping to an edge

    /// Pulls a hand-drawn path onto the nearest strong edge.
    ///
    /// Not a contour detector: `VNDetectContoursRequest` returns whole closed
    /// shapes at thresholds you have to guess, and the shape it finds is rarely
    /// the one somebody was tracing. This does the smaller and more useful
    /// thing — for each point of the stroke, look a short way along the normal
    /// and move to where the picture changes fastest. A stroke drawn roughly
    /// along a boundary lands on it; a stroke drawn across open sky stays
    /// where it was put, because there is no edge for it to find.
    static func snap(
        _ points: [CGPoint],
        to image: CGImage,
        searchRadius: Int = 12
    ) -> [CGPoint] {
        guard points.count > 1, searchRadius > 0,
              let luma = luminance(of: image) else { return points }
        let width = image.width, height = image.height

        func gradient(_ x: Int, _ y: Int) -> Float {
            guard x > 0, y > 0, x < width - 1, y < height - 1 else { return 0 }
            let index = y * width + x
            let dx = luma[index + 1] - luma[index - 1]
            let dy = luma[index + width] - luma[index - width]
            return dx * dx + dy * dy
        }

        var snapped = points
        for i in points.indices {
            // The normal to the stroke at this point: the direction "across"
            // the line being drawn, which is the only direction worth searching.
            let previous = points[max(0, i - 1)]
            let next = points[min(points.count - 1, i + 1)]
            var nx = -(next.y - previous.y)
            var ny = next.x - previous.x
            let length = (nx * nx + ny * ny).squareRoot()
            guard length > 0.001 else { continue }
            nx /= length; ny /= length

            var best = points[i]
            var bestStrength = gradient(Int(points[i].x), Int(points[i].y))
            for step in -searchRadius...searchRadius where step != 0 {
                let candidate = CGPoint(
                    x: points[i].x + nx * Double(step),
                    y: points[i].y + ny * Double(step)
                )
                let strength = gradient(Int(candidate.x), Int(candidate.y))
                // Weighted against distance, so a marginally stronger edge far
                // away never wins over a good one right here — otherwise the
                // stroke jumps to whatever hard line happens to be nearby.
                let weighted = strength / (1 + Float(abs(step)) * 0.12)
                if weighted > bestStrength {
                    bestStrength = weighted
                    best = candidate
                }
            }
            snapped[i] = best
        }
        return snapped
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
