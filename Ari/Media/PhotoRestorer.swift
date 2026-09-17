//
//  PhotoRestorer.swift
//  Ari
//
//  Taking the scratches, tears and spots out of a scanned photograph.
//
//  Two halves, and the first is the harder one. Inpainting is a solved problem
//  given a mask; producing the mask is the actual work, because nobody wants to
//  paint over every speck on a hundred-year-old print by hand.
//
//  Damage is found by disagreement with the picture's own local statistics —
//  but the measure has to be relative, and getting that wrong is instructive.
//  A first attempt compared each pixel to the median of its neighbourhood and
//  called anything far from it damage. That found every scratch and also
//  flagged a quarter of the photograph: clouds, foliage and rock all differ
//  from their local median, because that is what texture IS. Feeding that mask
//  to an inpainter replaced real detail with invention and left the result
//  further from the original than the damage had.
//
//  So the deviation is measured against how varied the neighbourhood already
//  is. In smooth sky a scratch is enormous; in dense foliage the same absolute
//  difference is unremarkable, and ordinary. Dividing by the median absolute
//  deviation makes the test ask the right question: not "is this pixel
//  different" but "is this pixel different in a way this part of the picture
//  cannot explain".
//
//  The inpainter is fixed at 800×800, which would throw away most of a scan if
//  the result were used directly. So the repaired pixels are used ONLY inside
//  the mask, composited back over the original at full resolution. Everything
//  undamaged stays exactly as scanned. The picture is fitted into that square
//  rather than stretched to it — see fitBox, which is the difference between
//  repairing a long thin selection and smearing it.
//

import Foundation
import CoreML
import CoreGraphics
import CoreVideo
import Accelerate
import VideoToolbox

/// How aggressively to look for damage.
enum RestorationSensitivity: String, CaseIterable, Sendable {
    case light
    case normal
    case heavy

    var label: String {
        switch self {
        case .light: return "Light — obvious specks only"
        case .normal: return "Normal"
        case .heavy: return "Heavy — creases and scratches too"
        }
    }

    /// How many times the neighbourhood's own variation a pixel must exceed
    /// before it is called damage. Unitless on purpose — an absolute threshold
    /// cannot be right for both a clear sky and a hedge.
    var threshold: Float {
        switch self {
        case .light: return 9
        case .normal: return 6
        case .heavy: return 4
        }
    }

    /// The smallest deviation worth considering at all, in 0…1 luma.
    ///
    /// Without this, a perfectly flat region has a variation near zero and
    /// every sensor-level wobble in it becomes infinitely significant.
    var floor: Float { 0.045 }

    /// Radius of the neighbourhood. Bigger catches broad creases; smaller
    /// stays on specks and thin scratches.
    var radius: Int {
        switch self {
        case .light: return 2
        case .normal: return 3
        case .heavy: return 5
        }
    }
}

actor PhotoRestorer {

    private let model: MLModel
    private let side: Int
    /// The square the model works at.
    nonisolated var inputSide: Int { side }
    private let imageInput: String
    private let maskInput: String
    private let outputName: String

    init?(model: MLModel) {
        let description = model.modelDescription
        guard let output = description.outputDescriptionsByName.first,
              let image = description.inputDescriptionsByName.first(where: {
                  $0.value.imageConstraint != nil && $0.key.lowercased().contains("image")
              }),
              let mask = description.inputDescriptionsByName.first(where: {
                  $0.value.imageConstraint != nil && $0.key.lowercased().contains("mask")
              }),
              let constraint = image.value.imageConstraint
        else { return nil }

        self.model = model
        self.imageInput = image.key
        self.maskInput = mask.key
        self.outputName = output.key
        self.side = constraint.pixelsWide
    }

    static func make(_ descriptor: MediaModel = MediaModelCatalog.inpainter) async throws -> PhotoRestorer {
        let url = try await MediaModelStore.shared.install(descriptor)
        let configuration = MLModelConfiguration()
        // See MediaModel.computeUnits: on the GPU this model peaked around
        // 1.4 GB per prediction, and the Photos extension was killed mid-heal
        // every time.
        configuration.computeUnits = descriptor.computeUnits(memoryConstrained: PhotoCanvas.memoryConstrained)
        let model = try MLModel(contentsOf: url, configuration: configuration)
        guard let restorer = PhotoRestorer(model: model) else {
            throw MediaModelError.compileFailed(
                "\(descriptor.displayName) isn't an image-and-mask inpainting model"
            )
        }
        return restorer
    }

    /// Repairs a photograph, and reports how much of it was judged damaged.
    ///
    /// The fraction is worth returning rather than hiding: if it comes back at
    /// half the picture, the sensitivity is wrong and the honest thing is to
    /// say so rather than hand back a smeared photograph.
    func restore(
        _ image: CGImage,
        sensitivity: RestorationSensitivity = .normal
    ) throws -> (image: CGImage, damagedFraction: Float) {
        guard let rgba = FrameBytes.rgba(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the photograph")
        }

        let mask = Self.damageMask(
            rgba: rgba, width: image.width, height: image.height, sensitivity: sensitivity
        )
        return try inpaint(image, rgba: rgba, mask: mask)
    }

    /// Repairs exactly what is marked, and nothing else.
    ///
    /// The automatic detector above is a guess about where the damage is; when
    /// someone has painted over the crack themselves there is nothing left to
    /// guess, and running the detector anyway would either miss what they
    /// marked or repair things they didn't ask about.
    func restore(_ image: CGImage, mask: [UInt8]) throws -> (image: CGImage, damagedFraction: Float) {
        guard let rgba = FrameBytes.rgba(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the photograph")
        }
        guard mask.count == image.width * image.height else {
            throw MediaEnhancementError.processingFailed("the mask is a different size to the image")
        }
        return try inpaint(image, rgba: rgba, mask: mask)
    }

    /// Where the picture sits inside the model's square input.
    ///
    /// The model takes 800×800 and the picture is whatever shape it is, so one
    /// of the two has to give. Stretching it to fit was the original answer and
    /// it survived as long as the only caller passed a whole photograph, where
    /// a 4:3 squash is mild enough that the repair still lands. Healing a
    /// brushed area crops to the selection first, and a selection drawn along
    /// something long and thin — a leash, a wire, a crease — is a 10:1 crop.
    /// Squashed into a square it is no longer a picture of anything, and what
    /// comes back, stretched out again, is a smear that still traces whatever
    /// was supposed to be gone.
    ///
    /// So it is fitted rather than stretched, and the margins are filled by
    /// repeating the edge pixels. The padding is marked undamaged, so the model
    /// reads it as context and never repaints it, and it is cropped off before
    /// anything is composited back.
    private func fitBox(width: Int, height: Int) -> CGRect {
        let scale = Double(side) / Double(max(width, height))
        let fitWidth = max(1, min(side, Int((Double(width) * scale).rounded())))
        let fitHeight = max(1, min(side, Int((Double(height) * scale).rounded())))
        return CGRect(
            x: (side - fitWidth) / 2, y: (side - fitHeight) / 2,
            width: fitWidth, height: fitHeight
        )
    }

    /// The mask in the model's geometry.
    ///
    /// Kept binary: a smooth resample turns a hard edge into a gradient, and
    /// the inpainter reads grey as "partly damaged", which leaves a halo
    /// exactly where the repair should be cleanest. But not sampled either — a
    /// target pixel is damaged if ANY source pixel under it is. Sampling one
    /// source pixel each skipped whole rows and columns, so a hairline scratch
    /// lost most of its mask; the inpainter took what was left of the scratch
    /// for real content and painted it straight back in. The margins stay
    /// zero — undamaged.
    static func paddedMask(_ mask: [UInt8], width: Int, height: Int, fit: CGRect, side: Int) -> [UInt8] {
        let fitWidth = Int(fit.width), fitHeight = Int(fit.height)
        let offsetX = Int(fit.minX), offsetY = Int(fit.minY)
        var padded = [UInt8](repeating: 0, count: side * side)
        for y in 0..<fitHeight {
            let rowStart = min(height - 1, y * height / fitHeight)
            // Rounded up: a source pixel only partly under this one counts.
            let rowEnd = max(rowStart + 1, min(height, ((y + 1) * height + fitHeight - 1) / fitHeight))
            for x in 0..<fitWidth {
                let columnStart = min(width - 1, x * width / fitWidth)
                let columnEnd = max(columnStart + 1, min(width, ((x + 1) * width + fitWidth - 1) / fitWidth))
                var damaged = false
                search: for sourceY in rowStart..<rowEnd {
                    for sourceX in columnStart..<columnEnd where mask[sourceY * width + sourceX] > 127 {
                        damaged = true
                        break search
                    }
                }
                if damaged { padded[(y + offsetY) * side + (x + offsetX)] = 255 }
            }
        }
        // Grown by a pixel at this scale too. Shrinking the picture smears a
        // thin scratch a pixel wider than its mask, and the inpainter, seeing
        // that faint edge on both sides of the hole, continues the scratch
        // straight through it.
        var grown = padded
        for y in 0..<side {
            for x in 0..<side where padded[y * side + x] == 255 {
                for dy in -1...1 {
                    let ny = y + dy
                    guard ny >= offsetY, ny < offsetY + fitHeight else { continue }
                    for dx in -1...1 {
                        let nx = x + dx
                        guard nx >= offsetX, nx < offsetX + fitWidth else { continue }
                        grown[ny * side + nx] = 255
                    }
                }
            }
        }
        return grown
    }

    private func inpaint(
        _ image: CGImage, rgba: [UInt8], mask: [UInt8]
    ) throws -> (image: CGImage, damagedFraction: Float) {
        let width = image.width, height = image.height
        let damaged = Float(mask.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }) / Float(width * height)
        guard damaged > 0.00001 else { return (image, 0) }

        let fit = fitBox(width: width, height: height)
        let fitWidth = Int(fit.width), fitHeight = Int(fit.height)
        let offsetX = Int(fit.minX), offsetY = Int(fit.minY)

        guard let fitted = FrameBytes.resized(image, toWidth: fitWidth, height: fitHeight),
              let fittedBytes = FrameBytes.rgba(from: fitted)
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the inpainter's inputs")
        }

        // The picture centred in the square, the margins holding the nearest
        // edge pixel repeated outwards.
        var padded = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            let sourceY = min(fitHeight - 1, max(0, y - offsetY))
            for x in 0..<side {
                let sourceX = min(fitWidth - 1, max(0, x - offsetX))
                let source = (sourceY * fitWidth + sourceX) * 4
                let destination = (y * side + x) * 4
                padded[destination] = fittedBytes[source]
                padded[destination + 1] = fittedBytes[source + 1]
                padded[destination + 2] = fittedBytes[source + 2]
                padded[destination + 3] = 255
            }
        }

        let paddedMask = Self.paddedMask(mask, width: width, height: height, fit: fit, side: side)

        guard let squared = FrameBytes.image(fromRGBA: padded, width: side, height: side),
              let imageBuffer = FrameBytes.bgraBuffer(from: squared, side: side),
              let maskBuffer = FrameBytes.grayBuffer(
                from: paddedMask, width: side, height: side, side: side
              )
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the inpainter's inputs")
        }

        let features = try MLDictionaryFeatureProvider(dictionary: [
            imageInput: MLFeatureValue(pixelBuffer: imageBuffer),
            maskInput: MLFeatureValue(pixelBuffer: maskBuffer)
        ])
        let prediction = try model.prediction(from: features)
        guard let repairedBuffer = prediction.featureValue(for: outputName)?.imageBufferValue,
              let repaired = FrameBytes.image(from: repairedBuffer),
              let trimmed = repaired.cropping(to: fit),
              let repairedFull = FrameBytes.resized(trimmed, toWidth: width, height: height),
              let repairedBytes = FrameBytes.rgba(from: repairedFull)
        else {
            throw MediaEnhancementError.processingFailed("the inpainter returned nothing usable")
        }

        // Only the damage is replaced. Everything else is the scan, untouched
        // at its own resolution — which is the difference between repairing a
        // photograph and re-rendering it at 800 pixels.
        var merged = rgba
        for index in 0..<(width * height) where mask[index] > 127 {
            for channel in 0..<3 {
                merged[index * 4 + channel] = repairedBytes[index * 4 + channel]
            }
        }
        guard let result = FrameBytes.image(fromRGBA: merged, width: width, height: height) else {
            throw MediaEnhancementError.processingFailed("couldn't assemble the repair")
        }
        return (result, damaged)
    }

    // MARK: Finding the damage

    /// Marks pixels their own neighbourhood cannot account for.
    ///
    /// Medians throughout, twice over. An average is dragged towards the very
    /// outlier being looked for, so a scratch partly hides itself from a
    /// mean-based test; and the spread has to be measured the same way, or one
    /// bright scratch inflates the variation that is supposed to judge it.
    static func damageMask(
        rgba: [UInt8], width: Int, height: Int, sensitivity: RestorationSensitivity
    ) -> [UInt8] {
        let count = width * height
        var luma = [Float](repeating: 0, count: count)
        for index in 0..<count {
            luma[index] = (0.299 * Float(rgba[index * 4])
                           + 0.587 * Float(rgba[index * 4 + 1])
                           + 0.114 * Float(rgba[index * 4 + 2])) / 255
        }

        let radius = sensitivity.radius
        let threshold = sensitivity.threshold
        var mask = [UInt8](repeating: 0, count: count)
        var neighbourhood = [Float]()
        neighbourhood.reserveCapacity((2 * radius + 1) * (2 * radius + 1))

        for y in 0..<height {
            for x in 0..<width {
                neighbourhood.removeAll(keepingCapacity: true)
                for dy in -radius...radius {
                    let sy = y + dy
                    guard sy >= 0, sy < height else { continue }
                    for dx in -radius...radius {
                        let sx = x + dx
                        guard sx >= 0, sx < width else { continue }
                        neighbourhood.append(luma[sy * width + sx])
                    }
                }
                guard neighbourhood.count > 2 else { continue }
                neighbourhood.sort()
                let median = neighbourhood[neighbourhood.count / 2]
                let deviation = abs(luma[y * width + x] - median)
                guard deviation > sensitivity.floor else { continue }

                // How much this neighbourhood varies anyway, measured the same
                // robust way so the damage cannot inflate its own yardstick.
                var spread = [Float](); spread.reserveCapacity(neighbourhood.count)
                for value in neighbourhood { spread.append(abs(value - median)) }
                spread.sort()
                let variation = max(spread[spread.count / 2], sensitivity.floor / threshold)

                if deviation / variation > threshold {
                    mask[y * width + x] = 255
                }
            }
        }

        // Grow the mask by a pixel. An inpainter given a mask that stops exactly
        // at the scratch has to blend against the scratch's own soft edge, and
        // leaves a ghost of it behind.
        return dilate(mask, width: width, height: height)
    }

    private static func dilate(_ mask: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = mask
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] > 127 {
                for dy in -1...1 {
                    let sy = y + dy
                    guard sy >= 0, sy < height else { continue }
                    for dx in -1...1 {
                        let sx = x + dx
                        guard sx >= 0, sx < width else { continue }
                        out[sy * width + sx] = 255
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Byte wrangling

enum FrameBytes {

    static func rgba(from image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    static func image(fromRGBA bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        var copy = bytes
        return CGContext(
            data: &copy, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }

    static func resized(_ image: CGImage, to side: Int) -> CGImage? {
        resized(image, toWidth: side, height: side)
    }

    static func resized(_ image: CGImage, toWidth width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func bgraBuffer(from image: CGImage, side: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return buffer
    }

    /// The mask at the model's size, kept binary.
    ///
    /// Nearest neighbour on purpose: a smooth resample turns a hard edge into a
    /// gradient, and the inpainter reads grey as "partly damaged", which leaves
    /// a halo exactly where the repair should be cleanest.
    static func grayBuffer(
        from mask: [UInt8], width: Int, height: Int, side: Int
    ) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, side, side, kCVPixelFormatType_OneComponent8, nil, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let pointer = base.bindMemory(to: UInt8.self, capacity: stride * side)

        for y in 0..<side {
            let sourceY = min(height - 1, y * height / side)
            for x in 0..<side {
                let sourceX = min(width - 1, x * width / side)
                pointer[y * stride + x] = mask[sourceY * width + sourceX]
            }
        }
        return buffer
    }

    static func image(from buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }
}
