//
//  ShowcaseMediaFaultTests.swift
//  AriTests
//
//  The showcase's own picture work on small synthetic pictures: each flaw it
//  can add keeps the picture's size (or, for the upscaler's demo, shrinks it
//  to the stated side), the colour check that refuses a grey "colourised"
//  result, and what still has to be downloaded for a set of demos.
//

import XCTest
@testable import Ari

@MainActor
final class ShowcaseMediaFaultTests: XCTestCase {

    private func picture(width: Int = 64, height: Int = 48) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                rgba[index] = UInt8(x * 4 % 256); rgba[index + 1] = UInt8(y * 5 % 256); rgba[index + 2] = 120
            }
        }
        return FrameBytes.image(fromRGBA: rgba, width: width, height: height)!
    }

    func testEveryFaultKeepsThePicturesSize() throws {
        let source = picture()
        let faults: [ShowcaseDemo.Fault] = [.asIs, .noise(amount: 0.05), .motionBlur(radius: 2), .softFace, .grayscale, .damage]
        for fault in faults {
            let flawed = try XCTUnwrap(ShowcaseMedia.applying(fault, to: source), "\(fault)")
            XCTAssertEqual([flawed.width, flawed.height], [64, 48], "\(fault)")
        }
        let shrunk = try XCTUnwrap(ShowcaseMedia.applying(.shrink(longestSide: 16), to: source))
        XCTAssertEqual(shrunk.width, 16, "the longest side is the one named")
        XCTAssertEqual(shrunk.height, 12)
    }

    func testASoftenedFaceIsBlurredNotMoved() throws {
        let source = picture()
        let soft = try XCTUnwrap(ShowcaseMedia.applying(.softFace, to: source))
        let before = try XCTUnwrap(FrameBytes.rgba(from: source))
        let after = try XCTUnwrap(FrameBytes.rgba(from: soft))
        let difference = zip(before, after).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertGreaterThan(difference, 0, "it changed the picture")
        // The mean red, which a shift would move, stays put.
        let meanRed = { (bytes: [UInt8]) -> Double in
            stride(from: 0, to: bytes.count, by: 4).reduce(0.0) { $0 + Double(bytes[$1]) } / Double(bytes.count / 4)
        }
        XCTAssertEqual(meanRed(before), meanRed(after), accuracy: 12)
    }

    func testColourGainIsMeasuredInChroma() {
        let colour = picture()
        let grey = Colorizer.greyscale(colour)!
        XCTAssertGreaterThan(ShowcaseMedia.colourGained(from: grey, to: colour), ShowcaseMedia.minimumColourGain)
        XCTAssertLessThan(ShowcaseMedia.colourGained(from: grey, to: grey), ShowcaseMedia.minimumColourGain,
                          "a grey result is no gain")
    }

    func testPNGRoundTrip() throws {
        let png = try XCTUnwrap(ShowcaseMedia.png(picture(width: 6, height: 4)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(ShowcaseMedia.load(url)?.width, 6)
        XCTAssertNil(ShowcaseMedia.load(url.appendingPathExtension("missing")))
    }

    func testDemosAreIdentifiedByIdAndShareModelDownloads() throws {
        let demos = ShowcaseDemo.all
        let first = try XCTUnwrap(demos.first)
        XCTAssertEqual(first, first)
        XCTAssertNotEqual(demos[0], demos[1])
        XCTAssertEqual(Set(demos).count, demos.count)

        let showcase = ModelShowcase.shared
        // The first two demos both need the inpainter: it is counted once.
        let pair = Array(demos.prefix(2))
        let single = showcase.downloadMegabytes(for: [pair[0]])
        XCTAssertEqual(showcase.downloadMegabytes(for: pair), single)
        XCTAssertEqual(showcase.downloadMegabytes(for: []), 0)
        let everything = MediaModelCatalog.all.filter { !MediaModelStore.shared.isInstalled($0) }
            .filter { model in demos.contains { $0.models.contains(model) } }
            .reduce(0) { $0 + $1.approximateMegabytes }
        XCTAssertEqual(showcase.downloadMegabytes(for: demos), everything)
    }
}
