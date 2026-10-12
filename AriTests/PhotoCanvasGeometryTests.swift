//
//  PhotoCanvasGeometryTests.swift
//  AriTests
//
//  The rectangle and mask arithmetic behind Photo Studio's model passes:
//  growing a selection to a square without leaving the picture, cutting the
//  mask down to a region, and shrinking a crop (and its mask) to the size a
//  model works at.
//

import XCTest
@testable import Ari

final class PhotoCanvasGeometryTests: XCTestCase {

    private func image(width: Int, height: Int) -> CGImage {
        FrameBytes.image(fromRGBA: [UInt8](repeating: 200, count: width * height * 4), width: width, height: height)!
    }

    // MARK: squared

    func testASelectionIsSquaredAroundItsCentre() {
        let square = PhotoCanvas.squared(CGRect(x: 40, y: 40, width: 20, height: 10), within: CGSize(width: 100, height: 100))
        XCTAssertEqual(square, CGRect(x: 40, y: 35, width: 20, height: 20))
    }

    func testASquareAgainstAnEdgeSlidesInwardsInsteadOfShrinking() {
        let size = CGSize(width: 100, height: 100)
        XCTAssertEqual(PhotoCanvas.squared(CGRect(x: 0, y: 0, width: 10, height: 30), within: size),
                       CGRect(x: 0, y: 0, width: 30, height: 30))
        XCTAssertEqual(PhotoCanvas.squared(CGRect(x: 80, y: 40, width: 20, height: 60), within: size),
                       CGRect(x: 40, y: 40, width: 60, height: 60))
        XCTAssertEqual(PhotoCanvas.squared(CGRect(x: 90, y: 90, width: 10, height: 10), within: size),
                       CGRect(x: 90, y: 90, width: 10, height: 10))
    }

    func testASquareNeverExceedsThePictureItself() {
        XCTAssertEqual(PhotoCanvas.squared(CGRect(x: 0, y: 0, width: 200, height: 50), within: CGSize(width: 100, height: 80)),
                       CGRect(x: 20, y: 0, width: 80, height: 80), "the most there is, against the far edge")
    }

    func testSquaringRoundsDownToWholePixels() {
        let square = PhotoCanvas.squared(CGRect(x: 10.7, y: 10.7, width: 20.5, height: 20.5), within: CGSize(width: 100, height: 100))
        XCTAssertEqual(square, CGRect(x: 10, y: 10, width: 20, height: 20))
    }

    // MARK: croppedMaskBytes

    func testTheMaskIsCutToTheRegion() {
        var mask = PhotoMask(width: 6, height: 4)
        mask.fill(rect: CGRect(x: 2, y: 1, width: 2, height: 2))
        let bytes = PhotoCanvas.croppedMaskBytes(mask, region: CGRect(x: 1, y: 1, width: 4, height: 2))
        XCTAssertEqual(bytes, [0, 255, 255, 0, 0, 255, 255, 0])
    }

    func testARegionHangingOffTheMaskReadsAsUnmarked() {
        var mask = PhotoMask(width: 6, height: 4)
        mask.fillAll()
        let bytes = PhotoCanvas.croppedMaskBytes(mask, region: CGRect(x: 4, y: 2, width: 4, height: 4))
        XCTAssertEqual(bytes.count, 16)
        let expected: [UInt8] = [255, 255, 0, 0,
                                 255, 255, 0, 0,
                                 0, 0, 0, 0,
                                 0, 0, 0, 0]
        XCTAssertEqual(bytes, expected)
        XCTAssertEqual(PhotoCanvas.croppedMaskBytes(mask, region: CGRect(x: -2, y: -1, width: 3, height: 2)),
                       [0, 0, 0, 0, 0, 255], "above and left of the picture is outside it")
    }

    // MARK: modelSized

    func testACropSmallerThanTheModelIsLeftAlone() {
        var mask = PhotoMask(width: 300, height: 200)
        mask.fill(rect: CGRect(x: 0, y: 0, width: 300, height: 200))
        let crop = image(width: 80, height: 40)
        let region = CGRect(x: 10, y: 10, width: 80, height: 40)
        for side in [100, 0, -5] {
            let (out, bytes) = PhotoCanvas.modelSized(crop, mask: mask, region: region, side: side)
            XCTAssertEqual(out.width, 80, "side \(side)")
            XCTAssertEqual(bytes.count, 80 * 40)
            XCTAssertTrue(bytes.allSatisfy { $0 == 255 })
        }
    }

    func testALargeCropAndItsMaskAreShrunkTogether() {
        var mask = PhotoMask(width: 300, height: 200)
        mask.fill(rect: CGRect(x: 50, y: 50, width: 100, height: 100))   // the left half of the region below
        let crop = image(width: 200, height: 100)
        let region = CGRect(x: 50, y: 50, width: 200, height: 100)
        let (out, bytes) = PhotoCanvas.modelSized(crop, mask: mask, region: region, side: 100)
        XCTAssertEqual(out.width, 100)
        XCTAssertEqual(out.height, 50)
        XCTAssertEqual(bytes.count, 100 * 50)
        for row in 0..<50 {
            XCTAssertEqual(bytes[row * 100], 255, "row \(row), left edge")
            XCTAssertEqual(bytes[row * 100 + 49], 255)
            XCTAssertEqual(bytes[row * 100 + 50], 0)
            XCTAssertEqual(bytes[row * 100 + 99], 0, "row \(row), right edge")
        }
    }

    func testAMaskSmallerThanItsRegionLeavesTheUncoveredPartUnmarked() {
        var mask = PhotoMask(width: 100, height: 100)
        mask.fillAll()
        let crop = image(width: 200, height: 200)
        let region = CGRect(x: 50, y: 50, width: 200, height: 200)   // reaches past the 100-pixel mask
        let (out, bytes) = PhotoCanvas.modelSized(crop, mask: mask, region: region, side: 100)
        XCTAssertEqual(out.width, 100)
        XCTAssertEqual(bytes[0], 255, "top-left is inside the mask")
        XCTAssertEqual(bytes[99], 0, "top-right is past the mask's edge")
        XCTAssertEqual(bytes[99 * 100], 0, "bottom-left is past the mask's bottom")
    }
}
