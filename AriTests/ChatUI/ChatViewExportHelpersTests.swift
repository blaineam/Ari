//
//  ChatViewExportHelpersTests.swift
//  AriTests
//
//  Exporting a conversation inlines its pictures and clips into the HTML as
//  data: URIs. The type sniffing and the private-conversation decryption
//  behind that are checked here, on a ChatView that was never put on screen.
//

import XCTest
@testable import Ari

@MainActor
final class ChatViewExportHelpersTests: XCTestCase {

    private var dir: URL!
    private var view: ChatView!

    override func setUp() async throws {
        try await super.setUp()
        TestEncryptionKey.ensure()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ExportHelpers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        view = ChatView(Bot(nil, false, nil, false, forceCloudModel: true))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        view = nil
        try await super.tearDown()
    }

    private func file(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func header(_ prefix: [UInt8], total: Int = 16) -> [UInt8] {
        prefix + [UInt8](repeating: 0x20, count: max(0, total - prefix.count))
    }

    // MARK: Pictures

    func testPictureTypesAreSniffedFromTheirFirstBytes() async throws {
        let cases: [(String, [UInt8], String)] = [
            ("a.bin", header([0xFF, 0xD8, 0xFF]), "image/jpeg"),
            ("b.bin", header([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]), "image/png"),
            ("c.bin", header([0x47, 0x49, 0x46, 0x38]), "image/gif"),
            ("d.bin", header([0x52, 0x49, 0x46, 0x46]), "image/webp"),
        ]
        for (name, bytes, expected) in cases {
            let uri = await view.loadImageAsDataURI(url: try file(name, bytes), isPrivate: false)
            let found = try XCTUnwrap(uri, name)
            XCTAssertTrue(found.hasPrefix("data:\(expected);base64,"), "\(name): \(found.prefix(30))")
            XCTAssertEqual(Data(base64Encoded: String(found.dropFirst("data:\(expected);base64,".count))), Data(bytes), "the bytes are inlined unchanged")
        }
        // Unrecognised or too-short bytes are never embedded under an image type.
        for (name, bytes) in [("e.bin", header([0x00, 0x01, 0x02, 0x03])), ("tiny.bin", [0x01, 0x02])] {
            let uri = await view.loadImageAsDataURI(url: try file(name, bytes), isPrivate: false)
            XCTAssertNil(uri, "\(name): unknown bytes are left out of the export")
        }
    }

    func testAPrivatePictureIsDecryptedForTheExport() async throws {
        let plain = Data(header([0xFF, 0xD8, 0xFF]))
        let url = dir.appendingPathComponent("secret.jpg")
        try EncryptionManager.shared.encrypt(plain).write(to: url)
        let uri = await view.loadImageAsDataURI(url: url, isPrivate: true)
        XCTAssertEqual(uri, "data:image/jpeg;base64," + plain.base64EncodedString())

        let notSealed = try file("plain.jpg", header([0xFF, 0xD8, 0xFF]))
        let refused = await view.loadImageAsDataURI(url: notSealed, isPrivate: true)
        XCTAssertNil(refused, "a file that is not ciphertext is not exported as if it were")
    }

    func testAMissingPictureIsLeftOutOfTheExport() async {
        let uri = await view.loadImageAsDataURI(url: dir.appendingPathComponent("gone.png"), isPrivate: false)
        XCTAssertNil(uri)
    }

    // MARK: Clips

    func testClipTypesComeFromTheExtensionThenDefaultToMP4() async throws {
        let bytes = header([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70], total: 24)
        let cases: [(String, String)] = [
            ("a.mp4", "video/mp4"), ("b.M4V", "video/mp4"), ("c.mov", "video/quicktime"),
            ("d.webm", "video/webm"), ("e.bin", "video/mp4"),
        ]
        for (name, expected) in cases {
            let uri = await view.loadVideoAsDataURI(url: try file(name, bytes), isPrivate: false)
            XCTAssertTrue(try XCTUnwrap(uri, name).hasPrefix("data:\(expected);base64,"), name)
        }
        let unknown = await view.loadVideoAsDataURI(url: try file("f.dat", header([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08], total: 12)), isPrivate: false)
        XCTAssertTrue(try XCTUnwrap(unknown).hasPrefix("data:video/mp4;base64,"), "no ftyp box and no known extension still defaults to mp4")
        let short = await view.loadVideoAsDataURI(url: try file("g.dat", [0x01]), isPrivate: false)
        XCTAssertTrue(try XCTUnwrap(short).hasPrefix("data:video/mp4;base64,"))
    }

    func testAPrivateClipIsDecryptedAndAMissingOneIsLeftOut() async throws {
        let plain = Data(header([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70], total: 24))
        let url = dir.appendingPathComponent("secret.mp4")
        try EncryptionManager.shared.encrypt(plain).write(to: url)
        let uri = await view.loadVideoAsDataURI(url: url, isPrivate: true)
        XCTAssertEqual(uri, "data:video/mp4;base64," + plain.base64EncodedString())

        let missing = await view.loadVideoAsDataURI(url: dir.appendingPathComponent("gone.mp4"), isPrivate: false)
        XCTAssertNil(missing)
        let notSealed = try file("plain.mp4", Array(plain))
        let refused = await view.loadVideoAsDataURI(url: notSealed, isPrivate: true)
        XCTAssertNil(refused)
    }
}
