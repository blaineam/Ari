//
//  ColorizerModelRecordTests.swift
//  AriTests
//
//  The DDColor copy on a device is the one thing about Colorize the
//  simulator never shares: an iPhone keeps the folder it compiled in 7.0.1,
//  a simulator test fetches a fresh one. Copies now carry an install record,
//  and one without the current record is fetched, checked against the
//  published hash, and compiled again. Also the log line's picture format.
//

import XCTest
import CoreGraphics
@testable import Ari

@MainActor
final class ColorizerModelRecordTests: XCTestCase {

    func testTheColourizerIsPinnedToThePublishedArchive() {
        let colorizer = MediaModelCatalog.colorizer
        XCTAssertGreaterThanOrEqual(colorizer.revision, 1, "copies from before install records must be refetched")
        XCTAssertEqual(colorizer.sha256, "bfecea37d66005f602efe13978360b8e4707923234c3d1d00beeb4e36cb1b02c")
        // Nothing else is refetched.
        for model in MediaModelCatalog.all where model.id != colorizer.id {
            XCTAssertEqual(model.revision, 0, "\(model.id) would be downloaded again for no reason")
        }
    }

    func testACopyWithoutACurrentRecordIsNotInstalled() throws {
        let store = MediaModelStore.shared
        let model = MediaModel(
            id: "test-record-\(UUID().uuidString.prefix(8))", displayName: "Test", purpose: "Test",
            source: .zip(URL(string: "https://example.invalid/model.zip")!, bytes: 1),
            sourcePage: URL(string: "https://example.invalid")!, licence: "none",
            role: .colorize, sha256: nil, revision: 2
        )
        let compiled = store.compiledURL(for: model)
        let record = store.recordURL(for: model)
        defer {
            try? FileManager.default.removeItem(at: compiled)
            try? FileManager.default.removeItem(at: record)
        }
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        XCTAssertFalse(store.isInstalled(model), "a copy with no record was taken as installed")

        try write(revision: 1, to: record)
        XCTAssertFalse(store.isInstalled(model), "a copy from an older revision was taken as installed")

        try write(revision: 2, to: record)
        XCTAssertTrue(store.isInstalled(model))
        let read = try XCTUnwrap(MediaModelStore.installRecord(forCompiled: compiled))
        XCTAssertEqual(read.revision, 2)
        XCTAssertTrue(ModelFingerprint.describe(compiled).contains("record r2"))

        // A model with no revision needs no record.
        var plain = model
        plain.revision = 0
        try? FileManager.default.removeItem(at: record)
        XCTAssertTrue(store.isInstalled(plain))
    }

    func testTheArchiveHashIsSHA256() {
        XCTAssertEqual(MediaModelStore.sha256Hex(Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testTheLogNamesThePicturesFormat() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 3, bitsPerComponent: 16, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        ))
        let text = Colorizer.formatDescription(of: try XCTUnwrap(context.makeImage()))
        XCTAssertTrue(text.contains("4x3"), text)
        XCTAssertTrue(text.contains("bpc=16"), text)
        XCTAssertTrue(text.contains("bpp=64"), text)
        XCTAssertTrue(text.contains("DisplayP3"), text)
        XCTAssertTrue(text.contains("alpha=premultipliedLast"), text)
        XCTAssertTrue(text.contains("byteOrder=16Little"), text)
    }

    private func write(revision: Int, to url: URL) throws {
        let record = MediaModelStore.InstallRecord(
            revision: revision, archiveSHA256: "abc", compiledOn: "test", installedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: url)
    }
}
