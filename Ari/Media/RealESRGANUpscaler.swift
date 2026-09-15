//
//  RealESRGANUpscaler.swift
//  Ari
//
//  Four-times upscaling through a fixed-shape Core ML network.
//
//  The model takes exactly one 512×512 tile and returns 2048×2048, so anything
//  larger has to be cut up and put back together. Butting tiles edge to edge
//  leaves a visible grid — each tile is upscaled without knowing what is beside
//  it, and the seam is where two independent guesses meet — so tiles overlap
//  and the overlap is cross-faded.
//

import Foundation
import CoreML
import CoreGraphics
import Accelerate

actor RealESRGANUpscaler {

    private let model: MLModel
    private let tile: Int
    private let scale: Int
    /// Pixels of shared border between neighbouring tiles. A third of this is
    /// enough to hide a seam; the rest is margin for the network's own edge
    /// falloff, which is worst in the outermost few pixels.
    private let overlap = 48

    init(model: MLModel, tileSize: Int = 512, scaleFactor: Int = 4) {
        self.model = model
        self.tile = tileSize
        self.scale = scaleFactor
    }

    /// Loads the model, fetching it first if this is the first use.
    static func make(_ descriptor: MediaModel = MediaModelCatalog.realESRGANx4) async throws -> RealESRGANUpscaler {
        let url = try await MediaModelStore.shared.install(descriptor)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: url, configuration: configuration)
        return RealESRGANUpscaler(
            model: model, tileSize: descriptor.tileSize, scaleFactor: descriptor.scaleFactor
        )
    }

    /// Upscales an image of any size, reporting 0…1 as tiles complete.
    func upscale(_ image: CGImage, progress: (@Sendable (Double) -> Void)? = nil) throws -> CGImage {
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

    /// One tile through the network. The model is NCHW float32 in 0…1.
    private func run(_ patch: [Float]) throws -> [Float] {
        let input = try MLMultiArray(
            shape: [1, 3, NSNumber(value: tile), NSNumber(value: tile)], dataType: .float32
        )
        let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
        patch.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: patch.count) }

        let features = try MLDictionaryFeatureProvider(dictionary: ["input": input])
        let output = try model.prediction(from: features)
        guard let array = output.featureValue(for: "output")?.multiArrayValue else {
            throw MediaEnhancementError.processingFailed("the model returned nothing")
        }
        let count = array.count
        let source = array.dataPointer.bindMemory(to: Float.self, capacity: count)
        return [Float](UnsafeBufferPointer(start: source, count: count))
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
            let weight = max(weights[index], 0.0001)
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
