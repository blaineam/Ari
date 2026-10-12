//
//  PhotoEditorWritebackTests.swift
//  AriTests
//
//  PhotoEditingViewController (the Photos editing extension) is compiled into
//  this bundle so its write-back path can be tested: what comes back to Photos
//  must be opaque, upright, and carry the original's metadata. The view
//  controller itself is only touched through its lifecycle-free surface.
//

import XCTest
import Photos
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

final class PhotoEditorWritebackTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoWrite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func rgba(width: Int = 8, height: Int = 6, alpha: CGImageAlphaInfo = .premultipliedLast) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func properties(of url: URL) -> [CFString: Any] {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    }

    private func writeJPEG(_ image: CGImage, to url: URL, properties: [CFString: Any]) {
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    // MARK: opaque

    func testOpaqueRedeclaresRGBAAsAlphaSkipped() {
        let out = PhotoEditingViewController.opaque(rgba())
        XCTAssertEqual(out.alphaInfo, .noneSkipLast)
        XCTAssertEqual(out.width, 8)
        XCTAssertEqual(out.height, 6)
        XCTAssertEqual(out.bitsPerPixel, 32)
    }

    func testOpaqueAcceptsNonPremultipliedLastToo() {
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        XCTAssertEqual(PhotoEditingViewController.opaque(ctx.makeImage()!).alphaInfo, .noneSkipLast)
    }

    func testOpaqueLeavesUnexpectedLayoutsAlone() {
        let gray = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 4,
                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        XCTAssertEqual(PhotoEditingViewController.opaque(gray).bitsPerPixel, 8)

        let alphaFirst = rgba(alpha: .premultipliedFirst)
        XCTAssertEqual(PhotoEditingViewController.opaque(alphaFirst).alphaInfo, .premultipliedFirst,
                       "only the studio's own RGBA layout is re-declared; anything else passes through untouched")
    }

    // MARK: write

    func testWriteProducesADecodableJPEGAtTheRequestedSize() throws {
        let url = dir.appendingPathComponent("out.jpg")
        try PhotoEditingViewController.write(rgba(), as: .jpeg, to: url, matching: nil)
        let props = properties(of: url)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 8)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 6)
        XCTAssertEqual(props[kCGImagePropertyHasAlpha] as? Bool ?? false, false, "no alpha plane may go back to Photos")
    }

    func testWriteCarriesOriginalMetadataButResetsOrientation() throws {
        let original = dir.appendingPathComponent("orig.jpg")
        writeJPEG(rgba(width: 12, height: 9), to: original, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: 6, kCGImagePropertyTIFFMake: "TestCam"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test Lens 50mm"],
        ])
        XCTAssertEqual(properties(of: original)[kCGImagePropertyOrientation] as? Int, 6)

        let out = dir.appendingPathComponent("edited.jpg")
        try PhotoEditingViewController.write(rgba(width: 9, height: 12), as: .jpeg, to: out, matching: original)

        let props = properties(of: out)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 9, "pixel size comes from the edited frame, not the original")
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 12)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 1,
                       "pixels are already upright; the old tag would rotate a portrait twice")
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFOrientation] as? Int, 1)
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake] as? String, "TestCam", "camera make is part of the photograph")
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifLensModel] as? String, "Test Lens 50mm")
    }

    func testWriteToAnUnwritableDestinationThrows() {
        let bad = dir.appendingPathComponent("missing-dir/out.jpg")
        XCTAssertThrowsError(try PhotoEditingViewController.write(rgba(), as: .jpeg, to: bad, matching: nil))
    }

    func testWriteWithAnUnreadableOriginalStillSucceeds() throws {
        let url = dir.appendingPathComponent("out.png")
        try PhotoEditingViewController.write(rgba(), as: .png, to: url, matching: dir.appendingPathComponent("nope.jpg"))
        XCTAssertEqual(properties(of: url)[kCGImagePropertyPixelWidth] as? Int, 8)
    }

    // MARK: maxPixelSize

    func testMaxPixelSizeIsTheLongestSideOfTheOriginal() {
        let url = dir.appendingPathComponent("wide.jpg")
        writeJPEG(rgba(width: 20, height: 7), to: url, properties: [:])
        XCTAssertEqual(PhotoEditingViewController.maxPixelSize(of: url), 20)
        let tall = dir.appendingPathComponent("tall.jpg")
        writeJPEG(rgba(width: 5, height: 31), to: tall, properties: [:])
        XCTAssertEqual(PhotoEditingViewController.maxPixelSize(of: tall), 31)
    }

    func testMaxPixelSizeFallsBackFor8192WhenUnreadable() {
        XCTAssertEqual(PhotoEditingViewController.maxPixelSize(of: dir.appendingPathComponent("absent.jpg")), 8192)
    }

    // MARK: Controller surface

    func testOnlyAriAdjustmentsAreHandledForReedit() {
        let controller = PhotoEditingViewController()
        let ours = PHAdjustmentData(formatIdentifier: AriAdjustment.formatIdentifier, formatVersion: "1", data: Data())
        let theirs = PHAdjustmentData(formatIdentifier: "com.apple.photo", formatVersion: "1", data: Data())
        XCTAssertTrue(controller.canHandle(ours))
        XCTAssertFalse(controller.canHandle(theirs), "another app's adjustment arrives flattened; we cannot reverse it")
    }

    func testCancelConfirmationAppearsOnlyAfterAnEdit() {
        let controller = PhotoEditingViewController()
        XCTAssertFalse(controller.shouldShowCancelConfirmation)
        controller.cancelContentEditing()
        XCTAssertFalse(controller.shouldShowCancelConfirmation)
    }

    func testFinishingWithoutAnInputHandsPhotosNothing() {
        let controller = PhotoEditingViewController()
        let done = expectation(description: "completion")
        controller.finishContentEditing { output in
            XCTAssertNil(output)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testAdjustmentFormatIsStable() {
        XCTAssertEqual(AriAdjustment.formatIdentifier, "com.blaineam.Ari.photostudio")
        XCTAssertEqual(AriAdjustment.formatVersion, "1")
    }
}
