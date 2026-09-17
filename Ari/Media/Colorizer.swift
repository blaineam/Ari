//
//  Colorizer.swift
//  Ari
//
//  Putting colour back into a black-and-white picture.
//
//  This one does not go through `CoreMLImageProcessor`, and the reason is worth
//  stating: the network takes a single lightness channel and returns the two
//  colour channels of Lab, not a picture. It also must not be tiled. Colour is
//  the low-frequency part of an image and the network guesses it from context,
//  so each tile would reason about its own square in isolation and pick its own
//  palette — a grass field could come out green on one tile and brown on the
//  next. The whole picture is resized to the network's size instead, and the
//  colour it returns is scaled back up and laid over the ORIGINAL lightness.
//  Nothing sharp is lost that way, because none of the detail lives in colour.
//
//  Two conventions are supported, read off the model's input shape. The
//  SIGGRAPH17 conversion takes raw L in 0…100 (its normalisation layers are
//  inside the model — measured, not documented). DDColor takes the grey picture
//  as three RGB channels in 0…1. Both return Lab a and b.
//
//  Colour comes back timid — SIGGRAPH17's averages a third of a real photo's
//  chroma, DDColor's somewhat more — so `strength` scales a and b before they
//  are laid over the picture. It is a setting, shared by Photo Studio and the
//  film pipeline.
//

import Foundation
import CoreML
import CoreGraphics

actor Colorizer {

    private let model: MLModel
    private let side: Int
    /// True when the network wants the grey picture as RGB rather than L.
    private let takesRGB: Bool
    private let inputName: String
    private let outputName: String

    init?(model: MLModel) {
        let description = model.modelDescription
        guard let input = description.inputDescriptionsByName.first,
              let output = description.outputDescriptionsByName.first,
              let inputShape = input.value.multiArrayConstraint?.shape.map(\.intValue),
              let outputShape = output.value.multiArrayConstraint?.shape.map(\.intValue),
              inputShape.count == 4, inputShape[1] == 1 || inputShape[1] == 3,
              outputShape.count == 4, outputShape[1] == 2
        else { return nil }

        self.model = model
        self.takesRGB = inputShape[1] == 3
        self.inputName = input.key
        self.outputName = output.key
        self.side = inputShape[2]
    }

    static func make(_ descriptor: MediaModel) async throws -> Colorizer {
        let url = try await MediaModelStore.shared.install(descriptor)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = descriptor.computeUnits(memoryConstrained: PhotoCanvas.memoryConstrained)
        let model = try MLModel(contentsOf: url, configuration: configuration)
        guard let colorizer = Colorizer(model: model) else {
            throw MediaModelError.compileFailed(
                "\(descriptor.displayName) isn't a lightness-to-color model"
            )
        }
        return colorizer
    }

    /// How strongly the predicted colour is applied; 1 is the model's own.
    static let strengthKey = "ColorizeStrength"
    static let defaultStrength: Float = 1.4
    static let strengthRange: ClosedRange<Float> = 0.5...2.5

    static var strength: Float {
        let stored = UserDefaults.standard.object(forKey: strengthKey) as? Double
        return min(strengthRange.upperBound, max(strengthRange.lowerBound, stored.map(Float.init) ?? defaultStrength))
    }

    func colorize(_ image: CGImage, strength: Float = Colorizer.strength) throws -> CGImage {
        let width = image.width, height = image.height
        guard let source = Self.lab(from: image) else {
            throw MediaEnhancementError.processingFailed("couldn't read the image")
        }

        // The network sees the whole picture at its own size, so its guess is
        // made in the context of everything else in the frame.
        let scaled = Self.resample(source.l, from: (width, height), to: (side, side))

        let channels = takesRGB ? 3 : 1
        let input = try MLMultiArray(
            shape: [1, NSNumber(value: channels), NSNumber(value: side), NSNumber(value: side)],
            dataType: .float32
        )
        let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
        if takesRGB {
            // The grey the picture would have with no colour at all, in sRGB.
            let plane = side * side
            for index in 0..<plane {
                let grey = Float(Self.rgb(l: scaled[index], a: 0, b: 0).0) / 255
                pointer[index] = grey
                pointer[plane + index] = grey
                pointer[2 * plane + index] = grey
            }
        } else {
            scaled.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: scaled.count) }
        }

        let features = try MLDictionaryFeatureProvider(dictionary: [inputName: input])
        let output = try model.prediction(from: features)
        guard let array = output.featureValue(for: outputName)?.multiArrayValue else {
            throw MediaEnhancementError.processingFailed("the model returned nothing")
        }
        let plane = side * side
        let values: [Float]
        if array.dataType == .float16 {
            let raw = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
            values = (0..<(2 * plane)).map { Float(raw[$0]) * strength }
        } else {
            let raw = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            values = (0..<(2 * plane)).map { raw[$0] * strength }
        }
        let a = Self.resample(Array(values[0..<plane]), from: (side, side), to: (width, height))
        let b = Self.resample(Array(values[plane..<(2 * plane)]), from: (side, side), to: (width, height))

        // The original lightness, not the resized one: detail is all in L.
        return try Self.image(l: source.l, a: a, b: b, width: width, height: height)
    }

    // MARK: Lab

    private static func lab(from image: CGImage) -> (l: [Float], count: Int)? {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var l = [Float](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            l[index] = lightness(rgba[index * 4], rgba[index * 4 + 1], rgba[index * 4 + 2])
        }
        return (l, width * height)
    }

    private static func linear(_ channel: Float) -> Float {
        channel <= 0.04045 ? channel / 12.92 : powf((channel + 0.055) / 1.055, 2.4)
    }

    private static func pivot(_ value: Float) -> Float {
        value > 0.008856 ? powf(value, 1.0 / 3) : (7.787 * value + 16.0 / 116)
    }

    static func lightness(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Float {
        let red = linear(Float(r) / 255), green = linear(Float(g) / 255), blue = linear(Float(b) / 255)
        let y = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        return 116 * pivot(y) - 16
    }

    /// Lab back to sRGB, D65.
    static func rgb(l: Float, a: Float, b: Float) -> (UInt8, UInt8, UInt8) {
        let fy = (l + 16) / 116, fx = fy + a / 500, fz = fy - b / 200
        func inverse(_ value: Float) -> Float {
            let cubed = value * value * value
            return cubed > 0.008856 ? cubed : (value - 16.0 / 116) / 7.787
        }
        let x = inverse(fx) * 0.95047, y = inverse(fy), z = inverse(fz) * 1.08883
        let red = 3.2406 * x - 1.5372 * y - 0.4986 * z
        let green = -0.9689 * x + 1.8758 * y + 0.0415 * z
        let blue = 0.0557 * x - 0.2040 * y + 1.0570 * z
        func encode(_ channel: Float) -> UInt8 {
            let clamped = max(0, channel)
            let value = clamped <= 0.0031308
                ? 12.92 * clamped
                : 1.055 * powf(clamped, 1 / 2.4) - 0.055
            return UInt8(max(0, min(255, value * 255)))
        }
        return (encode(red), encode(green), encode(blue))
    }

    /// Bilinear resampling of one plane.
    static func resample(
        _ plane: [Float], from source: (Int, Int), to target: (Int, Int)
    ) -> [Float] {
        let (sourceWidth, sourceHeight) = source
        let (targetWidth, targetHeight) = target
        if sourceWidth == targetWidth && sourceHeight == targetHeight { return plane }

        var result = [Float](repeating: 0, count: targetWidth * targetHeight)
        let xRatio = Float(sourceWidth - 1) / Float(max(1, targetWidth - 1))
        let yRatio = Float(sourceHeight - 1) / Float(max(1, targetHeight - 1))

        for row in 0..<targetHeight {
            let sourceY = Float(row) * yRatio
            let y0 = min(sourceHeight - 1, Int(sourceY))
            let y1 = min(sourceHeight - 1, y0 + 1)
            let fy = sourceY - Float(y0)
            for column in 0..<targetWidth {
                let sourceX = Float(column) * xRatio
                let x0 = min(sourceWidth - 1, Int(sourceX))
                let x1 = min(sourceWidth - 1, x0 + 1)
                let fx = sourceX - Float(x0)
                let top = plane[y0 * sourceWidth + x0] * (1 - fx) + plane[y0 * sourceWidth + x1] * fx
                let bottom = plane[y1 * sourceWidth + x0] * (1 - fx) + plane[y1 * sourceWidth + x1] * fx
                result[row * targetWidth + column] = top * (1 - fy) + bottom * fy
            }
        }
        return result
    }

    private static func image(
        l: [Float], a: [Float], b: [Float], width: Int, height: Int
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            let (red, green, blue) = rgb(l: l[index], a: a[index], b: b[index])
            rgba[index * 4] = red
            rgba[index * 4 + 1] = green
            rgba[index * 4 + 2] = blue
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
