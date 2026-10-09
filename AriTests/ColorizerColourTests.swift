//
//  ColorizerColourTests.swift
//  AriTests
//
//  Colorize has to put colour in. On an iPhone it didn't: the colourizer ran
//  on the Neural Engine, its float16 arithmetic collapsed DDColor's a and b to
//  almost nothing, and the "What each tool does" demo came back as grey as it
//  went in (7.1.0 build 733). These check the step after the network with a
//  known prediction, the guard that catches a collapsed one, where the model
//  is allowed to run, and — when the model is on this device — the model and
//  the showcase demo end to end.
//

import XCTest
import CoreML
import CoreGraphics
@testable import Ari

final class ColorizerColourTests: XCTestCase {

    // MARK: After the network, with a known prediction

    /// A grey picture given a known, plainly coloured a and b must come out
    /// coloured — about as coloured as the a and b say.
    func testAKnownPredictionComesOutInColour() throws {
        let width = 96, height = 64, side = 16
        let grey = greyGradient(width: width, height: height)
        XCTAssertLessThan(Colorizer.meanChroma(of: grey), 1, "the test input should be grey")

        let l = try XCTUnwrap(Colorizer.lightnessPlane(of: grey))
        // a = 30, b = 25: a warm orange, chroma ≈ 39.
        let chroma = [Float](repeating: 30, count: side * side) + [Float](repeating: 25, count: side * side)
        let result = try Colorizer.compose(l: l, chroma: chroma, side: side,
                                           width: width, height: height, strength: 1)

        XCTAssertEqual(result.width, width)
        XCTAssertEqual(result.height, height)
        let measured = Colorizer.meanChroma(of: result)
        // Clipping at the darkest and brightest ends of the ramp costs some.
        XCTAssertGreaterThan(measured, 20, "a known prediction came out with chroma \(measured)")
        XCTAssertGreaterThan(meanSaturation(result), meanSaturation(grey) + 0.15)
    }

    /// The prediction is read the way Core ML laid it out. A float16 output
    /// with padded rows — the shape a GPU or Neural Engine buffer can take —
    /// must give the same planes as a packed float32 one.
    func testPredictionIsReadThroughItsStrides() throws {
        let side = 8, rowStride = side + 8
        let channelStride = side * rowStride
        let storage = UnsafeMutablePointer<Float16>.allocate(capacity: 2 * channelStride)
        defer { storage.deallocate() }
        storage.initialize(repeating: 999, count: 2 * channelStride)
        var expected = [Float](repeating: 0, count: 2 * side * side)
        for channel in 0..<2 {
            for row in 0..<side {
                for column in 0..<side {
                    let value = Float(channel == 0 ? row * 3 - column : column * 2 - row)
                    storage[channel * channelStride + row * rowStride + column] = Float16(value)
                    expected[channel * side * side + row * side + column] = value
                }
            }
        }
        let padded = try MLMultiArray(
            dataPointer: UnsafeMutableRawPointer(storage),
            shape: [1, 2, NSNumber(value: side), NSNumber(value: side)],
            dataType: .float16,
            strides: [NSNumber(value: 2 * channelStride), NSNumber(value: channelStride),
                      NSNumber(value: rowStride), 1]
        )
        XCTAssertEqual(try Colorizer.chromaPlanes(padded, side: side), expected,
                       "the padding between rows was read as colour")

        let packed = try MLMultiArray(shape: [1, 2, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
        for index in 0..<expected.count { packed[index] = NSNumber(value: expected[index]) }
        XCTAssertEqual(try Colorizer.chromaPlanes(packed, side: side), expected)
    }

    /// What a float16 collapse looks like — a and b of a few hundredths, or
    /// not numbers at all — is caught, and a real prediction is not.
    func testACollapsedPredictionIsCaught() {
        let plane = 64
        let collapsed = [Float](repeating: 0.04, count: plane) + [Float](repeating: -0.03, count: plane)
        XCTAssertTrue(Colorizer.hasCollapsed(collapsed))

        var broken = [Float](repeating: 12, count: 2 * plane)
        broken[5] = .nan
        XCTAssertTrue(Colorizer.hasCollapsed(broken))

        // A muted but real prediction: a sky, chroma ≈ 9.
        let muted = [Float](repeating: -3, count: plane) + [Float](repeating: -8.5, count: plane)
        XCTAssertFalse(Colorizer.hasCollapsed(muted))
    }

    /// The colourizer must not be placed on the Neural Engine; nothing else
    /// changes where it runs.
    func testTheColourizerStaysOffTheNeuralEngine() {
        let colorizer = MediaModelCatalog.colorizer
        XCTAssertEqual(colorizer.computeUnits(memoryConstrained: false), .cpuAndGPU)
        XCTAssertEqual(colorizer.computeUnits(memoryConstrained: true), .cpuOnly)
        XCTAssertEqual(MediaModelCatalog.realESRGANx4.computeUnits(memoryConstrained: false), .all)
        XCTAssertEqual(MediaModelCatalog.nafnet.computeUnits(memoryConstrained: false), .all)
    }

    /// A saved grey result from before the fix is not shown again: the
    /// colorize demo's fingerprint carries the colourizer's revision, and the
    /// other demos keep theirs.
    func testTheColourizeDemoIsMadeAgain() throws {
        XCTAssertGreaterThanOrEqual(ShowcaseDemo.modelRevisions[MediaModelCatalog.colorizer.id] ?? 0, 2)
        for demo in ShowcaseDemo.all {
            let usesColourizer = demo.models.contains { $0.id == MediaModelCatalog.colorizer.id }
            let revised = demo.models.contains { ShowcaseDemo.modelRevisions[$0.id] != nil }
            XCTAssertEqual(usesColourizer, revised, "\(demo.id) would be made again for no reason")
        }
    }

    // MARK: The real model, when it is on this device

    /// DDColor over the showcase's grey picture, at every placement Core ML
    /// offers here. The simulator runs them all on the CPU; a Mac or an
    /// iPhone runs `.cpuAndNeuralEngine` on the Neural Engine, which is only
    /// reported, since that is the placement Ari no longer uses.
    @MainActor
    func testTheModelPutsColourIntoTheShowcasePicture() async throws {
        let descriptor = MediaModelCatalog.colorizer
        try await requireModel(descriptor)
        let demo = try XCTUnwrap(ShowcaseDemo.all.first { $0.id == "colorize" })
        let input = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        let url = try await MediaModelStore.shared.install(descriptor)

        let placements: [(String, MLComputeUnits)] = [
            ("cpuOnly", .cpuOnly), ("cpuAndGPU", .cpuAndGPU),
            ("all", .all), ("cpuAndNeuralEngine", .cpuAndNeuralEngine),
        ]
        for (name, units) in placements {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let model = try MLModel(contentsOf: url, configuration: configuration)
            // No fallback: this measures the placement itself.
            let colorizer = try XCTUnwrap(Colorizer(model: model))
            let output = try await colorizer.colorize(input, strength: 1)
            let chroma = Colorizer.meanChroma(of: output)
            print("colorize \(name): mean chroma \(chroma), saturation \(meanSaturation(output)) (input \(Colorizer.meanChroma(of: input)))")
            if units != .cpuAndNeuralEngine {
                XCTAssertGreaterThan(chroma, 6, "\(name): the result is still black and white")
            }
        }

        // And the way Ari itself makes it, fallback included.
        let output = try await Colorizer.make(descriptor).colorize(input)
        XCTAssertGreaterThan(ShowcaseMedia.colourGained(from: input, to: output), ShowcaseMedia.minimumColourGain)
    }

    /// The demo as the sheet runs it: the saved result must be visibly more
    /// saturated than the grey picture the model was given.
    @MainActor
    func testTheColourizeDemoResultIsMoreSaturatedThanItsInput() async throws {
        try await requireModel(MediaModelCatalog.colorizer)
        let demo = try XCTUnwrap(ShowcaseDemo.all.first { $0.id == "colorize" })
        let input = try XCTUnwrap(ShowcaseMedia.input(for: demo))

        let showcase = ModelShowcase.shared
        showcase.cancelAll()
        try await waitUntil(timeout: 120) { showcase.running == nil }
        showcase.run(demo)
        try await waitUntil(timeout: 600) { showcase.running == nil && showcase.queued.isEmpty }
        guard case .done(let url, _) = showcase.outcomes[demo.id] else {
            return XCTFail("the colorize demo didn't finish: \(String(describing: showcase.outcomes[demo.id]))")
        }
        let result = try XCTUnwrap(ShowcaseMedia.load(url))
        let before = meanSaturation(input), after = meanSaturation(result)
        print("colorize demo: saturation \(before) → \(after), chroma \(Colorizer.meanChroma(of: input)) → \(Colorizer.meanChroma(of: result))")
        XCTAssertLessThan(before, 0.02, "the demo's input should be black and white")
        XCTAssertGreaterThan(after - before, 0.08, "the demo's result is as grey as its input")
    }

    // MARK: Helpers

    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out after \(timeout)s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// The model is 212 MB. It is used when this device already has it, and
    /// fetched only when asked (TEST_RUNNER_ARI_FETCH_COLORIZER=1).
    @MainActor
    private func requireModel(_ descriptor: MediaModel) async throws {
        if MediaModelStore.shared.isInstalled(descriptor) { return }
        guard ProcessInfo.processInfo.environment["ARI_FETCH_COLORIZER"] == "1" else {
            throw XCTSkip("\(descriptor.id) isn't installed; set TEST_RUNNER_ARI_FETCH_COLORIZER=1 to fetch it")
        }
        _ = try await MediaModelStore.shared.install(descriptor)
    }

    private func greyGradient(width: Int, height: Int) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = UInt8(40 + (x * 170) / max(1, width - 1))
                let index = (y * width + x) * 4
                pixels[index] = value; pixels[index + 1] = value; pixels[index + 2] = value
            }
        }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    /// Mean HSV saturation, 0…1.
    private func meanSaturation(_ image: CGImage) -> Double {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var total = 0.0
        for index in 0..<(width * height) {
            let r = pixels[index * 4], g = pixels[index * 4 + 1], b = pixels[index * 4 + 2]
            let high = max(r, g, b), low = min(r, g, b)
            total += high == 0 ? 0 : Double(high - low) / Double(high)
        }
        return total / Double(width * height)
    }
}
