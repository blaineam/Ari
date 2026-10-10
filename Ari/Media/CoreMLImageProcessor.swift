//
//  CoreMLImageProcessor.swift
//  Ari
//
//  Runs a fixed-shape image-to-image Core ML network over a picture of any size.
//
//  Upscaling, denoising and face restoration are all the same thing from here:
//  a network that takes one square tile of planar RGB and returns another,
//  either the same size or a multiple of it. Anything larger than a tile has to
//  be cut up and put back together, and butting tiles edge to edge leaves a
//  visible grid — each is processed without knowing what is beside it, and the
//  seam is where two independent guesses meet — so tiles overlap and the
//  overlap is cross-faded.
//
//  The shape and the precision come from the model itself rather than from the
//  catalogue: the tile is 512 for Real-ESRGAN and 256 for the restorers, the
//  scale is 4 or 1, and two of the four ship float16 weights where the others
//  are float32. Reading that off the description leaves one fewer thing to get
//  wrong in a table.
//
//  Some models take and return images rather than arrays (Ari's own NAFNet
//  conversions do), so a tile goes in either as planar floats or as a
//  picture, whichever the model's own description asks for.
//

import Foundation
import CoreML
import CoreGraphics
import Accelerate
import CoreImage

actor CoreMLImageProcessor {

    private let model: MLModel
    private let tile: Int
    private let scale: Int
    private let inputName: String
    private let outputName: String
    /// How a tile reaches the network: a float array of the model's own
    /// precision, or a picture.
    private enum Port {
        case array(MLMultiArrayDataType)
        case image(MLImageConstraint)
    }
    private let port: Port
    /// Pixels of shared border between neighbouring tiles. A third of this is
    /// enough to hide a seam; the rest is margin for the network's own edge
    /// falloff, which is worst in the outermost few pixels.
    private let overlap = 48

    init?(model: MLModel) {
        let description = model.modelDescription
        guard let input = description.inputDescriptionsByName.first,
              let output = description.outputDescriptionsByName.first
        else { return nil }

        if let inputShape = input.value.multiArrayConstraint?.shape.map(\.intValue),
           let outputShape = output.value.multiArrayConstraint?.shape.map(\.intValue),
           inputShape.count == 4, outputShape.count == 4,
           inputShape[2] > 0, outputShape[2] % inputShape[2] == 0 {
            self.port = .array(input.value.multiArrayConstraint?.dataType ?? .float32)
            self.tile = inputShape[2]
            self.scale = outputShape[2] / inputShape[2]
        } else if let inputImage = input.value.imageConstraint,
                  let outputImage = output.value.imageConstraint,
                  inputImage.pixelsWide > 0, inputImage.pixelsWide == inputImage.pixelsHigh,
                  outputImage.pixelsWide % inputImage.pixelsWide == 0 {
            self.port = .image(inputImage)
            self.tile = inputImage.pixelsWide
            self.scale = outputImage.pixelsWide / inputImage.pixelsWide
        } else {
            return nil
        }
        self.model = model
        self.inputName = input.key
        self.outputName = output.key
    }

    /// Loads the model, fetching it first if this is the first use.
    ///
    /// The most recent one is kept. The video pipeline asks for its model once
    /// per FRAME, and loading a Core ML model is the slowest thing in that
    /// loop — three hundred loads of the same denoiser for a ten-second clip.
    static func make(_ descriptor: MediaModel) async throws -> CoreMLImageProcessor {
        let url = try await MediaModelStore.shared.install(descriptor)
        let units = descriptor.computeUnits(memoryConstrained: PhotoCanvas.memoryConstrained)
        let key = "\(descriptor.id)|\(url.path)|\(units.rawValue)"
        if let hit = cacheLock.withLock({ cached?.key == key ? cached?.processor : nil }) {
            return hit
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let model = try MLModel(contentsOf: url, configuration: configuration)
        guard let processor = CoreMLImageProcessor(model: model) else {
            throw MediaModelError.compileFailed(
                "\(descriptor.displayName) isn't a tiled image-to-image model"
            )
        }
        cacheLock.withLock { cached = (key, processor) }
        return processor
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cached: (key: String, processor: CoreMLImageProcessor)?

    /// Drops the kept model — after its files are removed, for one.
    static func forgetCached() {
        cacheLock.withLock { cached = nil }
    }

    /// What this model does to a picture's dimensions.
    var scaleFactor: Int { scale }

    /// Processes an image of any size, reporting 0…1 as tiles complete.
    func process(_ image: CGImage, progress: (@Sendable (Double) -> Void)? = nil) throws -> CGImage {
        let width = image.width, height = image.height
        guard let source = Self.rgbPlanes(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the image")
        }

        let outWidth = width * scale, outHeight = height * scale
        // Accumulate weighted colour and the weights themselves, then divide:
        // that cross-fades every overlap without needing to know how many tiles
        // happen to cover a given pixel.
        var accumulated = [Float](repeating: 0, count: outWidth * outHeight * 3)
        var weights = [Float](repeating: 0, count: outWidth * outHeight)

        let origins = tileOrigins(width: width, height: height)
        for (index, origin) in origins.enumerated() {
            let patch = Self.crop(
                source, width: width, height: height, x: origin.x, y: origin.y, side: tile
            )
            let upscaled = try run(patch)
            Self.blend(
                upscaled,
                into: &accumulated, weights: &weights,
                outWidth: outWidth, outHeight: outHeight,
                originX: origin.x * scale, originY: origin.y * scale,
                side: tile * scale,
                feather: overlap * scale
            )
            progress?(Double(index + 1) / Double(origins.count))
        }

        return try Self.image(
            accumulated: accumulated, weights: weights, width: outWidth, height: outHeight
        )
    }

    /// Tile origins that cover the image, with the last row and column pulled
    /// back so they end flush rather than running past the edge.
    private func tileOrigins(width: Int, height: Int) -> [(x: Int, y: Int)] {
        Self.tileOrigins(width: width, height: height, tile: tile, overlap: overlap)
    }

    static func tileOrigins(
        width: Int, height: Int, tile: Int, overlap: Int
    ) -> [(x: Int, y: Int)] {
        let step = max(1, tile - overlap)
        func starts(_ extent: Int) -> [Int] {
            guard extent > tile else { return [0] }
            var values = stride(from: 0, to: extent - tile, by: step).map { $0 }
            values.append(extent - tile)
            return values
        }
        var origins: [(x: Int, y: Int)] = []
        for y in starts(height) {
            for x in starts(width) { origins.append((x, y)) }
        }
        return origins
    }

    /// One tile through the network, in whatever precision it was trained at.
    ///
    /// Two of the four models here are float16 and two are float32. Writing
    /// float32 into a float16 array silently produces garbage rather than an
    /// error, so the type comes from the model's own constraint.
    private func run(_ patch: [Float]) throws -> [Float] {
        switch port {
        case .array(let type): return try runArray(patch, type: type)
        case .image(let constraint): return try runImage(patch, constraint: constraint)
        }
    }

    private func runArray(_ patch: [Float], type inputType: MLMultiArrayDataType) throws -> [Float] {
        let shape = [1, 3, NSNumber(value: tile), NSNumber(value: tile)]
        let input = try MLMultiArray(shape: shape, dataType: inputType)
        switch inputType {
        case .float16:
            let pointer = input.dataPointer.bindMemory(to: Float16.self, capacity: input.count)
            for index in 0..<patch.count { pointer[index] = Float16(patch[index]) }
        default:
            let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
            patch.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: patch.count) }
        }

        let features = try MLDictionaryFeatureProvider(dictionary: [inputName: input])
        let output = try model.prediction(from: features)
        guard let array = output.featureValue(for: outputName)?.multiArrayValue else {
            throw MediaEnhancementError.processingFailed("the model returned nothing")
        }

        let count = array.count
        switch array.dataType {
        case .float16:
            let source = array.dataPointer.bindMemory(to: Float16.self, capacity: count)
            return (0..<count).map { Float(source[$0]) }
        default:
            let source = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            return [Float](UnsafeBufferPointer(start: source, count: count))
        }
    }

    /// Image-typed models do their own scaling to and from bytes, so the tile
    /// goes in as an 8-bit picture and comes back the same way. Colour
    /// management is off at both ends: the network was trained on raw values.
    private func runImage(_ patch: [Float], constraint: MLImageConstraint) throws -> [Float] {
        let plane = tile * tile
        var rgba = [UInt8](repeating: 255, count: plane * 4)
        for index in 0..<plane {
            for channel in 0..<3 {
                rgba[index * 4 + channel] = UInt8(max(0, min(255, patch[channel * plane + index] * 255 + 0.5)))
            }
        }
        guard let tileImage = Self.cgImage(rgba, width: tile, height: tile) else {
            throw MediaEnhancementError.processingFailed("couldn't prepare a tile")
        }
        let input = try MLFeatureValue(cgImage: tileImage, constraint: constraint, options: nil)
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [inputName: input]))
        guard let buffer = output.featureValue(for: outputName)?.imageBufferValue else {
            throw MediaEnhancementError.processingFailed("the model returned nothing")
        }
        let result = CIImage(cvPixelBuffer: buffer)
        let side = tile * scale
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        Self.rawContext.render(
            result, toBitmap: &bytes, rowBytes: side * 4,
            bounds: CGRect(x: 0, y: 0, width: side, height: side),
            format: .RGBA8, colorSpace: nil
        )
        let outPlane = side * side
        var planes = [Float](repeating: 0, count: outPlane * 3)
        for index in 0..<outPlane {
            for channel in 0..<3 {
                planes[channel * outPlane + index] = Float(bytes[index * 4 + channel]) / 255
            }
        }
        return planes
    }

    private static let rawContext = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false,
    ])

    private static func cgImage(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        var rgba = rgba
        return CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }

    // MARK: Pixels

    /// Planar RGB in 0…1, the layout the network wants.
    private static func rgbPlanes(from image: CGImage) -> [Float]? {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var planes = [Float](repeating: 0, count: width * height * 3)
        let plane = width * height
        for index in 0..<plane {
            planes[index] = Float(rgba[index * 4]) / 255
            planes[plane + index] = Float(rgba[index * 4 + 1]) / 255
            planes[2 * plane + index] = Float(rgba[index * 4 + 2]) / 255
        }
        return planes
    }

    /// A square patch, clamped at the edges so a tile never runs off the image.
    private static func crop(
        _ planes: [Float], width: Int, height: Int, x: Int, y: Int, side: Int
    ) -> [Float] {
        var patch = [Float](repeating: 0, count: side * side * 3)
        let sourcePlane = width * height, patchPlane = side * side
        for channel in 0..<3 {
            for row in 0..<side {
                let sourceRow = min(height - 1, max(0, y + row))
                for column in 0..<side {
                    let sourceColumn = min(width - 1, max(0, x + column))
                    patch[channel * patchPlane + row * side + column] =
                        planes[channel * sourcePlane + sourceRow * width + sourceColumn]
                }
            }
        }
        return patch
    }

    /// Adds a tile into the canvas, fading it out towards its edges so the
    /// overlap with its neighbour is a blend rather than a boundary.
    private static func blend(
        _ tile: [Float],
        into accumulated: inout [Float],
        weights: inout [Float],
        outWidth: Int, outHeight: Int,
        originX: Int, originY: Int,
        side: Int,
        feather: Int
    ) {
        let tilePlane = side * side
        let canvasPlane = outWidth * outHeight
        let feather = max(1, min(feather, side / 2))

        func falloff(_ position: Int) -> Float {
            if position >= feather && position < side - feather { return 1 }
            let distance = Float(min(position, side - 1 - position))
            return max(0.0001, min(1, distance / Float(feather)))
        }

        for row in 0..<side {
            let canvasRow = originY + row
            guard canvasRow >= 0, canvasRow < outHeight else { continue }
            let rowWeight = falloff(row)
            for column in 0..<side {
                let canvasColumn = originX + column
                guard canvasColumn >= 0, canvasColumn < outWidth else { continue }
                let weight = rowWeight * falloff(column)
                let canvasIndex = canvasRow * outWidth + canvasColumn
                let tileIndex = row * side + column
                weights[canvasIndex] += weight
                for channel in 0..<3 {
                    accumulated[channel * canvasPlane + canvasIndex] +=
                        tile[channel * tilePlane + tileIndex] * weight
                }
            }
        }
    }

    private static func image(
        accumulated: [Float], weights: [Float], width: Int, height: Int
    ) throws -> CGImage {
        let plane = width * height
        var rgba = [UInt8](repeating: 255, count: plane * 4)
        for index in 0..<plane {
            // The exact weight, not a floor under it. Every tile fades towards
            // its own edge, and at the picture's border no neighbour overlaps
            // to make up the difference: a corner pixel is weighted about 1e-8.
            // Flooring that at 1e-4 divided its colour by ten thousand, so
            // every processed picture came back with black corners and a dark
            // first row and column fading in from each corner.
            let weight = weights[index] > 0 ? weights[index] : 1
            for channel in 0..<3 {
                let value = accumulated[channel * plane + index] / weight
                rgba[index * 4 + channel] = UInt8(max(0, min(255, value * 255)))
            }
        }
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw MediaEnhancementError.processingFailed("couldn't assemble the result")
        }
        return image
    }
}
