//
//  BotImageUprightTests.swift
//  AriTests
//
//  A portrait photo is stored as landscape pixels plus an EXIF "rotate 90"
//  tag; backends that ignore EXIF (image-to-image) would receive it sideways.
//  `jpegDataUpright` bakes the rotation into the pixels.
//

import XCTest
import UIKit
@testable import Ari

final class BotImageUprightTests: XCTestCase {

    /// 40 wide x 20 tall pixels, left half red and right half blue.
    private func landscapeCGImage() throws -> CGImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20),
                                               format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let image = renderer.image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            UIColor.blue.setFill(); context.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        }
        return try XCTUnwrap(image.cgImage)
    }

    private func pixelSize(of jpeg: Data) throws -> (width: Int, height: Int, orientation: UIImage.Orientation) {
        let image = try XCTUnwrap(UIImage(data: jpeg))
        let cg = try XCTUnwrap(image.cgImage)
        return (cg.width, cg.height, image.imageOrientation)
    }

    func testAnUprightImageIsEncodedAsIs() throws {
        let image = UIImage(cgImage: try landscapeCGImage(), scale: 1, orientation: .up)
        let size = try pixelSize(of: try XCTUnwrap(image.jpegDataUpright(compressionQuality: 0.9)))
        XCTAssertEqual(size.width, 40)
        XCTAssertEqual(size.height, 20)
    }

    func testARotatedImageComesOutWithTheRotationBakedIntoThePixels() throws {
        // Landscape pixels tagged "rotate 90°": it displays as 20 wide x 40 tall.
        let image = UIImage(cgImage: try landscapeCGImage(), scale: 1, orientation: .right)
        XCTAssertEqual(image.size, CGSize(width: 20, height: 40))

        let size = try pixelSize(of: try XCTUnwrap(image.jpegDataUpright(compressionQuality: 0.9)))

        XCTAssertEqual(size.width, 20, "pixels are now portrait")
        XCTAssertEqual(size.height, 40)
        XCTAssertEqual(size.orientation, .up, "and no EXIF rotation is left for a consumer to ignore")
    }

    func testPlainJPEGEncodingOfTheSameImageWouldHaveLeftItSideways() throws {
        let image = UIImage(cgImage: try landscapeCGImage(), scale: 1, orientation: .right)
        let plain = try pixelSize(of: try XCTUnwrap(image.jpegData(compressionQuality: 0.9)))
        // Documents why the helper exists: the bytes are still landscape and rely on the tag.
        XCTAssertEqual(plain.width, 40)
        XCTAssertEqual(plain.height, 20)
    }

    func testCompressionLimitsTheLongestSideToTwoThousandPixelsKeepingAspect() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let big = UIGraphicsImageRenderer(size: CGSize(width: 4096, height: 1024), format: format)
            .image { UIColor.green.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 4096, height: 1024)) }

        let compressed = try pixelSize(of: try XCTUnwrap(big.compressedForAPI()))

        XCTAssertEqual(compressed.width, 2048)
        XCTAssertEqual(compressed.height, 512)
    }

    func testPixelsNotPointsDecideTheLimitOnARetinaImage() throws {
        // 1024 x 512 points at 3x is 3072 x 1536 pixels: over the limit, so it shrinks to 2048 x 1024.
        let format = UIGraphicsImageRendererFormat(); format.scale = 3
        let retina = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 512), format: format)
            .image { UIColor.orange.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 1024, height: 512)) }
        XCTAssertEqual(retina.cgImage?.width, 3072)

        let compressed = try pixelSize(of: try XCTUnwrap(retina.compressedForAPI()))

        XCTAssertEqual(compressed.width, 2048)
        XCTAssertEqual(compressed.height, 1024)
    }

    func testASmallImageIsNeverUpscaled() throws {
        let small = UIImage(cgImage: try landscapeCGImage(), scale: 1, orientation: .up)   // 40 x 20 px
        let compressed = try pixelSize(of: try XCTUnwrap(small.compressedForAPI()))
        XCTAssertEqual(compressed.width, 40, "the 3x screen scale must not triple a small picture")
        XCTAssertEqual(compressed.height, 20)
    }
}
