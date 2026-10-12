//
//  IntentDocumentTextEncodingTests.swift
//  AriTests
//
//  Text documents handed to Shortcuts come in whatever encoding the source app
//  used. UTF-8 first, UTF-16 only when the file says so with a byte-order mark,
//  Latin-1 for the rest — a BOM-less Latin-1 file of even length is also valid
//  "UTF-16", and decoding it as that turns "café" into two unrelated glyphs.
//

import XCTest
@testable import Ari

final class IntentDocumentTextEncodingTests: XCTestCase {

    func testUTF8IsReadAsIs() {
        XCTAssertEqual(IntentDocumentTextExtractor.extractText(filename: "a.txt", data: Data("héllo wörld".utf8)), "héllo wörld")
    }

    func testUTF16WithAByteOrderMarkIsReadAsUTF16() {
        let little = Data([0xFF, 0xFE]) + "wide text".data(using: .utf16LittleEndian)!
        let big = Data([0xFE, 0xFF]) + "wide text".data(using: .utf16BigEndian)!
        XCTAssertEqual(IntentDocumentTextExtractor.extractText(filename: "le.txt", data: little), "wide text")
        XCTAssertEqual(IntentDocumentTextExtractor.extractText(filename: "be.txt", data: big), "wide text")
    }

    func testAnEvenLengthLatin1FileIsNotMistakenForUTF16() {
        let cafe = Data([0x63, 0x61, 0x66, 0xE9])            // "café", not valid UTF-8
        XCTAssertEqual(IntentDocumentTextExtractor.extractText(filename: "menu.txt", data: cafe), "café")
    }

    func testAnOddLengthLatin1FileIsReadAsLatin1() {
        let data = Data([0x63, 0x61, 0x66, 0xE9, 0x73])      // "cafés"
        XCTAssertEqual(IntentDocumentTextExtractor.extractText(filename: "menu.txt", data: data), "cafés")
    }
}
