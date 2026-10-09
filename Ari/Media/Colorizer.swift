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
//  It never runs on the Neural Engine. DDColor is a float32 ML program; given
//  `.all`, an iPhone places it on the Neural Engine, which computes in
//  float16, and the a and b came back as next to nothing: the picture stayed
//  as grey as it went in (iPhone 17 Pro Max, 7.1.0 build 733), while the same
//  code on the Mac and on the simulator's CPU gave colour (the showcase sample
//  reaches a mean chroma of about 17). ConvNeXt's layer norms square their
//  activations, which is where float16 runs out of range. The CPU and GPU
//  compute in float32. As a second line, a prediction whose colour has
//  collapsed is run again on the CPU before anything is shown.
//

import Foundation
import CoreML
import CoreGraphics
import os

private let colorizerLog = Logger(subsystem: "com.blaineam.Ari", category: "Colorize")

actor Colorizer {

    private let model: MLModel
    private let side: Int
    /// True when the network wants the grey picture as RGB rather than L.
    private let takesRGB: Bool
    private let inputName: String
    private let outputName: String
    /// Where the compiled model is, so a collapsed prediction can be run again
    /// on the CPU. Nil when the model was handed over already loaded.
    private let modelURL: URL?
    private let computeUnits: MLComputeUnits
    private var cpuModel: MLModel?

    init?(model: MLModel, url: URL? = nil, computeUnits: MLComputeUnits = .cpuOnly) {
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
        self.modelURL = url
        self.computeUnits = computeUnits
    }

    static func make(_ descriptor: MediaModel) async throws -> Colorizer {
        let url = try await MediaModelStore.shared.install(descriptor)
        let configuration = MLModelConfiguration()
        let units = descriptor.computeUnits(memoryConstrained: PhotoCanvas.memoryConstrained)
        configuration.computeUnits = units
        let model = try MLModel(contentsOf: url, configuration: configuration)
        guard let colorizer = Colorizer(model: model, url: url, computeUnits: units) else {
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

        var chroma = try predict(input, on: model)
        if Self.hasCollapsed(chroma), computeUnits != .cpuOnly, let modelURL {
            // Colour that came back as almost nothing is a precision failure,
            // not a grey picture: DDColor gives even a grey wall some tint.
            // The CPU computes in float32 and is always right, just slower.
            colorizerLog.error("Colorize: the prediction had no colour (mean chroma \(Self.meanChroma(chroma), format: .fixed(precision: 2))), running it again on the CPU")
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let cpu = try cpuModel ?? MLModel(contentsOf: modelURL, configuration: configuration)
            cpuModel = cpu
            chroma = try predict(input, on: cpu)
        }
        // The original lightness, not the resized one: detail is all in L.
        return try Self.compose(l: source.l, chroma: chroma, side: side,
                                width: width, height: height, strength: strength)
    }

    private func predict(_ input: MLMultiArray, on model: MLModel) throws -> [Float] {
        let features = try MLDictionaryFeatureProvider(dictionary: [inputName: input])
        let output = try model.prediction(from: features)
        guard let array = output.featureValue(for: outputName)?.multiArrayValue else {
            throw MediaEnhancementError.processingFailed("the model returned nothing")
        }
        return try Self.chromaPlanes(array, side: side)
    }

    // MARK: Reading the prediction

    /// The a and b planes, a then b, each `side`×`side`, as plain floats.
    ///
    /// Read through the array's own strides: an output that comes back from
    /// the GPU or the Neural Engine can be laid out with padded rows, and
    /// reading it as if it were packed shears the colour off its picture.
    static func chromaPlanes(_ array: MLMultiArray, side: Int) throws -> [Float] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard shape.count == 4, shape[1] == 2, shape[2] == side, shape[3] == side else {
            throw MediaEnhancementError.processingFailed("the model returned colour of the wrong shape \(shape)")
        }
        let plane = side * side
        var values = [Float](repeating: 0, count: 2 * plane)
        func gather(_ read: (Int) -> Float) {
            for channel in 0..<2 {
                for row in 0..<side {
                    let source = channel * strides[1] + row * strides[2]
                    let target = channel * plane + row * side
                    for column in 0..<side {
                        values[target + column] = read(source + column * strides[3])
                    }
                }
            }
        }
        switch array.dataType {
        case .float16:
            let raw = array.dataPointer.assumingMemoryBound(to: Float16.self)
            gather { Float(raw[$0]) }
        case .float32:
            let raw = array.dataPointer.assumingMemoryBound(to: Float.self)
            gather { raw[$0] }
        case .double:
            let raw = array.dataPointer.assumingMemoryBound(to: Double.self)
            gather { Float(raw[$0]) }
        default:
            throw MediaEnhancementError.processingFailed("the model returned colour in an unreadable format")
        }
        return values
    }

    /// Mean chroma, √(a² + b²), of a and b planes laid end to end. NaN when any
    /// value is not finite.
    static func meanChroma(_ chroma: [Float]) -> Float {
        let plane = chroma.count / 2
        guard plane > 0 else { return 0 }
        var total: Float = 0
        for index in 0..<plane {
            let a = chroma[index], b = chroma[plane + index]
            guard a.isFinite, b.isFinite else { return .nan }
            total += (a * a + b * b).squareRoot()
        }
        return total / Float(plane)
    }

    /// Colour below this is no colour at all. DDColor gives a real
    /// photograph a mean chroma in the tens; a float16 collapse leaves it
    /// under a tenth.
    static let collapsedChroma: Float = 1

    static func hasCollapsed(_ chroma: [Float]) -> Bool {
        let mean = meanChroma(chroma)
        return !mean.isFinite || mean < collapsedChroma
    }

    /// Mean chroma of a picture, in Lab units — 0 for a grey one. For tests
    /// and the showcase's own check.
    static func meanChroma(of image: CGImage) -> Float {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard width > 0, height > 0, let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var total: Float = 0
        for index in 0..<(width * height) {
            let (a, b) = chromaticity(rgba[index * 4], rgba[index * 4 + 1], rgba[index * 4 + 2])
            total += (a * a + b * b).squareRoot()
        }
        return total / Float(width * height)
    }

    /// sRGB to Lab a and b, D65.
    static func chromaticity(_ r8: UInt8, _ g8: UInt8, _ b8: UInt8) -> (Float, Float) {
        let r = linear(Float(r8) / 255), g = linear(Float(g8) / 255), b = linear(Float(b8) / 255)
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        let fx = pivot(x), fy = pivot(y), fz = pivot(z)
        return (500 * (fx - fy), 200 * (fy - fz))
    }

    /// The colourised picture from its lightness and the predicted a and b at
    /// the model's size: the step after the network, on its own so it can be
    /// checked with a known prediction.
    static func compose(
        l: [Float], chroma: [Float], side: Int, width: Int, height: Int, strength: Float
    ) throws -> CGImage {
        let plane = side * side
        let values = chroma.map { $0 * strength }
        let a = resample(Array(values[0..<plane]), from: (side, side), to: (width, height))
        let b = resample(Array(values[plane..<(2 * plane)]), from: (side, side), to: (width, height))
        return try image(l: l, a: a, b: b, width: width, height: height)
    }

    /// The lightness plane of a picture, as `colorize` reads it.
    static func lightnessPlane(of image: CGImage) -> [Float]? {
        lab(from: image)?.l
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
