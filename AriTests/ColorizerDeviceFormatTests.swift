//
//  ColorizerDeviceFormatTests.swift
//  AriTests
//
//  Colorize on an iPhone 17 Pro Max (7.1.0 build 734) still ended in
//  "the colorizer returned no color", while the simulator gave the same demo
//  a mean chroma of about 23. A real device decodes and renders pictures in
//  formats the simulator rarely produces — Display P3, 16-bit, half-float
//  extended range, grey, alpha-first BGRA — so these feed the colorize path
//  each of them and check that the network is given the same lightness and
//  that colour comes out. They use only what Colorizer already had before
//  the fix, so they can be run against older code.
//

import XCTest
import CoreML
import CoreGraphics
@testable import Ari

final class ColorizerDeviceFormatTests: XCTestCase {

    // MARK: The formats a device hands over

    /// The colorize demo's own picture in colour, re-encoded the ways an
    /// iPhone can deliver it.
    private func deviceFormats(of image: CGImage) throws -> [(String, CGImage)] {
        let little16 = CGBitmapInfo.byteOrder16Little.rawValue
        return [
            ("sRGB 8-bit RGBA", try redraw(image, bits: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           info: CGImageAlphaInfo.premultipliedLast.rawValue)),
            ("Display P3 16-bit", try redraw(image, bits: 16, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                             info: CGImageAlphaInfo.premultipliedLast.rawValue | little16)),
            ("half-float extended range", try redraw(image, bits: 16,
                                                     space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                                                     info: CGImageAlphaInfo.premultipliedLast.rawValue
                                                        | CGBitmapInfo.floatComponents.rawValue | little16)),
            ("grey 8-bit", try redraw(image, bits: 8, space: CGColorSpaceCreateDeviceGray(),
                                      info: CGImageAlphaInfo.none.rawValue)),
            ("BGRA alpha first", try redraw(image, bits: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            info: CGImageAlphaInfo.premultipliedFirst.rawValue
                                               | CGBitmapInfo.byteOrder32Little.rawValue)),
            ("grey 16-bit", try redraw(image, bits: 16, space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!,
                                       info: CGImageAlphaInfo.none.rawValue | little16)),
        ]
    }

    private var colorizeDemo: ShowcaseDemo {
        get throws { try XCTUnwrap(ShowcaseDemo.all.first { $0.id == "colorize" }) }
    }

    // MARK: Before the network

    /// Every format gives the network the same lightness as plain 8-bit sRGB,
    /// within rounding — and none of them gives it black.
    func testEveryDeviceFormatGivesTheSameLightness() throws {
        let original = try XCTUnwrap(ShowcaseMedia.original(for: try colorizeDemo))
        let formats = try deviceFormats(of: original)
        let reference = try XCTUnwrap(Colorizer.lightnessPlane(of: formats[0].1))
        let referenceMean = reference.reduce(0, +) / Float(reference.count)
        XCTAssertGreaterThan(referenceMean, 20, "the sample should not be dark")

        for (name, image) in formats.dropFirst() {
            let l = try XCTUnwrap(Colorizer.lightnessPlane(of: image), name)
            XCTAssertEqual(l.count, reference.count, name)
            var difference: Float = 0
            for index in 0..<l.count { difference += abs(l[index] - reference[index]) }
            difference /= Float(l.count)
            let mean = l.reduce(0, +) / Float(l.count)
            print("colorize lightness \(name): mean L \(mean) vs \(referenceMean), mean |ΔL| \(difference)")
            XCTAssertEqual(mean, referenceMean, accuracy: 2, "\(name): the lightness moved")
            XCTAssertLessThan(difference, 2, "\(name): the lightness differs pixel by pixel")
        }
    }

    /// A known prediction laid over each format's lightness comes out
    /// coloured — the path after the network, with a stand-in for it.
    func testAKnownPredictionColoursEveryDeviceFormat() throws {
        let original = try XCTUnwrap(ShowcaseMedia.original(for: try colorizeDemo))
        let side = 32
        // a = 28, b = 22: chroma ≈ 36.
        let chroma = [Float](repeating: 28, count: side * side) + [Float](repeating: 22, count: side * side)
        for (name, image) in try deviceFormats(of: original) {
            let l = try XCTUnwrap(Colorizer.lightnessPlane(of: image), name)
            let result = try Colorizer.compose(l: l, chroma: chroma, side: side,
                                               width: image.width, height: image.height, strength: 1)
            XCTAssertEqual(result.width, image.width, name)
            XCTAssertEqual(result.height, image.height, name)
            let measured = Colorizer.meanChroma(of: result)
            XCTAssertGreaterThan(measured, 6, "\(name): a known colour came out as chroma \(measured)")
        }
    }

    /// The grey picture the demo gives the model is the original's own Lab
    /// lightness with no colour — the convention DDColor was trained on.
    /// Core Image's mono filter, which the demo used, re-curves the tones.
    func testTheDemoGivesTheModelTheOriginalsLightness() throws {
        let demo = try colorizeDemo
        let original = try XCTUnwrap(ShowcaseMedia.original(for: demo))
        let input = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        XCTAssertLessThan(Colorizer.meanChroma(of: input), 1, "the demo's input should be grey")
        let expected = try XCTUnwrap(Colorizer.lightnessPlane(of: original))
        let given = try XCTUnwrap(Colorizer.lightnessPlane(of: input))
        XCTAssertEqual(given.count, expected.count)
        var difference: Float = 0
        for index in 0..<given.count { difference += abs(given[index] - expected[index]) }
        difference /= Float(given.count)
        print("colorize demo input: mean |ΔL| from the original \(difference)")
        XCTAssertLessThan(difference, 1.5, "the demo's grey picture is not the original's lightness")
    }

    /// A prediction with some colour but too little — a few Lab units, where
    /// DDColor gives the sample about 20 — must be run again on the CPU. At
    /// a threshold of 1 it was accepted, and the showcase's own check (a gain
    /// of 3 in the finished picture) then reported "no color".
    func testAWeakPredictionIsRunAgainOnTheCPU() {
        let plane = 64
        let weak = [Float](repeating: 1.6, count: plane) + [Float](repeating: -1.4, count: plane)
        XCTAssertTrue(Colorizer.hasCollapsed(weak), "chroma \(Colorizer.meanChroma(weak)) slipped past the CPU retry")
        let real = [Float](repeating: 14, count: plane) + [Float](repeating: 11, count: plane)
        XCTAssertFalse(Colorizer.hasCollapsed(real))
    }

    // MARK: The real model, when it is on this device

    /// DDColor over every format, the way Ari loads it.
    @MainActor
    func testTheModelColoursEveryDeviceFormat() async throws {
        let descriptor = MediaModelCatalog.colorizer
        if !MediaModelStore.shared.isInstalled(descriptor) {
            guard ProcessInfo.processInfo.environment["ARI_FETCH_COLORIZER"] == "1" else {
                throw XCTSkip("\(descriptor.id) isn't installed; set TEST_RUNNER_ARI_FETCH_COLORIZER=1 to fetch it")
            }
        }
        let colorizer = try await Colorizer.make(descriptor)
        let demo = try colorizeDemo
        let grey = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        for (name, image) in try deviceFormats(of: grey) {
            let output = try await colorizer.colorize(image, strength: 1)
            let chroma = Colorizer.meanChroma(of: output)
            print("colorize model \(name): mean chroma \(chroma)")
            XCTAssertEqual(output.width, image.width, name)
            XCTAssertGreaterThan(chroma, 6, "\(name): the result is still black and white")
        }
    }

    // MARK: Helpers

    private func redraw(_ image: CGImage, bits: Int, space: CGColorSpace, info: UInt32) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: bits,
            bytesPerRow: 0, space: space, bitmapInfo: info
        ), "couldn't make a \(bits)-bit \(String(describing: space.name)) context")
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let result = try XCTUnwrap(context.makeImage())
        XCTAssertEqual(result.bitsPerComponent, bits)
        return result
    }
}
