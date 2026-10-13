//
//  ChatMediaItemEdgeTests.swift
//  AriTests
//
//  The gallery item's less-travelled paths: animated pictures report how long
//  they run (private ones decrypted in memory first), a picture that is not
//  on disk or will not decrypt loads nothing, and a sensitive-shield key and
//  plaintext follow the same file the bubble shows.
//

import XCTest
import ImageIO
import UIKit
import UniformTypeIdentifiers
@testable import Ari

@MainActor
final class ChatMediaItemEdgeTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatMediaEdge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
    }

    override func tearDown() async throws {
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func frame(_ color: UIColor) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { ctx in
            color.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.cgImage!
    }

    /// A GIF of `frames` frames, each shown for `delay` seconds.
    private func gif(frames: Int, delay: Double) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFLoopCount as String: 0],
        ] as CFDictionary)
        let colors: [UIColor] = [.red, .green, .blue, .yellow]
        for index in 0..<frames {
            CGImageDestinationAddImage(destination, frame(colors[index % colors.count]), [
                kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFDelayTime as String: delay],
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func png() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).pngData { ctx in
            UIColor.cyan.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    private func place(_ data: Data, for item: AriMessageMediaItem) throws {
        let url = try XCTUnwrap(URL(string: item.sensitiveShieldKey))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func testAnAnimatedPictureReportsItsRunningTime() async throws {
        let item = AriMessageMediaItem(filename: "anim-\(UUID()).gif", isPrivate: false, isAnimated: true)
        try place(gif(frames: 3, delay: 0.5), for: item)
        let duration = await item.getAnimatedImageDuration()
        XCTAssertEqual(try XCTUnwrap(duration), 1.5, accuracy: 0.05)
    }

    func testAPrivateAnimatedPictureIsDecryptedBeforeItsDurationIsRead() async throws {
        let item = AriMessageMediaItem(filename: "anim-\(UUID()).gif", isPrivate: true, isAnimated: true)
        try place(EncryptionManager.shared.encrypt(gif(frames: 2, delay: 1.0)), for: item)
        let duration = await item.getAnimatedImageDuration()
        XCTAssertEqual(try XCTUnwrap(duration), 2.0, accuracy: 0.05)

        let broken = AriMessageMediaItem(filename: "anim-\(UUID()).gif", isPrivate: true, isAnimated: true)
        try place(gif(frames: 2, delay: 1.0), for: broken)   // plaintext where ciphertext is expected
        let none = await broken.getAnimatedImageDuration()
        XCTAssertNil(none, "a file that will not decrypt reports no duration")
    }

    func testAStillPictureHasNoAnimationDuration() async throws {
        let item = AriMessageMediaItem(filename: "still-\(UUID()).png", isPrivate: false)
        try place(png(), for: item)
        let none = await item.getAnimatedImageDuration()
        XCTAssertNil(none)
    }

    func testAPictureThatIsNotOnDiskLoadsNothing() async {
        let item = AriMessageMediaItem(filename: "gone-\(UUID()).png", isPrivate: false)
        let image = await item.loadImage()
        XCTAssertNil(image, "the iCloud fetch fails for a file that was never there")
        let url = await item.loadImageURL()
        XCTAssertNil(url)
        let share = await item.getShareableItem()
        XCTAssertNil(share)
        let bytes = await item.sensitivePlaintextData()
        XCTAssertNil(bytes)
    }

    func testACorruptPictureLoadsNothing() async throws {
        let pub = AriMessageMediaItem(filename: "bad-\(UUID()).png", isPrivate: false)
        try place(Data("not an image".utf8), for: pub)
        let publicImage = await pub.loadImage()
        XCTAssertNil(publicImage)

        let priv = AriMessageMediaItem(filename: "bad-\(UUID()).png", isPrivate: true)
        try place(Data("not ciphertext".utf8), for: priv)
        let privateImage = await priv.loadImage()
        XCTAssertNil(privateImage)

        let sealedJunk = AriMessageMediaItem(filename: "bad-\(UUID()).png", isPrivate: true)
        try place(EncryptionManager.shared.encrypt(Data("decrypts to junk".utf8)), for: sealedJunk)
        let junkImage = await sealedJunk.loadImage()
        XCTAssertNil(junkImage, "ciphertext that opens to something that is not a picture")
    }

    func testAPrivatePictureLoadsAndItsShieldKeyIsTheFileItReadsFrom() async throws {
        let original = png()
        let item = AriMessageMediaItem(filename: "ok-\(UUID()).png", isPrivate: true)
        try place(EncryptionManager.shared.encrypt(original), for: item)
        let image = await item.loadImage()
        XCTAssertNotNil(image)
        XCTAssertTrue(item.sensitiveShieldKey.contains("PrivateGeneratedImages"), item.sensitiveShieldKey)
        let plaintext = await item.sensitivePlaintextData()
        XCTAssertEqual(plaintext, original)

        let user = AriMessageMediaItem(filename: "u-\(UUID()).png", isPrivate: false, isUserImage: true)
        XCTAssertTrue(user.sensitiveShieldKey.contains("/UserImages/"), user.sensitiveShieldKey)
    }
}
