//
//  VideoPipelineOperationTests.swift
//  AriTests
//
//  What each video operation is called, where it runs in the order, what the
//  per-frame step does for the operations that need no model, the grain
//  arithmetic itself, and putting a clip's sound and metadata back after the
//  frames have been rebuilt.
//

import XCTest
import AVFoundation
@testable import Ari

@MainActor
final class VideoPipelineOperationTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("VideoOps-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
        try super.tearDownWithError()
    }

    // MARK: Naming and order

    func testEveryOperationHasAStableID() {
        XCTAssertEqual(VideoOperation.deinterlace(.topFieldFirst).id, "deinterlace-topFieldFirst")
        XCTAssertEqual(VideoOperation.deinterlace(.bottomFieldFirst).id, "deinterlace-bottomFieldFirst")
        XCTAssertEqual(VideoOperation.degrain.id, "degrain")
        XCTAssertEqual(VideoOperation.model("x").id, "model-x")
        XCTAssertEqual(VideoOperation.colorize.id, "colorize")
        XCTAssertEqual(VideoOperation.interpolate(multiplier: 2).id, "interpolate-2")
    }

    func testLabelsNameWhatWillHappen() {
        XCTAssertNotEqual(VideoOperation.deinterlace(.topFieldFirst).label, VideoOperation.deinterlace(.bottomFieldFirst).label)
        XCTAssertFalse(VideoOperation.degrain.label.isEmpty)
        XCTAssertFalse(VideoOperation.colorize.label.isEmpty)
        XCTAssertTrue(VideoOperation.interpolate(multiplier: 4).label.contains("4"))
        XCTAssertEqual(VideoOperation.model(MediaModelCatalog.realESRGANx4.id).label, MediaModelCatalog.realESRGANx4.displayName)
        XCTAssertEqual(VideoOperation.model("not-in-the-catalog").label, "not-in-the-catalog")
    }

    func testOperationsRunInTheOnlyOrderThatMakesSense() {
        XCTAssertEqual(VideoOperation.deinterlace(.topFieldFirst).stage, 0)
        XCTAssertEqual(VideoOperation.degrain.stage, 1)
        XCTAssertEqual(VideoOperation.model(MediaModelCatalog.nafnet.id).stage, 1, "denoising runs with grain removal")
        XCTAssertEqual(VideoOperation.model(MediaModelCatalog.realESRGANx4.id).stage, 3, "upscaling comes after repair")
        XCTAssertEqual(VideoOperation.model("unknown").stage, 2)
        XCTAssertEqual(VideoOperation.colorize.stage, 2)
        XCTAssertEqual(VideoOperation.interpolate(multiplier: 2).stage, 4)
        XCTAssertTrue(VideoOperation.interpolate(multiplier: 2).isTemporal)
        XCTAssertFalse(VideoOperation.degrain.isTemporal)

        let chosen: [VideoOperation] = [
            .interpolate(multiplier: 2), .model(MediaModelCatalog.realESRGANx4.id), .colorize,
            .model(MediaModelCatalog.nafnet.id), .degrain, .deinterlace(.topFieldFirst),
        ]
        XCTAssertEqual(orderedForPipeline(chosen), [
            .deinterlace(.topFieldFirst), .model(MediaModelCatalog.nafnet.id), .degrain,
            .colorize, .model(MediaModelCatalog.realESRGANx4.id), .interpolate(multiplier: 2),
        ], "within a stage, the order someone chose is kept")
        XCTAssertEqual(orderedForPipeline([]), [])
    }

    // MARK: The per-frame step

    private func flatImage(width: Int = 8, height: Int = 6, value: UInt8 = 120) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for pixel in 0..<(width * height) {
            rgba[pixel * 4] = value; rgba[pixel * 4 + 1] = value; rgba[pixel * 4 + 2] = value
        }
        return FrameBytes.image(fromRGBA: rgba, width: width, height: height)!
    }

    func testOperationsThatNeedNoPixelsHandTheFrameBack() async throws {
        let image = flatImage()
        let planes = FramePixels.planes(from: image)
        for operation in [VideoOperation.interpolate(multiplier: 2), .model("not-in-the-catalog")] {
            let result = try await VideoPipeline.apply(operation, to: image, window: [planes, planes, planes], windowSize: (8, 6))
            XCTAssertTrue(result === image, operation.id)
        }
    }

    func testTemporalOperationsNeedTheirNeighbours() async throws {
        let image = flatImage()
        let planes = FramePixels.planes(from: image)
        let tooShort = try await VideoPipeline.apply(.deinterlace(.topFieldFirst), to: image, window: [planes], windowSize: (8, 6))
        XCTAssertTrue(tooShort === image)
        let noNeighbours = try await VideoPipeline.apply(.degrain, to: image, window: [planes, planes], windowSize: (8, 6))
        XCTAssertTrue(noNeighbours === image, "grain removal needs the frames either side")
    }

    func testDeinterlacingAndGrainRemovalKeepAFlatPictureFlat() async throws {
        let image = flatImage(value: 120)
        let planes = FramePixels.planes(from: image)
        for operation in [VideoOperation.deinterlace(.topFieldFirst), .deinterlace(.bottomFieldFirst), .degrain] {
            let result = try await VideoPipeline.apply(operation, to: image, window: [planes, planes, planes], windowSize: (8, 6))
            XCTAssertEqual(result.width, 8, operation.id)
            XCTAssertEqual(result.height, 6)
            let back = FramePixels.planes(from: result)
            XCTAssertEqual(back.count, planes.count)
            XCTAssertLessThan(zip(back, planes).map { abs($0 - $1) }.max() ?? 1, 0.01, operation.id)
        }
        // Two frames are enough for a de-interlace, which then has no neighbour to compare with.
        let pair = try await VideoPipeline.apply(.deinterlace(.topFieldFirst), to: image, window: [planes, planes], windowSize: (8, 6))
        XCTAssertEqual(pair.width, 8)
    }

    // MARK: Grain arithmetic

    func testGrainIsAveragedOnlyWhereTheFramesAgree() {
        var previous = [Float](repeating: 0.5, count: 100)
        var current = previous
        var next = previous
        previous[0] = 0.500; current[0] = 0.501; next[0] = 0.499     // all within grain
        previous[1] = 0.9;   current[1] = 0.5;   next[1] = 0.5      // the past moved
        previous[2] = 0.9;   current[2] = 0.5;   next[2] = 0.1      // everything moved
        let out = VideoPipeline.degrain(previous: previous, current: current, next: next, width: 10, height: 10)
        XCTAssertEqual(out[0], 0.5, accuracy: 1e-5, "grain is averaged away")
        XCTAssertEqual(out[1], 0.5, accuracy: 1e-5, "the neighbour that disagrees is ignored")
        XCTAssertEqual(out[2], 0.5, accuracy: 1e-5, "when both disagree the pixel is left as it was")
        XCTAssertEqual(out[50], 0.5)
    }

    func testGrainRemovalOnNothingReturnsTheFrame() {
        XCTAssertEqual(VideoPipeline.degrain(previous: [], current: [0.3, 0.4], next: [], width: 2, height: 1), [0.3, 0.4])
        XCTAssertEqual(VideoPipeline.degrain(previous: [0.1], current: [0.2, 0.9], next: [0.3], width: 1, height: 1).count, 2,
                       "the shortest neighbour sets how much is processed; the rest stays as it was")
    }

    // MARK: Sound and metadata

    private func audioTracks(of url: URL) async throws -> Int {
        try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count
    }

    func testAClipWithNoSoundIsLeftExactlyAsWritten() async throws {
        let original = scratch.appendingPathComponent("original.mp4")
        let processed = scratch.appendingPathComponent("processed.mp4")
        try await TestClip.writeVideo(to: original, frames: 6)
        try await TestClip.writeVideo(to: processed, frames: 6)
        let before = try Data(contentsOf: processed)
        try await VideoPipeline.restoreSoundAndMetadata(from: original, onto: processed)
        XCTAssertEqual(try Data(contentsOf: processed), before)
    }

    func testTheOriginalSoundtrackIsPutBackOntoTheRebuiltVideo() async throws {
        let original = scratch.appendingPathComponent("original.mp4")
        let processed = scratch.appendingPathComponent("processed.mp4")
        try await TestClip.writeVideoWithSound(to: original, frames: 12, scratch: scratch)
        try await TestClip.writeVideo(to: processed, frames: 12)
        let originalAudio = try await audioTracks(of: original)
        let processedAudio = try await audioTracks(of: processed)
        XCTAssertEqual(originalAudio, 1)
        XCTAssertEqual(processedAudio, 0)

        try await VideoPipeline.restoreSoundAndMetadata(from: original, onto: processed)
        let restoredAudio = try await audioTracks(of: processed)
        let restoredVideo = try await AVURLAsset(url: processed).loadTracks(withMediaType: .video).count
        XCTAssertEqual(restoredAudio, 1)
        XCTAssertEqual(restoredVideo, 1)
        let duration = try await AVURLAsset(url: processed).load(.duration).seconds
        XCTAssertEqual(duration, 0.5, accuracy: 0.1)
    }
}
