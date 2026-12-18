//
//  MediaDocumentToolsTests.swift
//  AriTests
//
//  On-device document / image tooling used by the Code Session's
//  document_* and image_* tools: OOXML (docx/xlsx/pptx) text extraction via
//  the in-house ZIP reader, minimal DOCX creation, PDF / RTF / plain text,
//  and ImageIO-based info / resize / convert / adjust. Fixtures are built in
//  the test so nothing depends on bundled binaries.
//

import XCTest
import UIKit
import Compression
@testable import Ari

enum MediaFixtures {
    /// A solid-colour PNG of the given pixel size.
    static func png(width: Int, height: Int, color: UIColor = .systemTeal) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.pngData { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// A ZIP (store method) containing the given entries, written with Ari's own ZipWriter.
    static func zip(_ entries: [String: String], to dest: URL) throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        for (path, content) in entries {
            let url = staging.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try ZipWriter.writeDirectory(staging, to: dest)
    }
}

final class MediaDocumentToolsTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MediaDocTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    // MARK: - view_image preparation

    func testViewablePNGKeepsASmallImageAtFullSize() throws {
        let src = dir.appendingPathComponent("small.png")
        try MediaFixtures.png(width: 40, height: 20).write(to: src)
        let result = try ImageToolkit.viewablePNG(at: src, maxDimension: 1536)
        XCTAssertEqual(result.width, 40)
        XCTAssertEqual(result.height, 20)
        XCTAssertNotNil(UIImage(data: result.data))
        XCTAssertEqual(UIImage(data: result.data)?.size.width, 40)
    }

    func testViewablePNGDownsamplesALargeImageButReportsItsRealSize() throws {
        let src = dir.appendingPathComponent("big.png")
        try MediaFixtures.png(width: 400, height: 200).write(to: src)
        let result = try ImageToolkit.viewablePNG(at: src, maxDimension: 100)
        // The model is told the real dimensions…
        XCTAssertEqual(result.width, 400)
        XCTAssertEqual(result.height, 200)
        // …but handed a picture capped at the longest edge.
        let decoded = try XCTUnwrap(UIImage(data: result.data)?.cgImage)
        XCTAssertLessThanOrEqual(max(decoded.width, decoded.height), 100)
        XCTAssertEqual(decoded.width, decoded.height * 2, "aspect ratio is preserved")
    }

    func testViewablePNGConvertsOtherFormatsToPNG() throws {
        let png = dir.appendingPathComponent("src.png")
        try MediaFixtures.png(width: 30, height: 30).write(to: png)
        let jpg = dir.appendingPathComponent("src.jpg")
        try ImageToolkit.convert(at: png, output: jpg)
        let result = try ImageToolkit.viewablePNG(at: jpg, maxDimension: 1536)
        XCTAssertEqual(result.sourceFormat, "public.jpeg")
        XCTAssertEqual(Array(result.data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "the model always gets a PNG")
    }

    func testViewablePNGRejectsANonImage() throws {
        let src = dir.appendingPathComponent("notes.txt")
        try "not an image".write(to: src, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ImageToolkit.viewablePNG(at: src, maxDimension: 1536))
    }

    // MARK: - Documents

    func testDocxRoundTripKeepsParagraphsAndEscapes() throws {
        let url = dir.appendingPathComponent("nested/out.docx")
        try DocumentToolkit.createDocument(at: url, format: "DOCX", content: "Title & \"quotes\"\n\n<tag> line\nLast")
        let text = try DocumentToolkit.extractText(from: url)
        XCTAssertEqual(text, "Title & \"quotes\"\n<tag> line\nLast")
        // The package carries the three parts Word needs.
        let data = try Data(contentsOf: url)
        for part in ["[Content_Types].xml", "_rels/.rels", "word/document.xml"] {
            XCTAssertNotNil(ZipReader.data(forPath: part, in: data), part)
        }
    }

    func testWordStyleDocxWithoutWhitespaceBetweenParagraphsSplitsLines() throws {
        // Word writes every <w:p> back to back with no newline in between.
        let xml = #"<?xml version="1.0"?><w:document xmlns:w="x"><w:body><w:p><w:r><w:t>First paragraph</w:t></w:r></w:p><w:p><w:r><w:t>Second</w:t></w:r><w:r><w:t xml:space="preserve"> half</w:t></w:r></w:p></w:body></w:document>"#
        let url = dir.appendingPathComponent("word.docx")
        try MediaFixtures.zip(["word/document.xml": xml], to: url)
        XCTAssertEqual(try DocumentToolkit.extractText(from: url), "First paragraph\nSecond half")
    }

    func testXlsxExtractsSharedStringsAndSheets() throws {
        let url = dir.appendingPathComponent("book.xlsx")
        try MediaFixtures.zip([
            "xl/sharedStrings.xml": #"<sst><si><t>Name</t></si><si><t>Total</t></si></sst>"#,
            "xl/worksheets/sheet1.xml": #"<worksheet><sheetData><row><c><v>0</v></c><c><v>1</v></c></row><row><c><v>42</v></c></row></sheetData></worksheet>"#,
            "xl/worksheets/sheet2.xml": "<worksheet><sheetData><row><c><v>7</v></c></row></sheetData></worksheet>",
        ], to: url)
        let text = try DocumentToolkit.extractText(from: url)
        XCTAssertTrue(text.hasPrefix("Name\nTotal"), text)
        XCTAssertTrue(text.contains("--- sheet1 ---\n0\t1\n42"), "cells are tab-separated, rows on their own line: \(text)")
        XCTAssertTrue(text.contains("--- sheet2 ---\n7"))

        let empty = dir.appendingPathComponent("empty.xlsx")
        try MediaFixtures.zip(["xl/workbook.xml": "<workbook/>"], to: empty)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: empty)) { error in
            XCTAssertEqual(error.localizedDescription, "No extractable text in XLSX")
        }
    }

    func testPptxExtractsSlidesInOrder() throws {
        let url = dir.appendingPathComponent("deck.pptx")
        try MediaFixtures.zip([
            "ppt/slides/slide1.xml": "<p:sld><a:p><a:r><a:t>Welcome</a:t></a:r></a:p><a:p><a:r><a:t>Agenda</a:t></a:r></a:p></p:sld>",
            "ppt/slides/slide2.xml": "<p:sld><a:p><a:r><a:t>Q&amp;A</a:t></a:r></a:p></p:sld>",
        ], to: url)
        XCTAssertEqual(try DocumentToolkit.extractText(from: url), "--- slide 1 ---\nWelcome\nAgenda\n\n--- slide 2 ---\nQ&A")

        let none = dir.appendingPathComponent("none.pptx")
        try MediaFixtures.zip(["ppt/presentation.xml": "<p/>"], to: none)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: none))
    }

    func testDeflatedZipEntriesAreInflated() throws {
        // Build a single-entry ZIP whose payload uses method 8 (raw DEFLATE),
        // like every real Office file.
        let xml = "<w:document><w:body><w:p><w:r><w:t>" + String(repeating: "compressible ", count: 50) + "</w:t></w:r></w:p></w:body></w:document>"
        let raw = Data(xml.utf8)
        var compressed = Data(count: raw.count + 64)
        let n = compressed.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, raw.count + 64,
                                          src.bindMemory(to: UInt8.self).baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        XCTAssertGreaterThan(n, 0)
        compressed = compressed.prefix(n)
        let name = Data("word/document.xml".utf8)
        var zip = Data()
        func u16(_ v: Int) { zip.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]) }
        func u32(_ v: Int) { zip.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]) }
        u32(0x04034b50); u16(20); u16(0); u16(8); u16(0); u16(0); u32(0)
        u32(compressed.count); u32(raw.count); u16(name.count); u16(0)
        zip.append(name); zip.append(compressed)

        XCTAssertEqual(ZipReader.data(forPath: "word/document.xml", in: zip), raw)
        XCTAssertNil(ZipReader.data(forPath: "missing.xml", in: zip))
        XCTAssertNil(ZipReader.data(forPath: "word/document.xml", in: Data("not a zip".utf8)))

        let url = dir.appendingPathComponent("deflated.docx")
        try zip.write(to: url)
        XCTAssertTrue(try DocumentToolkit.extractText(from: url).hasPrefix("compressible compressible"))
    }

    func testPlainTextFormatsTruncationAndErrors() throws {
        let md = dir.appendingPathComponent("notes.md")
        try DocumentToolkit.createDocument(at: md, format: "md", content: "  # Notes\nbody  \n")
        XCTAssertEqual(try DocumentToolkit.extractText(from: md), "# Notes\nbody")
        XCTAssertEqual(try DocumentToolkit.extractText(from: md, maxChars: 4), "# No\n\n[truncated at 4 chars]")

        let custom = dir.appendingPathComponent("data.custom")
        try "free text".write(to: custom, atomically: true, encoding: .utf8)
        XCTAssertEqual(try DocumentToolkit.extractText(from: custom), "free text")

        let binary = dir.appendingPathComponent("blob.bin")
        try Data([0xFF, 0xFE, 0xFD]).write(to: binary)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: binary)) { error in
            XCTAssertEqual(error.localizedDescription, "Unsupported format: bin")
        }
        let blank = dir.appendingPathComponent("blank.txt")
        try "   \n".write(to: blank, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: blank)) { error in
            XCTAssertEqual(error.localizedDescription, "Document produced no text")
        }
        XCTAssertThrowsError(try DocumentToolkit.createDocument(at: dir.appendingPathComponent("x.pdf"), format: "pdf", content: "x")) { error in
            XCTAssertEqual(error.localizedDescription, "Unsupported format: pdf")
        }
        let notZip = dir.appendingPathComponent("broken.docx")
        try "nope".write(to: notZip, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: notZip)) { error in
            XCTAssertEqual(error.localizedDescription, "ZIP entry not found: word/document.xml")
        }
    }

    func testPDFAndRTFExtraction() throws {
        let pdf = dir.appendingPathComponent("doc.pdf")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        try renderer.writePDF(to: pdf) { ctx in
            for text in ["Page one text", "Page two text"] {
                ctx.beginPage()
                (text as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
            }
        }
        let text = try DocumentToolkit.extractText(from: pdf)
        XCTAssertTrue(text.contains("Page one text"), text)
        XCTAssertTrue(text.contains("Page two text"), text)

        let badPDF = dir.appendingPathComponent("bad.pdf")
        try "not a pdf".write(to: badPDF, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DocumentToolkit.extractText(from: badPDF)) { error in
            XCTAssertEqual(error.localizedDescription, "Could not open PDF")
        }

        let rtf = dir.appendingPathComponent("doc.rtf")
        try #"{\rtf1\ansi{\fonttbl\f0\fswiss Helvetica;}\f0\pard Hello {\b bold} world\par}"#.write(to: rtf, atomically: true, encoding: .utf8)
        XCTAssertEqual(try DocumentToolkit.extractText(from: rtf), "Hello bold world")
    }

    // MARK: - Images

    func testImageInfoResizeConvertAndAdjust() throws {
        let src = dir.appendingPathComponent("src.png")
        try MediaFixtures.png(width: 64, height: 32).write(to: src)
        let info = try ImageToolkit.info(at: src)
        XCTAssertTrue(info.hasPrefix("path: src.png\nformat: public.png\nsize: 64×32\nbytes: "), info)

        let both = dir.appendingPathComponent("out/both.png")
        try ImageToolkit.resize(at: src, width: 10, height: 10, output: both)
        XCTAssertTrue(try ImageToolkit.info(at: both).contains("size: 10×10"))

        let byHeight = dir.appendingPathComponent("h.jpeg")
        try ImageToolkit.resize(at: src, width: nil, height: 8, output: byHeight)
        let hInfo = try ImageToolkit.info(at: byHeight)
        XCTAssertTrue(hInfo.contains("size: 16×8"), hInfo)
        XCTAssertTrue(hInfo.contains("public.jpeg"))

        XCTAssertThrowsError(try ImageToolkit.resize(at: src, width: nil, height: nil, output: both)) { error in
            XCTAssertEqual(error.localizedDescription, "Provide width and/or height")
        }

        for (ext, uti) in [("gif", "com.compuserve.gif"), ("tiff", "public.png")] {
            let out = dir.appendingPathComponent("c.\(ext)")
            try ImageToolkit.convert(at: src, output: out)
            XCTAssertTrue(try ImageToolkit.info(at: out).contains("format: \(uti)"), ext)
        }

        let adjusted = dir.appendingPathComponent("adj.png")
        try ImageToolkit.adjust(at: src, brightness: 0.3, contrast: -0.2, output: adjusted)
        XCTAssertTrue(try ImageToolkit.info(at: adjusted).contains("size: 64×32"))
        XCTAssertNotEqual(try Data(contentsOf: adjusted), try Data(contentsOf: src))

        let notImage = dir.appendingPathComponent("text.png")
        try "hello".write(to: notImage, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ImageToolkit.resize(at: notImage, width: 1, height: 1, output: both)) { error in
            XCTAssertEqual(error.localizedDescription, "Image reports no dimensions")
        }
        XCTAssertThrowsError(try ImageToolkit.convert(at: notImage, output: both))
        XCTAssertThrowsError(try ImageToolkit.adjust(at: notImage, brightness: 0, contrast: 0, output: both))
    }
}
