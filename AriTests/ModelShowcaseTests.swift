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
