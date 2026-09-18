//
//  ModelShowcaseTests.swift
//  AriTests
//
//  The showcase's samples ship, load, and are given the faults they claim.
//

import XCTest
import CoreGraphics
@testable import Ari

final class ModelShowcaseTests: XCTestCase {

    func testEverySampleShipsInTheApp() {
        for demo in ShowcaseDemo.all {
            XCTAssertNotNil(demo.sampleURL, "\(demo.sample).\(demo.sampleExtension) is not in the bundle")
            XCTAssertFalse(demo.models.isEmpty, "\(demo.id) names a model the catalog does not have")
        }
    }

    func testIdsAreUnique() {
        XCTAssertEqual(Set(ShowcaseDemo.all.map(\.id)).count, ShowcaseDemo.all.count)
    }

    func testPicturesLoadAtTheWorkingSize() throws {
        for demo in ShowcaseDemo.all where !demo.isFilm {
            let original = try XCTUnwrap(ShowcaseMedia.original(for: demo), demo.id)
            XCTAssertEqual(max(original.width, original.height), demo.workingSide, accuracy: 1, demo.id)
            let input = try XCTUnwrap(ShowcaseMedia.input(for: demo), demo.id)
            switch demo.fault {
            case .shrink(let side):
                XCTAssertEqual(max(input.width, input.height), side, accuracy: 1, demo.id)
            default:
                XCTAssertEqual(input.width, original.width, demo.id)
                XCTAssertEqual(input.height, original.height, demo.id)
            }
        }
    }

    /// An added fault has to actually change the picture, or the "before"
    /// is the original and the demo proves nothing.
    func testAddedFaultsChangeThePicture() throws {
        for demo in ShowcaseDemo.all where !demo.isFilm {
            if case .asIs = demo.fault { continue }
            if case .shrink = demo.fault { continue }
            // Hairline damage moves the average very little; the detector
            // test checks it instead.
            if case .damage = demo.fault { continue }
            let original = try XCTUnwrap(ShowcaseMedia.original(for: demo))
            let input = try XCTUnwrap(ShowcaseMedia.input(for: demo))
            XCTAssertGreaterThan(meanDifference(original, input), 0.01, "\(demo.id): the fault did nothing")
        }
    }

    func testTheRemovalMaskCoversItsRegion() {
        let mask = ShowcaseMedia.mask(for: CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.5), width: 8, height: 8)
        XCTAssertEqual(mask.filter { $0 == 255 }.count, 2 * 4)
        XCTAssertEqual(mask[2 * 8 + 4], 255, "row 2, column 4 is inside")
        XCTAssertEqual(mask[0], 0)
    }

    /// Noise is added to the picture's own values. Grain added in linear
    /// light came out several times this strong in the shadows and washed the
    /// picture out, which no denoiser could undo.
    func testNoiseIsModerateAndKeepsTheBrightness() throws {
        let demo = try XCTUnwrap(ShowcaseDemo.all.first { if case .noise = $0.fault { return true }; return false })
        guard case .noise(let amount) = demo.fault else { return XCTFail() }
        let original = try XCTUnwrap(ShowcaseMedia.original(for: demo))
        let first = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        let second = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        XCTAssertEqual(meanDifference(first, second), 0, "the same noise every time")
        // Mean absolute Gaussian deviation is about 0.8σ, and σ is the
        // amount. Clipping only lowers it.
        XCTAssertLessThan(meanDifference(original, first), amount, "noise stronger than asked for")
        XCTAssertEqual(meanBrightness(first), meanBrightness(original), accuracy: 0.02, "noise shifted the brightness")
    }

    /// A result is named for what made it, so a changed demo runs again.
    func testFingerprintFollowsTheFaultAndTheModel() {
        let base = ShowcaseDemo(id: "x", title: "", detail: "", sample: "s", sampleExtension: "jpg",
                                credit: "", fault: .noise(amount: 0.08), work: .model(id: "a"))
        let noisier = ShowcaseDemo(id: "x", title: "", detail: "", sample: "s", sampleExtension: "jpg",
                               credit: "", fault: .noise(amount: 0.2), work: .model(id: "a"))
        let otherModel = ShowcaseDemo(id: "x", title: "", detail: "", sample: "s", sampleExtension: "jpg",
                                      credit: "", fault: .noise(amount: 0.08), work: .model(id: "b"))
        XCTAssertEqual(base.fingerprint, base.fingerprint)
        XCTAssertNotEqual(base.fingerprint, noisier.fingerprint)
        XCTAssertNotEqual(base.fingerprint, otherModel.fingerprint)
    }

    /// The added damage has to be damage Ari's own detector finds, or the
    /// repair demo shows the scratches coming out the other side untouched.
    func testAddedDamageIsFoundByTheDetector() throws {
        let demo = try XCTUnwrap(ShowcaseDemo.all.first { $0.fault == .damage })
        let original = try XCTUnwrap(ShowcaseMedia.original(for: demo))
        let damaged = try XCTUnwrap(ShowcaseMedia.input(for: demo))
        let before = try XCTUnwrap(FrameBytes.rgba(from: original))
        let after = try XCTUnwrap(FrameBytes.rgba(from: damaged))
        let found = PhotoRestorer.damageMask(rgba: after, width: damaged.width, height: damaged.height,
                                             sensitivity: .normal)
        var changed = 0, caught = 0
        for index in 0..<(damaged.width * damaged.height) {
            let delta = (0..<3).map { abs(Int(before[index * 4 + $0]) - Int(after[index * 4 + $0])) }.max()!
            guard delta > 40 else { continue }
            changed += 1
            if found[index] > 127 { caught += 1 }
        }
        let flagged = found.filter { $0 > 127 }.count
        print("damage: changed \(changed), caught \(caught), flagged \(flagged) of \(found.count)")
        XCTAssertGreaterThan(changed, 0)
        // Crossings are carried by the weaker test now; what is left is the
        // odd fragment where a scratch runs over something as bright as it is.
        XCTAssertGreaterThan(Double(caught) / Double(changed), 0.93, "the detector misses the damage")
    }

    /// A one-pixel scratch must stay unbroken when the mask shrinks to the
    /// inpainter's size, or the model paints the missed pieces back in.
    func testAHairlineSurvivesTheMaskResize() {
        let width = 1000, height = 750
        var mask = [UInt8](repeating: 0, count: width * height)
        for x in 0..<width { mask[300 * width + x] = 255 }          // horizontal
        for y in 0..<height { mask[y * width + 511] = 255 }          // vertical
        let fit = CGRect(x: 0, y: 100, width: 800, height: 600)
        let small = PhotoRestorer.paddedMask(mask, width: width, height: height, fit: fit, side: 800)
        let row = 100 + 300 * 600 / 750
        XCTAssertEqual((0..<800).filter { small[row * 800 + $0] == 255 }.count, 800, "horizontal line broken")
        let column = 511 * 800 / 1000
        XCTAssertEqual((0..<600).filter { small[(100 + $0) * 800 + column] == 255 }.count, 600, "vertical line broken")
        XCTAssertEqual(small[50 * 800 + 10], 0, "the margin stays undamaged")
        XCTAssertEqual(small[(row - 1) * 800 + 10], 255, "grown by a pixel at this scale")
        XCTAssertEqual(small[99 * 800 + column], 0, "never into the margin")
    }

    private func meanBrightness(_ image: CGImage) -> Double {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var total = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            for c in 0..<3 { total += Double(bytes[i + c]) / 255 }
        }
        return total / Double(bytes.count / 4 * 3)
    }

    private func meanDifference(_ a: CGImage, _ b: CGImage) -> Double {
        // At full size: shrinking first would average grain and blur away.
        let width = a.width, height = a.height
        func pixels(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return bytes
        }
        let x = pixels(a), y = pixels(b)
        var total = 0.0
        for i in stride(from: 0, to: x.count, by: 4) {
            for c in 0..<3 { total += abs(Double(x[i + c]) - Double(y[i + c])) / 255 }
        }
        return total / Double(x.count / 4 * 3)
    }
}
