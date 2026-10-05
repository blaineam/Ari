//
//  ZipArchiveExtractTests.swift
//  AriTests
//
//  Photo Studio's on-demand models arrive as .zip archives and are unpacked by
//  Ari's own reader (ZipArchive.extract). These build real archives in memory
//  — stored and deflated entries, directories, a hostile "../" entry — and
//  check what lands on disk.
//

import XCTest
import Compression
@testable import Ari

final class ZipArchiveExtractTests: XCTestCase {

    private var out: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        out = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: out.deletingLastPathComponent().appendingPathComponent("escape.txt"))
        try? FileManager.default.removeItem(at: out)
        try super.tearDownWithError()
    }

    // MARK: A minimal zip writer (PKWARE APPNOTE layout, no data descriptors)

    private struct Entry { let name: String; let data: Data; let deflate: Bool; var method: UInt16? = nil }

    private func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    private func rawDeflate(_ data: Data) -> Data {
        var dst = Data(count: data.count + 1024)
        let n = dst.withUnsafeMutableBytes { d in
            data.withUnsafeBytes { s in
                compression_encode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, d.count,
                                          s.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return dst.prefix(n)
    }

    private func zip(_ entries: [Entry], comment: String = "") -> Data {
        var body = Data(), central = Data()
        for e in entries {
            let payload = e.deflate ? rawDeflate(e.data) : e.data
            let method: UInt16 = e.method ?? (e.deflate ? 8 : 0)
            let name = Data(e.name.utf8)
            let localOffset = UInt32(body.count)
            let compressed = UInt32(payload.count), plain = UInt32(e.data.count), nameLen = UInt16(name.count)

            // Local file header
            body.append(le32(0x0403_4b50)); body.append(le16(20)); body.append(le16(0)); body.append(le16(method))
            body.append(le16(0)); body.append(le16(0)); body.append(le32(0))
            body.append(le32(compressed)); body.append(le32(plain)); body.append(le16(nameLen)); body.append(le16(0))
            body.append(name); body.append(payload)

            // Central directory header
            central.append(le32(0x0201_4b50)); central.append(le16(20)); central.append(le16(20)); central.append(le16(0))
            central.append(le16(method)); central.append(le16(0)); central.append(le16(0)); central.append(le32(0))
            central.append(le32(compressed)); central.append(le32(plain)); central.append(le16(nameLen))
            central.append(le16(0)); central.append(le16(0)); central.append(le16(0)); central.append(le16(0))
            central.append(le32(0)); central.append(le32(localOffset)); central.append(name)
        }
        let commentData = Data(comment.utf8)
        let count = UInt16(entries.count)
        var eocd = Data()
        eocd.append(le32(0x0605_4b50)); eocd.append(le16(0)); eocd.append(le16(0)); eocd.append(le16(count))
        eocd.append(le16(count)); eocd.append(le32(UInt32(central.count))); eocd.append(le32(UInt32(body.count)))
        eocd.append(le16(UInt16(commentData.count))); eocd.append(commentData)
        var archive = body
        archive.append(central)
        archive.append(eocd)
        return archive
    }

    // MARK: Tests

    func testExtractsStoredAndDeflatedEntriesIntoNestedFolders() throws {
        let weights = Data((0..<50_000).map { UInt8($0 % 7) })   // compressible
        let archive = zip([
            Entry(name: "Model.mlpackage/", data: Data(), deflate: false),
            Entry(name: "Model.mlpackage/Manifest.json", data: Data(#"{"v":1}"#.utf8), deflate: false),
            Entry(name: "Model.mlpackage/Data/weights/weight.bin", data: weights, deflate: true),
        ], comment: "built by AriTests")

        try ZipArchive.extract(archive, to: out)

        let pkg = out.appendingPathComponent("Model.mlpackage")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: pkg.path, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertEqual(try Data(contentsOf: pkg.appendingPathComponent("Manifest.json")), Data(#"{"v":1}"#.utf8))
        XCTAssertEqual(try Data(contentsOf: pkg.appendingPathComponent("Data/weights/weight.bin")), weights,
                       "deflated payload must inflate byte-for-byte")
    }

    func testTraversalEntriesAreSkippedNotWritten() throws {
        let archive = zip([
            Entry(name: "../escape.txt", data: Data("pwned".utf8), deflate: false),
            Entry(name: "/abs.txt", data: Data("pwned".utf8), deflate: false),
            Entry(name: "ok.txt", data: Data("fine".utf8), deflate: false),
        ])
        try ZipArchive.extract(archive, to: out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.deletingLastPathComponent().appendingPathComponent("escape.txt").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), ["ok.txt"])
    }

    func testNonZipAndTruncatedDataAreRejected() {
        XCTAssertThrowsError(try ZipArchive.extract(Data("definitely not a zip".utf8), to: out))
        XCTAssertThrowsError(try ZipArchive.extract(Data(), to: out))
        let good = zip([Entry(name: "a.bin", data: Data(repeating: 1, count: 4096), deflate: false)])
        // Cut the payload short but keep a valid end record pointing past it.
        var truncated = good
        truncated.removeSubrange(40..<1040)
        XCTAssertThrowsError(try ZipArchive.extract(truncated, to: out))
    }

    func testUnsupportedCompressionIsAnError() {
        let archive = zip([Entry(name: "a.bin", data: Data([1, 2, 3]), deflate: false, method: 12)])   // bzip2
        XCTAssertThrowsError(try ZipArchive.extract(archive, to: out))
    }

    func testCorruptDeflateStreamIsAnError() {
        var entry = Entry(name: "w.bin", data: Data(repeating: 9, count: 2048), deflate: false)
        entry.method = 8   // claims deflate, carries raw bytes
        XCTAssertThrowsError(try ZipArchive.extract(zip([entry]), to: out))
    }
}
