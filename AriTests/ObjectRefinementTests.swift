//
//  ObjectRefinementTests.swift
//  AriTests
//
//  Tightening a brush stroke onto the object inside it.
//

import XCTest
import CoreGraphics
@testable import Ari

final class ObjectRefinementTests: XCTestCase {

    private let side = 64

    /// A scene with a thin dark bar down the middle on a light ground — a
    /// leash, a wire, a strap.
    private func leashScene() -> [Float] {
        var rgb = [Float](repeating: 0, count: side * side * 3)
        for y in 0..<side {
            for x in 0..<side {
                let onLeash = x >= 30 && x <= 33
                let value: SIMD3<Float> = onLeash
                    ? SIMD3(0.12, 0.10, 0.14)
                    : SIMD3(0.72, 0.78, 0.55)
                let i = (y * side + x) * 3
                rgb[i] = value.x; rgb[i + 1] = value.y; rgb[i + 2] = value.z
            }
        }
        return rgb
    }

    /// A fat stroke over it, the way a finger paints.
    private func fatStroke() -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: side * side)
        for y in 10..<54 {
            for x in 22..<42 { mask[y * side + x] = 255 }
        }
        return mask
    }

    // MARK: - The point of it

    func testItShrinksAFatStrokeOntoTheLeash() throws {
        let rgb = leashScene()
        let stroke = fatStroke()

        let refined = try XCTUnwrap(
            ObjectRefinement.tighten(mask: stroke, rgb: rgb, width: side, height: side),
            "a dark bar on a light ground is exactly what this is for")

        let before = stroke.lazy.filter { $0 > 127 }.count
        let after = refined.lazy.filter { $0 > 127 }.count
        XCTAssertLessThan(after, before / 2, "the mask should collapse onto the object")

        // The leash itself is kept …
        for y in 20..<40 {
            XCTAssertGreaterThan(refined[y * side + 31], 127, "the leash must stay marked")
        }
        // … and the ground either side of it is let go.
        for y in 20..<40 {
            XCTAssertEqual(refined[y * side + 24], 0, "background inside the stroke must be released")
            XCTAssertEqual(refined[y * side + 40], 0)
        }
    }

    /// A phone-camera frame, a finger-width stroke and a leash inside it.
    ///
    /// The refinement used to be handed the whole frame as floats, which on
    /// a 48-megapixel photo is over half a gigabyte and got the Photos
    /// extension killed; its margins were also in full-resolution pixels,
    /// where six of them is no background at all. This runs the full-size
    /// entry point on a large frame and checks it still finds the leash.
    func testItFindsTheLeashOnAFullSizeFrame() throws {
        let width = 3000, height = 4000
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.72, green: 0.78, blue: 0.55, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.10, blue: 0.14, alpha: 1))
        context.fill(CGRect(x: 1480, y: 0, width: 40, height: height))
        let image = try XCTUnwrap(context.makeImage())

        var stroke = [UInt8](repeating: 0, count: width * height)
        for y in 1000..<3000 {
            for x in 1300..<1700 { stroke[y * width + x] = 255 }
        }

        let refined = try XCTUnwrap(
            ObjectRefinement.tighten(mask: stroke, width: width, height: height, image: image))
        XCTAssertEqual(refined.count, width * height)

        let before = stroke.lazy.filter { $0 > 127 }.count
        let after = refined.lazy.filter { $0 > 127 }.count
        XCTAssertLessThan(after, before / 4, "the stroke should collapse onto the leash")
        for y in stride(from: 1100, to: 2900, by: 100) {
            XCTAssertGreaterThan(refined[y * width + 1500], 127, "the leash must stay marked")
            XCTAssertEqual(refined[y * width + 1350], 0, "ground inside the stroke must be released")
            XCTAssertEqual(refined[y * width + 1650], 0)
        }
        XCTAssertEqual(refined[500 * width + 1500], 0, "nothing outside the stroke is added")
    }

    /// A stroke on a flat wall has no object in it, and pretending otherwise
    /// would replace a scratch repair with a guess.
    func testItDeclinesOnAUniformField() {
        var rgb = [Float](repeating: 0, count: side * side * 3)
        for i in 0..<(side * side) {
            rgb[i * 3] = 0.6; rgb[i * 3 + 1] = 0.6; rgb[i * 3 + 2] = 0.62
        }
        XCTAssertNil(ObjectRefinement.tighten(mask: fatStroke(), rgb: rgb,
                                              width: side, height: side),
                     "nothing to tighten onto means heal the stroke as drawn")
    }

    /// Something the same colour elsewhere in the frame must not be dragged
    /// in — only what the stroke actually touched.
    func testItKeepsOnlyWhatTheStrokeTouched() throws {
        var rgb = leashScene()
        // A second dark bar well away from the stroke.
        for y in 0..<side {
            for x in 5..<8 {
                let i = (y * side + x) * 3
                rgb[i] = 0.12; rgb[i + 1] = 0.10; rgb[i + 2] = 0.14
            }
        }
        let refined = try XCTUnwrap(
            ObjectRefinement.tighten(mask: fatStroke(), rgb: rgb, width: side, height: side))

        for y in 20..<40 {
            XCTAssertEqual(refined[y * side + 6], 0,
                           "a matching object the stroke never touched must be left alone")
        }
    }

    /// Guard against the classifier running away into the background: a
    /// result larger than the stroke is worse than no refinement.
    func testItDeclinesWhenTheResultWouldGrow() {
        // Inverted scene: the stroke sits on the *light* minority and the
        // surround is dark, so classification could spread outward.
        var rgb = [Float](repeating: 0, count: side * side * 3)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 3
                let light = x >= 22 && x < 42 && y >= 10 && y < 54
                let v: Float = light ? 0.9 : 0.1
                rgb[i] = v; rgb[i + 1] = v; rgb[i + 2] = v
            }
        }
        // Stroke exactly covers the light patch; there is nothing thinner
        // inside it to find.
        let result = ObjectRefinement.tighten(mask: fatStroke(), rgb: rgb,
                                              width: side, height: side)
        if let result {
            let after = result.lazy.filter { $0 > 127 }.count
            let before = fatStroke().lazy.filter { $0 > 127 }.count
            XCTAssertLessThanOrEqual(after, before)
        }
    }

    func testItDeclinesAnEmptyOrWholeFrameMask() {
        let rgb = leashScene()
        XCTAssertNil(ObjectRefinement.tighten(mask: [UInt8](repeating: 0, count: side * side),
                                              rgb: rgb, width: side, height: side))
        XCTAssertNil(ObjectRefinement.tighten(mask: [UInt8](repeating: 255, count: side * side),
                                              rgb: rgb, width: side, height: side),
                     "a mask over the whole picture has no surround to learn from")
    }

    // MARK: - Shape helpers

    func testDilateAndErodeAreOpposites() {
        var mask = [Bool](repeating: false, count: side * side)
        for y in 20..<40 { for x in 20..<40 { mask[y * side + x] = true } }

        let grown = ObjectRefinement.dilate(mask, width: side, height: side, by: 2)
        let shrunk = ObjectRefinement.erode(grown, width: side, height: side, by: 2)
        XCTAssertEqual(shrunk, mask)
    }
}
