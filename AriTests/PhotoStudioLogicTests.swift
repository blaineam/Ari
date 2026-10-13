//
//  PhotoStudioLogicTests.swift
//  AriTests
//
//  Photo Studio's pure pieces: the tool set and the mapping between the
//  screen and the picture that every gesture depends on (a brush paints
//  where the cursor is only if both directions agree, with zoom and pan).
//

import XCTest
import CoreGraphics
@testable import Ari

final class PhotoStudioLogicTests: XCTestCase {

    private func picture(_ width: Int, _ height: Int) throws -> CGImage {
        try XCTUnwrap(FrameBytes.image(fromRGBA: [UInt8](repeating: 100, count: width * height * 4), width: width, height: height))
    }

    func testOnlyBrushAndEraseDrawAndOnlyEraseRemoves() {
        let painters = PhotoStudioView.Tool.allCases.filter(\.paints)
        XCTAssertEqual(Set(painters), [.brush, .erase])
        XCTAssertEqual(PhotoStudioView.Tool.allCases.filter(\.erases), [.erase])
    }

    func testEveryToolHasItsOwnSymbolAndLabel() {
        let tools = PhotoStudioView.Tool.allCases
        XCTAssertEqual(tools.count, 6)
        XCTAssertEqual(Set(tools.map(\.symbol)).count, 6)
        XCTAssertEqual(Set(tools.map(\.label)).count, 6)
        XCTAssertEqual(Set(tools.map(\.id)).count, 6)
    }

    func testAPictureIsFittedAndCentredInItsContainer() throws {
        let layout = CanvasLayout(image: try picture(200, 100), container: CGSize(width: 400, height: 400), zoom: 1, pan: .zero)
        XCTAssertEqual(layout.scale, 2, accuracy: 1e-9, "width-limited fit")
        XCTAssertEqual(layout.rect, CGRect(x: 0, y: 100, width: 400, height: 200))
    }

    func testZoomScalesAboutTheCentreAndPanMovesIt() throws {
        let image = try picture(100, 100)
        let zoomed = CanvasLayout(image: image, container: CGSize(width: 100, height: 100), zoom: 2, pan: .zero)
        XCTAssertEqual(zoomed.rect, CGRect(x: -50, y: -50, width: 200, height: 200))
        let panned = CanvasLayout(image: image, container: CGSize(width: 100, height: 100), zoom: 1, pan: CGSize(width: 10, height: -5))
        XCTAssertEqual(panned.rect.origin, CGPoint(x: 10, y: -5))
    }

    func testScreenAndPicturePointsRoundTripAtAnyZoomAndPan() throws {
        let image = try picture(300, 200)
        for zoom in [0.5, 1, 3.25] {
            let layout = CanvasLayout(image: image, container: CGSize(width: 390, height: 600), zoom: zoom,
                                      pan: CGSize(width: 17, height: -23))
            for point in [CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 100), CGPoint(x: 299, y: 199)] {
                let there = layout.point(fromImage: point)
                let back = layout.imagePoint(from: there)
                XCTAssertEqual(back.x, point.x, accuracy: 1e-6)
                XCTAssertEqual(back.y, point.y, accuracy: 1e-6)
            }
        }
        let layout = CanvasLayout(image: image, container: CGSize(width: 300, height: 200), zoom: 1, pan: .zero)
        XCTAssertEqual(layout.imagePoint(from: layout.rect.origin), .zero, "the picture's corner is the origin")
    }

    func testADegenerateContainerNeverDividesByZero() throws {
        let layout = CanvasLayout(image: try picture(10, 10), container: .zero, zoom: 0, pan: .zero)
        XCTAssertGreaterThanOrEqual(layout.scale, 0.001)
        XCTAssertTrue(layout.rect.width.isFinite && layout.rect.height.isFinite)
    }
}
