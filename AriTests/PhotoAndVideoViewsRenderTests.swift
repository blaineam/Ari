//
//  PhotoAndVideoViewsRenderTests.swift
//  AriTests
//
//  Photo Studio and the video clean-up sheet hosted in a window with tiny
//  in-memory pictures and a generated clip: the empty host, a held picture,
//  the compact (phone) and regular layouts, and the sheet's idle state.
//  No models are installed or run.
//

#if os(iOS)
import XCTest
import SwiftUI
import CoreGraphics
@testable import Ari

@MainActor
final class PhotoAndVideoViewsRenderTests: XCTestCase {

    private func gradient(width: Int = 96, height: Int = 64) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(x * 255 / width)
                pixels[i + 1] = UInt8(y * 255 / height)
                pixels[i + 2] = 90
            }
        }
        return try XCTUnwrap(FrameBytes.image(fromRGBA: pixels, width: width, height: height))
    }

    func testThePhotoStudioHostWithNothingOpenOffersToChooseAPicture() async throws {
        PhotoStudioCoordinator.shared.clear()
        let hosted = try await ViewHosting.host(PhotoStudioHost())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testThePhotoStudioHostShowsAPictureHandedToIt() async throws {
        let coordinator = PhotoStudioCoordinator.shared
        coordinator.open(try gradient(), returningTo: "Luma Editor") { _ in }
        defer { coordinator.clear() }
        let hosted = try await ViewHosting.host(PhotoStudioHost())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
        XCTAssertNotNil(coordinator.pending)
    }

    func testThePhotoStudioBuildsOnPhoneAndTabletLayouts() async throws {
        let picture = try gradient()
        for size in [CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768)] {
            let studio = PhotoStudioView(image: picture, onSave: { _ in }, onEdit: { _ in })
            let hosted = try await ViewHosting.host(studio, size: size)
            XCTAssertTrue(hosted.drewSomething, "studio at \(size)")
            hosted.teardown()
        }
        let returning = try await ViewHosting.host(PhotoStudioView(image: picture, returnsTo: "Photos"), dark: true)
        XCTAssertTrue(returning.drewSomething)
        returning.teardown()
    }

    func testTheVideoPipelineSheetBuildsForAClip() async throws {
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("sheet-\(UUID().uuidString).mp4")
        try await TestClip.writeVideo(to: clip, frames: 6)
        defer { try? FileManager.default.removeItem(at: clip) }
        var finished: [URL] = []
        let sheet = VideoPipelineSheet(source: clip) { finished.append($0) }
        let hosted = try await ViewHosting.host(sheet, size: CGSize(width: 390, height: 844))
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
        XCTAssertTrue(finished.isEmpty, "nothing runs until the user starts it")
        let wide = try await ViewHosting.host(VideoPipelineSheet(source: clip) { _ in }, dark: true)
        XCTAssertTrue(wide.drewSomething)
        wide.teardown()
    }
}
#endif
