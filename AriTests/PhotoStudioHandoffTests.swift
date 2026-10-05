//
//  PhotoStudioHandoffTests.swift
//  AriTests
//
//  Receiving a picture from Luma Editor.
//
//  The contract is docs-photo-studio-handoff.md in Luma's repo, and Luma has
//  tests asserting it writes exactly what this reads. These are the other
//  end: that what Luma writes is understood, and that a handoff id — which
//  arrives from a URL any app on the device can open — cannot be used to
//  delete something it should not.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

final class PhotoStudioHandoffTests: XCTestCase {

    /// An unsigned test build has no App Group, so the shared container is a
    /// temp directory standing in for it (`PhotoStudioHandoff.containerOverride`).
    private var container: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoStudioHandoffTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        container = url
        PhotoStudioHandoff.containerOverride = url
    }

    override func tearDownWithError() throws {
        PhotoStudioHandoff.containerOverride = nil
        if let container { try? FileManager.default.removeItem(at: container) }
        try super.tearDownWithError()
    }

    private var directory: URL? {
        container?.appendingPathComponent("PhotoStudioHandoff", isDirectory: true)
    }

    /// Writes a pair the way Luma writes one.
    @discardableResult
    private func plant(id: String, manifest: String) throws -> URL {
        let directory = try XCTUnwrap(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let size = 24
        let context = try XCTUnwrap(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(context.makeImage())

        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        try (data as Data).write(to: directory.appendingPathComponent("\(id).heic"))
        try Data(manifest.utf8).write(to: directory.appendingPathComponent("\(id).json"))
        return directory
    }

    func testItReadsWhatLumaWrites() throws {
        let directory = try XCTUnwrap(directory, "no shared App Group on this target")
        let id = UUID().uuidString
        try plant(id: id, manifest: """
        {"sourceApp":"Luma Editor","assetIdentifier":"ABC/L0/001",\
        "intent":"removeObject","createdAt":"2026-09-15T21:00:00Z"}
        """)

        let delivery = try XCTUnwrap(PhotoStudioHandoff.claim(id))
        XCTAssertEqual(delivery.image.width, 24)
        XCTAssertEqual(delivery.manifest.sourceApp, "Luma Editor")
        XCTAssertEqual(delivery.manifest.assetIdentifier, "ABC/L0/001")
        XCTAssertEqual(delivery.manifest.intent, .removeObject)

        // Claimed means owned: a shared container is the user's disk, and
        // photographs left in one are not small.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("\(id).heic").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("\(id).json").path))
    }

    /// The bug that sent every save to the library: Luma wrote `createdAt`
    /// as a bare number and this side expected a string, which failed the
    /// whole manifest and lost the return URL with it. These are the bytes
    /// Luma's old encoder really produced.
    func testANumericDateDoesNotCostTheReturnURL() throws {
        _ = try XCTUnwrap(directory, "no shared App Group on this target")
        let id = UUID().uuidString
        try plant(id: id, manifest: """
        {"createdAt":811268019.565872,"sourceApp":"Luma Editor","intent":"removeObject",\
        "returnURL":"luma://photo-studio-return?handoff=\(id)"}
        """)
        let delivery = try XCTUnwrap(PhotoStudioHandoff.claim(id))
        XCTAssertEqual(delivery.manifest.returnURL, "luma://photo-studio-return?handoff=\(id)")
        XCTAssertEqual(delivery.manifest.intent, .removeObject)
        XCTAssertNotNil(delivery.manifest.createdAt)
    }

    /// The picture is what matters; a manifest that cannot be read should
    /// cost defaults, not the handover.
    func testAnUnreadableManifestStillDelivers() throws {
        _ = try XCTUnwrap(directory, "no shared App Group on this target")
        let id = UUID().uuidString
        try plant(id: id, manifest: "{ this is not json")

        let delivery = try XCTUnwrap(PhotoStudioHandoff.claim(id))
        XCTAssertEqual(delivery.image.width, 24)
        XCTAssertNil(delivery.manifest.intent)
    }

    /// The id comes from a URL any app can open, and claiming DELETES what it
    /// reads. Without the check a crafted id would remove a file elsewhere in
    /// the shared container — including the other app's.
    func testItRefusesAnIdentifierThatIsAPath() throws {
        let directory = try XCTUnwrap(directory, "no shared App Group on this target")
        let bystander = directory
            .deletingLastPathComponent()
            .appendingPathComponent("do-not-delete.txt")
        try Data("still here".utf8).write(to: bystander)
        defer { try? FileManager.default.removeItem(at: bystander) }

        XCTAssertNil(PhotoStudioHandoff.claim("../do-not-delete"))
        XCTAssertNil(PhotoStudioHandoff.claim("../../../../etc/passwd"))
        XCTAssertNil(PhotoStudioHandoff.claim(""))
        XCTAssertNil(PhotoStudioHandoff.claim(String(repeating: "a", count: 200)))

        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path),
                      "a refused id must not have deleted anything")
    }

    func testAMissingHandoffIsNilNotACrash() throws {
        _ = try XCTUnwrap(directory, "no shared App Group on this target")
        XCTAssertNil(PhotoStudioHandoff.claim(UUID().uuidString))
    }
}
