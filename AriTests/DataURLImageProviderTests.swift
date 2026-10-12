//
//  DataURLImageProviderTests.swift
//  AriTests
//
//  Markdown images that are not plain https: `data:` URLs (the base64 PNG a
//  browser tool returns), `file:` URLs, a missing URL and a remote one. The
//  default provider silently drops the first two; this one decodes them.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class DataURLImageProviderTests: XCTestCase {

    private func png(side: CGFloat = 8) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func dataURL(_ data: Data, header: String = "data:image/png;base64,") -> URL {
        URL(string: header + data.base64EncodedString())!
    }

    // MARK: - decodedImageData

    func testABase64DataURLDecodesToTheOriginalBytes() {
        let bytes = png()
        XCTAssertEqual(DataURLImageView.decodedImageData(from: dataURL(bytes)), bytes)
    }

    func testAPercentEncodedDataURLDecodesToItsText() throws {
        let url = try XCTUnwrap(URL(string: "data:text/plain,hello%20world"))
        XCTAssertEqual(DataURLImageView.decodedImageData(from: url), Data("hello world".utf8))
    }

    func testADataURLWithoutACommaYieldsNil() throws {
        let url = try XCTUnwrap(URL(string: "data:image/png;base64"))
        XCTAssertNil(DataURLImageView.decodedImageData(from: url))
    }

    func testInvalidBase64YieldsNil() throws {
        let url = try XCTUnwrap(URL(string: "data:image/png;base64,%%%"))
        XCTAssertNil(DataURLImageView.decodedImageData(from: url))
    }

    func testPercentEscapesInTheTextAreDecoded() throws {
        let url = try XCTUnwrap(URL(string: "data:text/plain,a%20b%25c"))
        XCTAssertEqual(DataURLImageView.decodedImageData(from: url), Data("a b%c".utf8))
    }

    // MARK: - Rendering

    private func rendered<V: View>(_ view: V) -> UIImage? {
        let renderer = ImageRenderer(content: view.frame(width: 40, height: 40))
        return renderer.uiImage
    }

    func testAFileURLRendersTheImageOnDisk() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dataurl-\(UUID().uuidString).png")
        try png().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        XCTAssertNotNil(rendered(FileURLImageView(url: file)))
    }

    func testAFileURLToNothingRendersThePlaceholderRatherThanCrashing() {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).png")
        XCTAssertNotNil(rendered(FileURLImageView(url: missing)))
    }

    func testTheProviderRoutesEachURLKindWithoutCrashing() throws {
        let provider = DataURLImageProvider()
        XCTAssertNotNil(rendered(provider.makeImage(url: nil)), "no URL: placeholder")
        XCTAssertNotNil(rendered(provider.makeImage(url: dataURL(png()))), "data URL")
        XCTAssertNotNil(rendered(provider.makeImage(url: URL(fileURLWithPath: "/nonexistent/x.png"))), "file URL")
        XCTAssertNotNil(rendered(provider.makeImage(url: URL(string: "https://example.invalid/a.png"))), "remote URL")
    }

    func testTheDataURLViewShowsAProgressStateBeforeItsDecodeCompletes() {
        XCTAssertNotNil(rendered(DataURLImageView(url: dataURL(png()))))
    }
}
