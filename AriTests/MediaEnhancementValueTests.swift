//
//  MediaEnhancementValueTests.swift
//  AriTests
//
//  The words and limits around Apple's upscaler and frame interpolator, and
//  what each entry point says in the Simulator, where VideoToolbox's frame
//  processors do not exist.
//

import XCTest
import CoreGraphics
@testable import Ari

@MainActor
final class MediaEnhancementValueTests: XCTestCase {

    func testAvailabilityExplainsItself() {
        XCTAssertNil(MediaEnhancementAvailability.ready.explanation)
        XCTAssertEqual(MediaEnhancementAvailability.needsModel(fractionAvailable: 0).explanation,
                       "The upscaling model needs to download first.")
        XCTAssertEqual(MediaEnhancementAvailability.needsModel(fractionAvailable: 0.5).explanation,
                       "Downloading the upscaling model — 50%")
        XCTAssertTrue(MediaEnhancementAvailability.modelUnavailable.explanation?.contains("isn't serving") == true)
        XCTAssertEqual(MediaEnhancementAvailability.unavailable("because").explanation, "because")
    }

    func testOnlyReadyAndDownloadableStatesAreUsable() {
        XCTAssertTrue(MediaEnhancementAvailability.ready.isUsable)
        XCTAssertTrue(MediaEnhancementAvailability.needsModel(fractionAvailable: 0.5).isUsable)
        XCTAssertFalse(MediaEnhancementAvailability.modelUnavailable.isUsable)
        XCTAssertFalse(MediaEnhancementAvailability.unavailable("no").isUsable)
    }

    func testErrorsSayWhatWentWrong() {
        XCTAssertEqual(MediaEnhancementError.unsupported("detail").errorDescription, "detail")
        XCTAssertEqual(MediaEnhancementError.sessionFailed.errorDescription, "Couldn't start the video processor.")
        XCTAssertEqual(MediaEnhancementError.processingFailed("oops").errorDescription, "Processing failed: oops")
        XCTAssertEqual(MediaEnhancementError.noVideoTrack.errorDescription, "That file has no video track.")
        let big = MediaEnhancementError.frameTooLarge(width: 4000, height: 3000, maxWidth: 1920, maxHeight: 1080)
        XCTAssertTrue(big.errorDescription?.contains("4000×3000") == true)
        XCTAssertTrue(big.errorDescription?.contains("1920×1080") == true)
    }

    func testLimitsAreOrderedSensibly() {
        let video = MediaEnhancementLimits.upscaleMaxSize
        let still = MediaEnhancementLimits.upscaleMaxImageSize
        let interpolation = MediaEnhancementLimits.interpolateMaxSize
        XCTAssertLessThanOrEqual(video.width, still.width)
        XCTAssertLessThanOrEqual(video.height, still.height, "stills are allowed to be taller than video")
        XCTAssertGreaterThan(interpolation.width, still.width, "interpolation is far more permissive")
        XCTAssertGreaterThan(interpolation.height, still.height)
        XCTAssertGreaterThan(MediaEnhancementLimits.preferredScaleFactor, 1)
        if let first = MediaEnhancementLimits.upscaleScaleFactors.first {
            XCTAssertEqual(MediaEnhancementLimits.preferredScaleFactor, first)
        } else {
            XCTAssertEqual(MediaEnhancementLimits.preferredScaleFactor, 4, "the first revision offers only 4×")
        }
    }

    #if targetEnvironment(simulator)
    func testTheSimulatorSaysSoInsteadOfReturningNothing() async throws {
        let service = MediaEnhancementService.shared
        let image = try XCTUnwrap(FrameBytes.image(fromRGBA: [UInt8](repeating: 9, count: 16 * 4), width: 4, height: 4))
        let sentence = MediaEnhancementLimits.simulatorExplanation
        XCTAssertTrue(sentence.contains("Simulator"))

        XCTAssertEqual(MediaEnhancementService.upscaleAvailability(width: 4, height: 4, isVideo: false), .unavailable(sentence))
        XCTAssertEqual(MediaEnhancementService.interpolateAvailability(width: 4, height: 4), .unavailable(sentence))
        XCTAssertTrue(MediaEnhancementLimits.upscaleScaleFactors.isEmpty)

        func message(_ work: () async throws -> Void) async -> String? {
            do { try await work(); return nil } catch { return error.localizedDescription }
        }
        let upscale = await message { _ = try await service.upscale(image: image) }
        XCTAssertEqual(upscale, sentence)
        let download = await message { try await service.downloadUpscalingModel() }
        XCTAssertEqual(download, sentence)
        let interpolate = await message {
            _ = try await service.interpolate(videoAt: URL(fileURLWithPath: "/dev/null"),
                                              to: URL(fileURLWithPath: "/dev/null"), multiplier: 2)
        }
        XCTAssertEqual(interpolate, sentence)
    }
    #endif
}
