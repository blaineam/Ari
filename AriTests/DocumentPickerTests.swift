//
//  DocumentPickerTests.swift
//  AriTests
//
//  Attaching a text file to a prompt must hand the model the text that is in
//  the file. The picker used to try UTF-16 blind before Latin-1; any even-length
//  byte string is also "valid" UTF-16, so a Latin-1 "café au lait" arrived as
//  unrelated glyphs. UTF-16 is now only used when the file says it is UTF-16.
//

import XCTest
import SwiftUI
import UIKit
import UniformTypeIdentifiers
@testable import Ari

@MainActor
final class DocumentPickerTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("docpicker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func write(_ bytes: [UInt8], as name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testUTF8TextIsReadVerbatim() throws {
        let url = try write(Array("naïve ☕ text\nline two".utf8), as: "a.txt")
        XCTAssertEqual(DocumentPicker.readText(from: url), "naïve ☕ text\nline two")
    }

    func testLatin1TextIsNotMistakenForUTF16() throws {
        // "café au lait" in Latin-1: 12 bytes, so also well-formed UTF-16.
        let latin1: [UInt8] = [0x63, 0x61, 0x66, 0xE9, 0x20, 0x61, 0x75, 0x20, 0x6C, 0x61, 0x69, 0x74]
        XCTAssertEqual(DocumentPicker.readText(from: try write(latin1, as: "even.txt")), "café au lait")
        let odd = latin1 + [0x21]
        XCTAssertEqual(DocumentPicker.readText(from: try write(odd, as: "odd.txt")), "café au lait!",
                       "an odd-length Latin-1 file keeps its last byte")
    }

    func testUTF16WithByteOrderMarkIsDecoded() throws {
        let le = [UInt8]([0xFF, 0xFE]) + Array("hi ☕".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        XCTAssertEqual(DocumentPicker.readText(from: try write(le, as: "le.txt")), "hi ☕")
        let be = [UInt8]([0xFE, 0xFF]) + Array("hi ☕".utf16).flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        XCTAssertEqual(DocumentPicker.readText(from: try write(be, as: "be.txt")), "hi ☕")
    }

    func testMissingFileReportsAReadableError() {
        XCTAssertEqual(DocumentPicker.readText(from: dir.appendingPathComponent("nope.txt")),
                       "Error: Could not read file content")
    }

    func testEmptyFileIsEmptyText() throws {
        XCTAssertEqual(DocumentPicker.readText(from: try write([], as: "empty.txt")), "")
    }

    func testCoordinatorPublishesNamesAndContentsInPickOrder() throws {
        var urls: [URL] = []
        var contents: [(name: String, content: String)] = []
        let picker = DocumentPicker(documentURLs: Binding(get: { urls }, set: { urls = $0 }),
                                    documentContents: Binding(get: { contents }, set: { contents = $0 }))
        let coordinator = picker.makeCoordinator()
        let first = try write(Array("one".utf8), as: "first.txt")
        let second = try write([0x63, 0x61, 0x66, 0xE9], as: "second.txt")
        coordinator.documentPicker(UIDocumentPickerViewController(forOpeningContentTypes: [.text]),
                                   didPickDocumentsAt: [first, second])
        XCTAssertEqual(urls, [first, second])
        XCTAssertEqual(contents.map(\.name), ["first.txt", "second.txt"])
        XCTAssertEqual(contents.map(\.content), ["one", "café"])

        // A second pick replaces the first rather than appending to it.
        coordinator.documentPicker(UIDocumentPickerViewController(forOpeningContentTypes: [.text]),
                                   didPickDocumentsAt: [first])
        XCTAssertEqual(contents.map(\.name), ["first.txt"])
        coordinator.documentPickerWasCancelled(UIDocumentPickerViewController(forOpeningContentTypes: [.text]))
    }

    func testExportFolderPickerReportsTheFirstFolderAndCloses() {
        var presented = true
        var chosen: [URL] = []
        let picker = ExportFolderPicker(isPresented: Binding(get: { presented }, set: { presented = $0 }),
                                        onFolderSelected: { chosen.append($0) })
        let coordinator = picker.makeCoordinator()
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        coordinator.documentPicker(controller, didPickDocumentsAt: [])
        XCTAssertTrue(chosen.isEmpty, "nothing picked, nothing reported")
        XCTAssertTrue(presented)
        coordinator.documentPicker(controller, didPickDocumentsAt: [dir, dir.appendingPathComponent("x")])
        XCTAssertEqual(chosen, [dir])
        XCTAssertFalse(presented)
        presented = true
        coordinator.documentPickerWasCancelled(controller)
        XCTAssertFalse(presented)
    }
}
