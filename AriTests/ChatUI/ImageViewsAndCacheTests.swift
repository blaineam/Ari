//
//  ImageViewsAndCacheTests.swift
//  AriTests
//
//  The picture plumbing around the composer and the bubbles: the pickers'
//  coordinators, the data:/file: URL decoder behind inline markdown images,
//  and the gallery's item cache.
//

import XCTest
import SwiftUI
import UIKit
import PhotosUI
import QuickLook
import MediaStream
@testable import Ari

@MainActor
final class ImageViewsAndCacheTests: XCTestCase {

    private func pngData(side: CGFloat = 16) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    // MARK: data: URL decoding

    func testBase64DataURLDecodesToTheOriginalBytes() throws {
        let bytes = pngData()
        let url = try XCTUnwrap(URL(string: "data:image/png;base64," + bytes.base64EncodedString()))
        XCTAssertEqual(DataURLImageView.decodedImageData(from: url), bytes)
    }

    func testPercentEncodedDataURLFallsBackToUTF8Bytes() throws {
        let url = try XCTUnwrap(URL(string: "data:text/plain,hello%20world"))
        XCTAssertEqual(DataURLImageView.decodedImageData(from: url), Data("hello world".utf8))
    }

    func testMalformedDataURLsDecodeToNil() throws {
        XCTAssertNil(DataURLImageView.decodedImageData(from: try XCTUnwrap(URL(string: "data:image/png;base64"))),
                     "no comma, no payload")
        let junk = DataURLImageView.decodedImageData(from: try XCTUnwrap(URL(string: "data:image/png;base64,@@@@!")))
        XCTAssertTrue(junk?.isEmpty ?? true, "a payload with no base64 characters yields no image bytes")
    }

    // MARK: hosted image views

    func testAFileURLImageRendersAndAMissingOneShowsTheQuestionMark() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString).png")
        try pngData(side: 40).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let present = try XCTUnwrap(ChatUIHost(FileURLImageView(url: file)))
        await present.settle()
        XCTAssertGreaterThan(present.fittingSize().height, 10)

        let missing = try XCTUnwrap(ChatUIHost(FileURLImageView(url: file.deletingLastPathComponent().appendingPathComponent("nope-\(UUID()).png"))))
        await missing.settle()
        XCTAssertGreaterThan(missing.fittingSize().height, 5, "the placeholder glyph still takes room")
    }

    func testADataURLImageDecodesOffTheMainPathThenRenders() async throws {
        let url = try XCTUnwrap(URL(string: "data:image/png;base64," + pngData(side: 48).base64EncodedString()))
        let host = try XCTUnwrap(ChatUIHost(DataURLImageView(url: url)))
        await host.settle(turns: 40)
        XCTAssertGreaterThan(host.fittingSize().height, 10)
    }

    func testABrokenDataURLShowsTheFailureGlyph() async throws {
        let url = try XCTUnwrap(URL(string: "data:image/png;base64,AAAA"))
        let host = try XCTUnwrap(ChatUIHost(DataURLImageView(url: url)))
        await host.settle(turns: 40)
        XCTAssertGreaterThan(host.fittingSize().height, 5)
    }

    func testTheProviderRoutesEachSchemeToAView() async throws {
        let provider = DataURLImageProvider()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString).png")
        try pngData().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let urls: [URL?] = [
            nil,
            URL(string: "data:image/png;base64," + pngData().base64EncodedString()),
            file,
            URL(string: "https://example.invalid/pic.png"),
        ]
        for url in urls {
            let host = try XCTUnwrap(ChatUIHost(provider.makeImage(url: url)))
            await host.settle()
            XCTAssertGreaterThan(host.fittingSize().height, 5, "\(String(describing: url))")
        }
    }

    // MARK: MediaItemsCache

    func testTheCacheReturnsItemsOnlyForTheSameConversationAndFingerprint() {
        let cache = MediaItemsCache.shared
        cache.invalidate()
        defer { cache.invalidate() }
        let conversation = UUID()
        let items: [any MediaItem] = [AriMessageMediaItem(filename: "a.png", isPrivate: false)]

        XCTAssertNil(cache.items(for: conversation, fingerprint: "f1"))
        cache.store(items, for: conversation, fingerprint: "f1")
        XCTAssertEqual(cache.items(for: conversation, fingerprint: "f1")?.count, 1)
        XCTAssertNil(cache.items(for: conversation, fingerprint: "f2"), "the media changed")
        XCTAssertNil(cache.items(for: UUID(), fingerprint: "f1"), "another conversation")

        cache.invalidate()
        XCTAssertNil(cache.items(for: conversation, fingerprint: "f1"), "a reveal invalidates the gallery's items")
    }

    func testStoringReplacesThePreviousEntry() {
        let cache = MediaItemsCache.shared
        cache.invalidate()
        defer { cache.invalidate() }
        let a = UUID(), b = UUID()
        cache.store([], for: a, fingerprint: "x")
        cache.store([AriMessageMediaItem(filename: "b.png", isPrivate: false),
                     AriMessageMediaItem(filename: "c.png", isPrivate: false)], for: b, fingerprint: "y")
        XCTAssertNil(cache.items(for: a, fingerprint: "x"))
        XCTAssertEqual(cache.items(for: b, fingerprint: "y")?.count, 2)
    }

    // MARK: Pickers

    private final class Box<T> { var value: T; init(_ v: T) { value = v } }

    func testThePhotoPickerCoordinatorDownsamplesToAThumbnail() throws {
        let images = Box<[UIImage]>([])
        let source = Box<ImageSourceType?>(.photoLibrary)
        let picker = PhotoPicker(selectedImages: Binding(get: { images.value }, set: { images.value = $0 }),
                                 sourceType: Binding(get: { source.value }, set: { source.value = $0 }))
        let coordinator = picker.makeCoordinator()
        let cg = try XCTUnwrap(coordinator.createCGImageFromData(pngData(side: 32)))
        XCTAssertEqual(cg.width, 32)
        XCTAssertNil(coordinator.createCGImageFromData(Data("not an image".utf8)))
    }

    func testThePhotoPickerAppliesAnEmptySelectionAndKeepsWhatWasAlreadyPicked() async throws {
        let existing = UIImage(data: pngData())!
        let images = Box<[UIImage]>([existing])
        let writes = Box(0)
        let source = Box<ImageSourceType?>(.photoLibrary)
        let picker = PhotoPicker(selectedImages: Binding(get: { images.value }, set: { images.value = $0; writes.value += 1 }),
                                 sourceType: Binding(get: { source.value }, set: { source.value = $0 }))
        let coordinator = picker.makeCoordinator()
        coordinator.picker(PHPickerViewController(configuration: PHPickerConfiguration()), didFinishPicking: [])
        // The group's notify block runs on the main queue once every result is processed.
        let applied = await spinUntil { writes.value > 0 }
        XCTAssertTrue(applied, "the selection is applied after processing")
        XCTAssertEqual(images.value.count, 1, "an empty pick must not drop the images already chosen")
    }

    func testTheCameraCoordinatorAddsAJPEGAndStopsAtThirty() {
        let images = Box<[UIImage]>([])
        let presented = Box(true)
        let wrapper = CameraPickerWrapper(selectedImages: Binding(get: { images.value }, set: { images.value = $0 }),
                                          isPresented: Binding(get: { presented.value }, set: { presented.value = $0 }))
        let coordinator = wrapper.makeCoordinator()
        let shot = UIImage(data: pngData())!
        coordinator.imagePickerController(UIImagePickerController(), didFinishPickingMediaWithInfo: [.originalImage: shot])
        XCTAssertEqual(images.value.count, 1)

        images.value = Array(repeating: shot, count: 30)
        coordinator.imagePickerController(UIImagePickerController(), didFinishPickingMediaWithInfo: [.originalImage: shot])
        XCTAssertEqual(images.value.count, 30, "the 31st photo is refused")

        coordinator.imagePickerController(UIImagePickerController(), didFinishPickingMediaWithInfo: [:])
        XCTAssertEqual(images.value.count, 30, "no image in the info dictionary changes nothing")
    }

    func testTheQuickLookCoordinatorServesOneItemAndClosesTheSheet() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ql-\(UUID()).png")
        let presented = Box(true)
        let view = QuickLookView(url: url, isPresented: Binding(get: { presented.value }, set: { presented.value = $0 }))
        let coordinator = view.makeCoordinator()
        let controller = QLPreviewController()
        XCTAssertEqual(coordinator.numberOfPreviewItems(in: controller), 1)
        let item = coordinator.previewController(controller, previewItemAt: 0)
        XCTAssertEqual(item.previewItemURL, url)
        coordinator.previewControllerWillDismiss(controller)
        XCTAssertFalse(presented.value)
    }

    func testTheUnifiedPickerPicksAViewPerSourceType() async throws {
        let images = Box<[UIImage]>([])
        let source = Box<ImageSourceType?>(.photoLibrary)
        let bindings = (Binding<[UIImage]>(get: { images.value }, set: { images.value = $0 }),
                        Binding<ImageSourceType?>(get: { source.value }, set: { source.value = $0 }))
        let library = try XCTUnwrap(ChatUIHost(ImagePicker(selectedImages: bindings.0, sourceType: bindings.1)))
        await library.settle()
        XCTAssertTrue(library.controller.view.window != nil)

        source.value = nil
        let nothing = try XCTUnwrap(ChatUIHost(ImagePicker(selectedImages: bindings.0, sourceType: bindings.1)))
        await nothing.settle()
        XCTAssertTrue(nothing.controller.view.window != nil)
    }
}
