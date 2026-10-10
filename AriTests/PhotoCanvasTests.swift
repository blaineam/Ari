//
//  PhotoCanvasTests.swift
//  AriTests
//
//  Photo Studio's canvas without its models: the selection mask (brush,
//  rectangle, lasso, invert, bounds, overlay), compositing a processed region
//  back through the mask's soft edge, the edit history (undo, redo, revert, a
//  new edit replacing an undone branch, a resize dropping the selection), and
//  `apply` routed through the generative seam with a stub repaint. Small
//  synthetic pictures throughout; no model is downloaded.
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

final class PhotoMaskTests: XCTestCase {

    func testStartsEmptyAndCountsWhatIsMarked() {
        var mask = PhotoMask(width: 10, height: 10)
        XCTAssertTrue(mask.isEmpty)
        XCTAssertEqual(mask.coverage, 0)
        mask.fill(rect: CGRect(x: 0, y: 0, width: 5, height: 10))
        XCTAssertEqual(mask.markedPixels, 50)
        XCTAssertEqual(mask.coverage, 0.5)
        mask.invert()
        XCTAssertEqual(mask.markedPixels, 50)
        XCTAssertEqual(mask.bytes[0], 0)
        XCTAssertEqual(mask.bytes[9], 255)
        mask.fillAll()
        XCTAssertEqual(mask.coverage, 1)
        mask.clear()
        XCTAssertTrue(mask.isEmpty)
        XCTAssertEqual(PhotoMask(width: 0, height: 0).coverage, 0)
    }

    func testRectanglesAreClampedAndCanErase() {
        var mask = PhotoMask(width: 10, height: 10)
        mask.fill(rect: CGRect(x: -5, y: 8, width: 100, height: 100))
        XCTAssertEqual(mask.markedPixels, 20, "two rows, clamped to the picture")
        mask.fill(rect: CGRect(x: 0, y: 9, width: 10, height: 1), erasing: true)
        XCTAssertEqual(mask.markedPixels, 10)
        mask.fill(rect: CGRect(x: 50, y: 50, width: 5, height: 5))
        XCTAssertEqual(mask.markedPixels, 10, "entirely outside does nothing")
    }

    func testReplaceAndUnionKeepTheSize() {
        var mask = PhotoMask(width: 2, height: 2)
        mask.replace(with: [1, 2, 3])
        XCTAssertTrue(mask.isEmpty, "a wrong-sized mask is ignored")
        mask.replace(with: [0, 255, 0, 10])
        XCTAssertEqual(mask.markedPixels, 2)

        var other = PhotoMask(width: 2, height: 2)
        other.replace(with: [200, 100, 0, 50])
        mask.union(other)
        XCTAssertEqual(mask.bytes, [200, 255, 0, 50])
        mask.union(PhotoMask(width: 3, height: 3))
        XCTAssertEqual(mask.bytes, [200, 255, 0, 50], "a different size is ignored")
    }

    func testApplyingAPatchAddsOrErasesWithinThePicture() {
        var mask = PhotoMask(width: 4, height: 4)
        mask.apply([255, 128, 0, 64], in: CGRect(x: 3, y: 3, width: 2, height: 2), erasing: false)
        XCTAssertEqual(mask.bytes[15], 255, "only the part inside the picture lands")
        XCTAssertEqual(mask.markedPixels, 1)
        mask.apply([100], in: CGRect(x: 3, y: 3, width: 1, height: 1), erasing: true)
        XCTAssertEqual(mask.bytes[15], 155)
        mask.apply([1, 2], in: CGRect(x: 0, y: 0, width: 3, height: 3), erasing: false)
        XCTAssertEqual(mask.markedPixels, 1, "a patch of the wrong size is ignored")
    }

    func testTheBrushIsSoftEdgedAndErases() {
        var mask = PhotoMask(width: 40, height: 40)
        mask.stroke(along: [CGPoint(x: 20, y: 20)], radius: 10, erasing: false)
        XCTAssertEqual(mask.bytes[20 * 40 + 20], 255, "solid in the middle")
        let edge = mask.bytes[20 * 40 + 29]
        XCTAssertGreaterThan(edge, 0)
        XCTAssertLessThan(edge, 255, "soft towards the rim")
        XCTAssertEqual(mask.bytes[20 * 40 + 31], 0, "nothing past the radius")
        XCTAssertGreaterThan(mask.markedPixels, 250)

        mask.stroke(along: [CGPoint(x: 20, y: 20)], radius: 10, erasing: true)
        XCTAssertTrue(mask.isEmpty)
        mask.stroke(along: [], radius: 10, erasing: false)
        XCTAssertTrue(mask.isEmpty)
        mask.stroke(along: [CGPoint(x: 5, y: 5)], radius: 0, erasing: false)
        XCTAssertTrue(mask.isEmpty, "a zero radius paints nothing")
    }

    func testAFastDragIsAContinuousLine() {
        var mask = PhotoMask(width: 100, height: 10)
        mask.stroke(along: [CGPoint(x: 5, y: 5), CGPoint(x: 95, y: 5)], radius: 3, erasing: false)
        for x in stride(from: 5, through: 95, by: 1) {
            XCTAssertGreaterThan(mask.bytes[5 * 100 + x], 0, "gap at x=\(x)")
        }
    }

    func testTheLassoFillsInsideItsLoop() {
        var mask = PhotoMask(width: 20, height: 20)
        mask.fill(polygon: [CGPoint(x: 2, y: 2), CGPoint(x: 12, y: 2), CGPoint(x: 12, y: 12), CGPoint(x: 2, y: 12)])
        XCTAssertEqual(mask.bytes[7 * 20 + 7], 255)
        XCTAssertEqual(mask.bytes[15 * 20 + 15], 0)
        XCTAssertEqual(mask.bytes[7 * 20 + 1], 0)
        let filled = mask.markedPixels
        XCTAssertGreaterThan(filled, 90)
        XCTAssertLessThan(filled, 130)

        mask.fill(polygon: [CGPoint(x: 2, y: 2), CGPoint(x: 12, y: 2), CGPoint(x: 12, y: 12), CGPoint(x: 2, y: 12)], erasing: true)
        XCTAssertTrue(mask.isEmpty)
        mask.fill(polygon: [CGPoint(x: 1, y: 1), CGPoint(x: 5, y: 5)])
        XCTAssertTrue(mask.isEmpty, "two points are not a loop")
    }

    func testBoundsArePaddedAndClamped() {
        var mask = PhotoMask(width: 100, height: 80)
        XCTAssertNil(mask.bounds())
        mask.fill(rect: CGRect(x: 40, y: 30, width: 10, height: 5))
        XCTAssertEqual(mask.bounds(padding: 0), CGRect(x: 40, y: 30, width: 10, height: 5))
        XCTAssertEqual(mask.bounds(padding: 5), CGRect(x: 35, y: 25, width: 20, height: 15))
        XCTAssertEqual(mask.bounds(padding: 60), CGRect(x: 0, y: 0, width: 100, height: 80), "never past the picture")
    }

    func testTheOverlayIsBoundedAndRed() throws {
        var mask = PhotoMask(width: 3000, height: 100)
        mask.fill(rect: CGRect(x: 0, y: 0, width: 3000, height: 50))
        let overlay = try XCTUnwrap(mask.overlayImage(maximumEdge: 1000))
        XCTAssertLessThanOrEqual(overlay.width, 1000)
        XCTAssertEqual(overlay.width, 1000)
        let pixels = try XCTUnwrap(FrameBytes.rgba(from: overlay))
        XCTAssertGreaterThan(pixels[3], 0, "a marked pixel is tinted")
        XCTAssertEqual(pixels[(overlay.height - 1) * overlay.width * 4 + 3], 0, "an unmarked one is clear")
    }
}

final class PhotoCompositorTests: XCTestCase {

    private func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8, width: Int, height: Int) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) { rgba[index * 4] = r; rgba[index * 4 + 1] = g; rgba[index * 4 + 2] = b }
        return FrameBytes.image(fromRGBA: rgba, width: width, height: height)!
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let bytes = FrameBytes.rgba(from: image)!
        let index = (y * image.width + x) * 4
        return Array(bytes[index..<(index + 3)])
    }

    func testMergeWritesOnlyWhereTheMaskSaysAndBlendsTheEdge() throws {
        let original = solid(0, 0, 0, width: 10, height: 10)
        let processed = solid(200, 100, 50, width: 4, height: 4)
        var mask = PhotoMask(width: 10, height: 10)
        mask.fill(rect: CGRect(x: 2, y: 2, width: 2, height: 4))
        mask.apply([128], in: CGRect(x: 4, y: 2, width: 1, height: 1), erasing: false)

        let merged = try XCTUnwrap(PhotoCompositor.merge(
            original: original, processed: processed, into: CGRect(x: 2, y: 2, width: 4, height: 4), mask: mask))

        XCTAssertEqual(pixel(merged, 2, 2), [200, 100, 50], "fully marked: the repair")
        XCTAssertEqual(pixel(merged, 5, 5), [0, 0, 0], "inside the region but unmarked: the original")
        XCTAssertEqual(pixel(merged, 0, 0), [0, 0, 0], "outside the region")
        let half = pixel(merged, 4, 2)
        XCTAssertEqual(Double(half[0]), 100, accuracy: 2, "half-marked: half way")
    }

    func testAProcessedRegionOfAnotherSizeIsScaledToFit() throws {
        let original = solid(0, 0, 0, width: 8, height: 8)
        let processed = solid(255, 255, 255, width: 64, height: 64)
        var mask = PhotoMask(width: 8, height: 8)
        mask.fillAll()
        let blended = try XCTUnwrap(PhotoCompositor.blend(original: original, processed: processed, mask: mask))
        XCTAssertEqual(blended.width, 8)
        XCTAssertEqual(pixel(blended, 7, 7), [255, 255, 255])
        XCTAssertNil(PhotoCompositor.merge(original: original, processed: processed, into: .zero, mask: mask),
                     "an empty region can't be composited")
    }

    func testAConstrainedMergeStillWritesTheRepair() throws {
        PhotoCanvas.memoryConstrained = true
        defer { PhotoCanvas.memoryConstrained = false }
        var mask = PhotoMask(width: 6, height: 6)
        mask.fillAll()
        let merged = try XCTUnwrap(PhotoCompositor.blend(
            original: solid(0, 0, 0, width: 6, height: 6), processed: solid(10, 20, 30, width: 6, height: 6), mask: mask))
        XCTAssertEqual(pixel(merged, 3, 3), [10, 20, 30])
        let moved = MappedBitmap.moving(merged)
        XCTAssertEqual(pixel(moved, 3, 3), [10, 20, 30], "a picture moved into a mapping reads the same")
        XCTAssertNil(MappedBitmap(width: 0, height: 4))
    }

    func testCropAndPNG() throws {
        let image = solid(1, 2, 3, width: 10, height: 6)
        let crop = try XCTUnwrap(PhotoCompositor.crop(image, to: CGRect(x: 2, y: 1, width: 4, height: 3)))
        XCTAssertEqual(crop.width, 4)
        XCTAssertEqual(crop.height, 3)
        let png = try XCTUnwrap(PhotoCompositor.png(crop))
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertEqual(PhotoLoader.image(from: png)?.width, 4)
    }

    func testTheMaskPNGIsWhereToRepaintAndWhiteOutsideThePicture() throws {
        var mask = PhotoMask(width: 4, height: 4)
        mask.fill(rect: CGRect(x: 0, y: 0, width: 2, height: 4))
        let png = try XCTUnwrap(PhotoCompositor.maskPNG(mask, cropped: CGRect(x: 1, y: 0, width: 4, height: 4)))
        let image = try XCTUnwrap(PhotoLoader.image(from: png))
        XCTAssertEqual(pixel(image, 0, 0), [255, 255, 255], "x=1 is marked: repaint")
        XCTAssertEqual(pixel(image, 1, 0), [0, 0, 0], "x=2 is not: keep")
        XCTAssertEqual(pixel(image, 3, 0), [255, 255, 255], "x=4 is past the picture and stays white")
        XCTAssertNil(PhotoCompositor.maskPNG(mask, cropped: .zero))
    }
}

final class PhotoLoaderTests: XCTestCase {

    private func jpeg(width: Int, height: Int, orientation: Int) -> Data {
        let image = FrameBytes.image(fromRGBA: [UInt8](repeating: 200, count: width * height * 4), width: width, height: height)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    func testTheOrientationIsBakedIn() throws {
        let upright = try XCTUnwrap(PhotoLoader.image(from: jpeg(width: 12, height: 6, orientation: 1)))
        XCTAssertEqual([upright.width, upright.height], [12, 6])
        let turned = try XCTUnwrap(PhotoLoader.image(from: jpeg(width: 12, height: 6, orientation: 6)))
        XCTAssertEqual([turned.width, turned.height], [6, 12], "a camera held upright opens upright")
    }

    func testUnreadableInputIsNil() throws {
        XCTAssertNil(PhotoLoader.image(from: Data("nope".utf8)))
        XCTAssertNil(PhotoLoader.image(at: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).jpg")))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try jpeg(width: 4, height: 2, orientation: 8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(PhotoLoader.image(at: url)?.height, 4)
    }
}

@MainActor
final class PhotoCanvasTests: XCTestCase {

    private var savedRepaint: PhotoGenerativeInfill.Repaint?

    override func setUp() async throws {
        try await super.setUp()
        savedRepaint = PhotoGenerativeInfill.repaint
    }

    override func tearDown() async throws {
        PhotoGenerativeInfill.repaint = savedRepaint
        PhotoCanvas.memoryConstrained = false
        PhotoCanvas.checkpoint = nil
        try await super.tearDown()
    }

    private func picture(width: Int = 40, height: Int = 30, shade: UInt8 = 90) -> CGImage {
        FrameBytes.image(fromRGBA: [UInt8](repeating: shade, count: width * height * 4), width: width, height: height)!
    }

    private final class RepaintLog {
        var prompts: [String] = []
        var areas: [CGRect] = []
        var engines: [PhotoInfillEngine] = []
    }

    /// A repaint that records what it was asked and hands back a picture of
    /// the given size.
    private func stubRepaint(_ log: RepaintLog, returning size: CGSize? = nil, failing: Error? = nil) {
        PhotoGenerativeInfill.repaint = { prompt, source, area, _, engine in
            log.prompts.append(prompt)
            log.areas.append(area)
            log.engines.append(engine)
            if let failing { throw failing }
            let width = Int(size?.width ?? CGFloat(source.width)), height = Int(size?.height ?? CGFloat(source.height))
            return FrameBytes.image(fromRGBA: [UInt8](repeating: 250, count: width * height * 4), width: width, height: height)!
        }
    }

    func testOperationsDescribeThemselves() {
        let all: [PhotoCanvas.Operation] = [.heal, .autoRepair, .denoise, .deblur, .colorize, .faceRestore, .upscale, .generative("sky")]
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "every operation has its own id")
        XCTAssertEqual(PhotoCanvas.Operation.generative("sky").id, "generative:sky")
        for operation in all {
            XCTAssertFalse(operation.label.isEmpty)
            XCTAssertFalse(operation.symbol.isEmpty)
        }
        XCTAssertEqual(all.filter(\.requiresSelection), [.heal, .generative("sky")])
        XCTAssertEqual(all.filter { !$0.respectsSelection }, [.colorize, .upscale])
    }

    func testSelectionToolsBumpTheVersion() async {
        let canvas = PhotoCanvas(image: picture())
        XCTAssertEqual(canvas.mask.width, 40)
        var version = canvas.maskVersion
        func bumped(_ line: UInt = #line) {
            XCTAssertGreaterThan(canvas.maskVersion, version, line: line)
            version = canvas.maskVersion
        }
        canvas.paint(along: [CGPoint(x: 10, y: 10)], radius: 4, erasing: false); bumped()
        XCTAssertFalse(canvas.mask.isEmpty)
        canvas.select(rect: CGRect(x: 20, y: 0, width: 5, height: 5), erasing: false); bumped()
        canvas.select(polygon: [CGPoint(x: 0, y: 20), CGPoint(x: 10, y: 20), CGPoint(x: 5, y: 29)], erasing: false); bumped()
        canvas.invertSelection(); bumped()
        canvas.selectNone(); bumped()
        XCTAssertTrue(canvas.mask.isEmpty)
        canvas.selectAll(); bumped()
        XCTAssertEqual(canvas.mask.coverage, 1)
        canvas.selectNone()

        // A snapped stroke too small to snap falls back to the plain brush.
        await canvas.paint(alongSnapped: [CGPoint(x: 5, y: 5)], radius: 0.5, erasing: false)
        XCTAssertGreaterThan(canvas.mask.bytes[5 * 40 + 5], 0)
        canvas.selectNone()
        await canvas.paint(alongSnapped: [CGPoint(x: 20, y: 15), CGPoint(x: 25, y: 15)], radius: 4, erasing: false)
        XCTAssertFalse(canvas.mask.isEmpty, "a snapped stroke on a flat field still marks around it")
    }

    func testAnOperationThatNeedsASelectionSaysSo() async {
        let canvas = PhotoCanvas(image: picture())
        await canvas.apply(.heal)
        XCTAssertEqual(canvas.note, String(localized: "Brush over what you want repaired first."))
        await canvas.apply(.generative("sky"))
        XCTAssertEqual(canvas.note, String(localized: "Mark the area you want changed first."))
        XCTAssertEqual(canvas.history.count, 1, "nothing was done")
        XCTAssertNil(canvas.busy)
    }

    func testAWithheldOperationReportsRatherThanFails() async {
        let canvas = PhotoCanvas(image: picture())
        await canvas.apply(.faceRestore)
        XCTAssertEqual(canvas.note, "Face restoration isn't available yet.")
        XCTAssertFalse(canvas.canUndo)
    }

    func testGenerativeEditRepaintsTheMarkedRegionAndIsUndoable() async throws {
        let log = RepaintLog()
        stubRepaint(log)
        let checkpoints = CheckpointLog()
        PhotoCanvas.checkpoint = { checkpoints.append($0) }
        let canvas = PhotoCanvas(image: picture())
        canvas.infillEngine = .openAI
        canvas.select(rect: CGRect(x: 10, y: 10, width: 4, height: 4), erasing: false)

        await canvas.apply(.generative("a red kite"))

        XCTAssertNil(canvas.note)
        XCTAssertNil(canvas.busy)
        XCTAssertEqual(log.prompts, ["a red kite"])
        XCTAssertEqual(log.engines, [.openAI])
        XCTAssertEqual(log.areas, [canvas.mask.bounds()], "the padded bounds of the selection")
        XCTAssertEqual(canvas.history.map(\.label), [String(localized: "Original"), String(localized: "Generate")])
        XCTAssertEqual(canvas.cursor, 1)
        XCTAssertTrue(canvas.canUndo)
        XCTAssertFalse(canvas.canRedo)
        XCTAssertTrue(checkpoints.values.contains { $0.contains("produced") }, "the host hears about each step")

        canvas.undo()
        XCTAssertEqual(canvas.cursor, 0)
        XCTAssertTrue(canvas.canRedo)
        canvas.undo()
        XCTAssertEqual(canvas.cursor, 0, "nothing before the original")
        canvas.redo()
        XCTAssertEqual(canvas.cursor, 1)
        canvas.redo()
        XCTAssertEqual(canvas.cursor, 1)
        canvas.revert(to: canvas.history[0])
        XCTAssertEqual(canvas.cursor, 0)

        // A new edit after going back replaces the branch that was undone.
        await canvas.apply(.generative("a blue kite"))
        XCTAssertEqual(canvas.history.count, 2)
        XCTAssertEqual(canvas.cursor, 1)
        XCTAssertEqual(log.prompts.last, "a blue kite")
    }

    func testAResultOfAnotherSizeDropsTheSelection() async {
        let log = RepaintLog()
        stubRepaint(log, returning: CGSize(width: 80, height: 60))
        let canvas = PhotoCanvas(image: picture())
        canvas.select(rect: CGRect(x: 0, y: 0, width: 10, height: 10), erasing: false)
        let version = canvas.maskVersion

        await canvas.apply(.generative("bigger"))

        XCTAssertEqual(canvas.image.width, 80)
        XCTAssertEqual(canvas.mask.width, 80, "the mask follows the picture")
        XCTAssertTrue(canvas.mask.isEmpty, "a selection from before the resize is dropped")
        XCTAssertGreaterThan(canvas.maskVersion, version)

        canvas.undo()
        XCTAssertEqual(canvas.mask.width, 40, "and follows it back")
    }

    func testAFailedRepaintLeavesThePictureAndSaysWhy() async {
        struct Nope: LocalizedError { var errorDescription: String? { "the provider refused" } }
        stubRepaint(RepaintLog(), failing: Nope())
        let canvas = PhotoCanvas(image: picture())
        canvas.selectAll()
        await canvas.apply(.generative("x"))
        XCTAssertEqual(canvas.note, "the provider refused")
        XCTAssertEqual(canvas.history.count, 1)
    }

    func testWithoutAHostRepaintTheToolSaysWhereToGo() async {
        PhotoGenerativeInfill.repaint = nil
        let canvas = PhotoCanvas(image: picture())
        canvas.selectAll()
        await canvas.apply(.generative("x"))
        XCTAssertEqual(canvas.note, "Repainting from a description isn't available here. Open the picture in Ari for that.")
    }

    func testUnderMemoryPressureTheScreenGetsASmallerCopy() async {
        PhotoCanvas.memoryConstrained = true
        let wide = picture(width: PhotoCanvas.previewLimit + 100, height: 4)
        let canvas = PhotoCanvas(image: wide)
        XCTAssertEqual(canvas.preview.width, PhotoCanvas.previewLimit, "the screen never gets the full bitmap")
        XCTAssertEqual(canvas.image.width, PhotoCanvas.previewLimit + 100, "the edit keeps every pixel")
        XCTAssertLessThanOrEqual(canvas.history[0].thumbnail.height, 88 * 2)

        let log = RepaintLog()
        stubRepaint(log)
        canvas.selectAll()
        await canvas.apply(.generative("x"))
        XCTAssertEqual(canvas.image.width, PhotoCanvas.previewLimit + 100, "the result moved into a mapping intact")
    }

    func testTheHistoryThumbnailKeepsTheAspect() {
        let step = PhotoCanvas.Step(label: "x", image: picture(width: 400, height: 100))
        XCTAssertEqual(Double(step.thumbnail.width) / Double(step.thumbnail.height), 4, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(step.thumbnail.height, 88)
        XCTAssertTrue(step.preview === step.image, "unconstrained, the screen draws the picture itself")
        XCTAssertNotEqual(step, PhotoCanvas.Step(label: "x", image: step.image), "each step is its own")
    }

    private final class CheckpointLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ value: String) { lock.withLock { stored.append(value) } }
    }
}
