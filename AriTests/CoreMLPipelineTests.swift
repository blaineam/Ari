//
//  CoreMLPipelineTests.swift
//  AriTests
//
//  The pixel work around the Core ML image models, run end to end on real
//  (tiny) models instead of the 200 MB ones: the tiled processor cuts a
//  picture of any size into overlapping tiles, runs each, and cross-fades them
//  back — so an identity model must give the picture back unchanged, and a ×2
//  model must give it back twice the size — through both the array and the
//  image ports. The colorizer feeds the network the picture's lightness and
//  composes its a and b planes, and runs a collapsed prediction again on the
//  CPU.
//

import XCTest
import CoreML
@testable import Ari

final class CoreMLPipelineTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreMLPipelineTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        try super.tearDownWithError()
    }

    // MARK: Fixtures

    /// A picture with a different colour in every pixel, so a misplaced tile
    /// shows up as a wrong value rather than hiding in a flat field.
    private func gradient(width: Int, height: Int) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                rgba[index] = UInt8((x * 255) / max(1, width - 1))
                rgba[index + 1] = UInt8((y * 255) / max(1, height - 1))
                rgba[index + 2] = UInt8(((x + y) * 7) % 256)
            }
        }
        return FrameBytes.image(fromRGBA: rgba, width: width, height: height)!
    }

    private func pixels(_ image: CGImage) -> [UInt8] {
        FrameBytes.rgba(from: image)!
    }

    private func processor(_ spec: Data) throws -> CoreMLImageProcessor {
        let (model, _) = try TinyCoreMLModels.load(spec, in: folder)
        return try XCTUnwrap(CoreMLImageProcessor(model: model))
    }

    private func assertSame(_ a: [UInt8], _ b: [UInt8], tolerance: Int, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, message, file: file, line: line)
        var worst = 0
        for index in a.indices where index % 4 != 3 {
            worst = max(worst, abs(Int(a[index]) - Int(b[index])))
        }
        XCTAssertLessThanOrEqual(worst, tolerance, "\(message): worst channel difference \(worst)", file: file, line: line)
    }

    // MARK: Tiled processing

    func testAnIdentityModelGivesThePictureBackAcrossTileSeams() async throws {
        let processor = try processor(TinyCoreMLModels.relu)
        let input = gradient(width: 21, height: 13)   // several 8-pixel tiles, ragged edges

        let progress = ProgressLog()
        let output = try await processor.process(input) { progress.append($0) }

        XCTAssertEqual(output.width, 21)
        XCTAssertEqual(output.height, 13)
        assertSame(pixels(output), pixels(input), tolerance: 1, "the cross-fade of identical tiles is the tile")
        XCTAssertEqual(progress.values.last, 1)
        XCTAssertEqual(progress.values, progress.values.sorted(), "progress only moves forward")
    }

    func testAPictureSmallerThanATileIsPaddedNotRefused() async throws {
        let processor = try processor(TinyCoreMLModels.relu)
        let input = gradient(width: 5, height: 3)
        let output = try await processor.process(input)
        XCTAssertEqual(output.width, 5)
        assertSame(pixels(output), pixels(input), tolerance: 1, "edge-clamped padding is cut away again")
    }

    func testAnUpscalerDoublesThePicture() async throws {
        let processor = try processor(TinyCoreMLModels.upscale2)
        let scale = await processor.scaleFactor
        XCTAssertEqual(scale, 2)
        let input = gradient(width: 11, height: 9)
        let output = try await processor.process(input)
        XCTAssertEqual(output.width, 22)
        XCTAssertEqual(output.height, 18)

        let source = pixels(input), result = pixels(output)
        for (x, y) in [(0, 0), (5, 4), (10, 8), (7, 2)] {
            for channel in 0..<3 {
                let expected = Int(source[(y * 11 + x) * 4 + channel])
                let got = Int(result[((y * 2 + 1) * 22 + (x * 2 + 1)) * 4 + channel])
                XCTAssertLessThanOrEqual(abs(expected - got), 1, "pixel (\(x),\(y)) channel \(channel)")
            }
        }
    }

    func testAnImageTypedModelRunsThroughTheImagePort() async throws {
        let processor = try processor(TinyCoreMLModels.reluImage)
        let input = gradient(width: 12, height: 10)
        let output = try await processor.process(input)
        XCTAssertEqual(output.width, 12)
        assertSame(pixels(output), pixels(input), tolerance: 2, "8-bit in, 8-bit out, no colour management")
    }

    // MARK: Colorizer

    private func colorizer(computeUnits: MLComputeUnits = .cpuOnly, keepURL: Bool = false) throws -> Colorizer {
        let (model, compiled) = try TinyCoreMLModels.load(TinyCoreMLModels.lightnessToChroma, in: folder)
        return try XCTUnwrap(Colorizer(model: model, url: keepURL ? compiled : nil, computeUnits: computeUnits))
    }

    func testTheColorizerRefusesATileModel() throws {
        let (model, _) = try TinyCoreMLModels.load(TinyCoreMLModels.relu, in: folder)
        XCTAssertNil(Colorizer(model: model), "three channels out isn't a and b")
    }

    func testAGreyPictureComesBackColouredAtItsOwnSize() async throws {
        let grey = try XCTUnwrap(Colorizer.greyscale(gradient(width: 30, height: 20)))
        XCTAssertLessThan(Colorizer.meanChroma(of: grey), 1)

        let colorizer = try colorizer()
        let coloured = try await colorizer.colorize(grey, strength: 0.5)
        XCTAssertEqual(coloured.width, 30)
        XCTAssertEqual(coloured.height, 20)
        XCTAssertGreaterThan(Colorizer.meanChroma(of: coloured), 10)
    }

    func testStrengthScalesTheColour() async throws {
        let grey = try XCTUnwrap(Colorizer.greyscale(gradient(width: 16, height: 16)))
        let colorizer = try colorizer()
        let faint = Colorizer.meanChroma(of: try await colorizer.colorize(grey, strength: 0.1))
        let strong = Colorizer.meanChroma(of: try await colorizer.colorize(grey, strength: 0.5))
        XCTAssertGreaterThan(strong, faint)
    }

    func testACollapsedPredictionIsRunAgainOnTheCPU() async throws {
        // A black picture has L = 0, so the stand-in predicts no colour at all
        // — exactly what a float16 collapse looks like. Off the CPU, with the
        // model's file known, that is retried; the retry is no better here,
        // and the picture still comes back.
        let black = FrameBytes.image(fromRGBA: [UInt8](repeating: 0, count: 8 * 8 * 4).enumerated().map { $0.offset % 4 == 3 ? 255 : 0 }, width: 8, height: 8)!
        let colorizer = try colorizer(computeUnits: .cpuAndGPU, keepURL: true)
        let result = try await colorizer.colorize(black)
        XCTAssertEqual(result.width, 8)
        XCTAssertLessThan(Colorizer.meanChroma(of: result), 1)
    }

    func testStrengthSettingIsClamped() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: Colorizer.strengthKey)
        defer {
            if let saved { defaults.set(saved, forKey: Colorizer.strengthKey) } else { defaults.removeObject(forKey: Colorizer.strengthKey) }
        }
        defaults.removeObject(forKey: Colorizer.strengthKey)
        XCTAssertEqual(Colorizer.strength, Colorizer.defaultStrength)
        defaults.set(9.0, forKey: Colorizer.strengthKey)
        XCTAssertEqual(Colorizer.strength, Colorizer.strengthRange.upperBound)
        defaults.set(0.0, forKey: Colorizer.strengthKey)
        XCTAssertEqual(Colorizer.strength, Colorizer.strengthRange.lowerBound)
        defaults.set(1.0, forKey: Colorizer.strengthKey)
        XCTAssertEqual(Colorizer.strength, 1)
    }

    func testChromaIsReadInEveryFloatFormatAndRefusedOtherwise() throws {
        for type in [MLMultiArrayDataType.float16, .float32, .double] {
            let array = try MLMultiArray(shape: [1, 2, 2, 2], dataType: type)
            for index in 0..<8 { array[index] = NSNumber(value: Double(index)) }
            XCTAssertEqual(try Colorizer.chromaPlanes(array, side: 2), (0..<8).map(Float.init), "\(type.rawValue)")
        }
        let ints = try MLMultiArray(shape: [1, 2, 2, 2], dataType: .int32)
        XCTAssertThrowsError(try Colorizer.chromaPlanes(ints, side: 2))
        let wrong = try MLMultiArray(shape: [1, 3, 2, 2], dataType: .float32)
        XCTAssertThrowsError(try Colorizer.chromaPlanes(wrong, side: 2))
    }

    func testDiagnosticDescriptions() {
        XCTAssertEqual(Colorizer.describe(MLComputeUnits.cpuOnly), "cpuOnly")
        XCTAssertEqual(Colorizer.describe(MLComputeUnits.cpuAndGPU), "cpuAndGPU")
        XCTAssertEqual(Colorizer.describe(MLComputeUnits.all), "all")
        XCTAssertEqual(Colorizer.describe(MLComputeUnits.cpuAndNeuralEngine), "cpuAndNeuralEngine")
        XCTAssertEqual(Colorizer.describe(MLMultiArrayDataType.float16), "float16")
        XCTAssertEqual(Colorizer.describe(MLMultiArrayDataType.float32), "float32")
        XCTAssertEqual(Colorizer.describe(MLMultiArrayDataType.double), "float64")
        XCTAssertEqual(Colorizer.describe(MLMultiArrayDataType.int32), "int32")
        XCTAssertEqual(Colorizer.stats([][...]), "empty")
        XCTAssertEqual(Colorizer.stats([1, 2, 3][...]), "mean 2.00 min 1.00 max 3.00")
        XCTAssertTrue(Colorizer.meanChroma([Float.nan, 0]).isNaN)
        XCTAssertEqual(Colorizer.meanChroma([]), 0)
        XCTAssertTrue(Colorizer.hasCollapsed([Float.nan, 0]), "a NaN prediction counts as collapsed")

        let premultiplied = gradient(width: 2, height: 2)
        XCTAssertTrue(Colorizer.formatDescription(of: premultiplied).hasPrefix("2x2 bpc=8 bpp=32"))
        var gray: [UInt8] = [0, 255, 128, 64]
        let grayImage = CGContext(data: &gray, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 2,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        XCTAssertTrue(Colorizer.formatDescription(of: grayImage).contains("alpha=none"))
    }

    func testResampleIsBilinearAndIdentityAtTheSameSize() {
        let plane: [Float] = [0, 10, 20, 30]
        XCTAssertEqual(Colorizer.resample(plane, from: (2, 2), to: (2, 2)), plane)
        let up = Colorizer.resample(plane, from: (2, 2), to: (3, 3))
        XCTAssertEqual(up, [0, 5, 10, 10, 15, 20, 20, 25, 30])
    }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func append(_ value: Double) { lock.withLock { stored.append(value) } }
    }
}
