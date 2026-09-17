//
//  VideoPipelineColorTests.swift
//  AriTests
//
//  A clean-up pass must not change a clip's colour. Film clean-up once came
//  back tinted magenta; these check each step of the pipeline on its own.
//

import XCTest
import AVFoundation
import CoreVideo
@testable import Ari

@MainActor
final class VideoPipelineColorTests: XCTestCase {

    private let side = 96
    /// A colour away from grey, so a swapped or shifted channel shows.
    private let colour: (r: Int, g: Int, b: Int) = (190, 110, 60)

    func testAFrameSurvivesTheRoundTripThroughABuffer() throws {
        let buffer = try XCTUnwrap(makeBuffer())
        let image = try XCTUnwrap(FramePixels.image(from: buffer))
        let mean = meanColour(of: image)
        XCTAssertEqual(mean.r, Double(colour.r), accuracy: 2)
        XCTAssertEqual(mean.g, Double(colour.g), accuracy: 2)
        XCTAssertEqual(mean.b, Double(colour.b), accuracy: 2)

        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: side,
            kCVPixelBufferHeightKey as String: side,
        ] as CFDictionary, &pool)
        let back = try XCTUnwrap(FramePixels.buffer(from: image, pool: try XCTUnwrap(pool)))
        let again = meanColour(of: try XCTUnwrap(FramePixels.image(from: back)))
        XCTAssertEqual(again.r, mean.r, accuracy: 2)
        XCTAssertEqual(again.g, mean.g, accuracy: 2)
        XCTAssertEqual(again.b, mean.b, accuracy: 2)
    }

    func testPlanesRoundTripKeepTheColour() throws {
        let image = try XCTUnwrap(FramePixels.image(from: try XCTUnwrap(makeBuffer())))
        let planes = FramePixels.planes(from: image)
        let rebuilt = try XCTUnwrap(FramePixels.image(fromPlanes: planes, width: side, height: side))
        let before = meanColour(of: image), after = meanColour(of: rebuilt)
        XCTAssertEqual(after.r, before.r, accuracy: 2)
        XCTAssertEqual(after.g, before.g, accuracy: 2)
        XCTAssertEqual(after.b, before.b, accuracy: 2)
    }

    // The writer and reader here use the AVFoundation calls the app itself
    // uses; their macOS 27 replacements are not available on 26.
    @available(*, deprecated)
    func testGrainRemovalKeepsTheColour() async throws {
        let source = try await writeClip()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("degrain-\(UUID().uuidString).mp4")
        let output = try await VideoPipeline.shared.run(
            source: source, destination: destination, operations: [.degrain]
        )
        let before = try await meanColour(ofClip: source)
        let after = try await meanColour(ofClip: output)
        XCTAssertEqual(after.r, before.r, accuracy: 4, "red moved")
        XCTAssertEqual(after.g, before.g, accuracy: 4, "green moved")
        XCTAssertEqual(after.b, before.b, accuracy: 4, "blue moved")
    }

    // MARK: Helpers

    private func makeBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<side {
            for x in 0..<side {
                let o = y * row + x * 4
                base[o] = UInt8(colour.b); base[o + 1] = UInt8(colour.g)
                base[o + 2] = UInt8(colour.r); base[o + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        FramePixels.tagAsRec709(buffer)
        return buffer
    }

    @available(*, deprecated)
    private func writeClip() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("colour-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: side, AVVideoHeightKey: side,
            AVVideoColorPropertiesKey: VideoPipeline.colorProperties,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<12 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            let buffer = try XCTUnwrap(makeBuffer())
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return url
    }

    @available(*, deprecated)
    private func meanColour(ofClip url: URL) async throws -> (r: Double, g: Double, b: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        reader.startReading()
        var total = (r: 0.0, g: 0.0, b: 0.0), frames = 0.0
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample),
                  let image = FramePixels.image(from: buffer) else { continue }
            let mean = meanColour(of: image)
            total.r += mean.r; total.g += mean.g; total.b += mean.b; frames += 1
        }
        XCTAssertGreaterThan(frames, 0)
        return (total.r / frames, total.g / frames, total.b / frames)
    }

    private func meanColour(of image: CGImage) -> (r: Double, g: Double, b: Double) {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var r = 0.0, g = 0.0, b = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            r += Double(bytes[i]); g += Double(bytes[i + 1]); b += Double(bytes[i + 2])
        }
        let n = Double(width * height)
        return (r / n, g / n, b / n)
    }
}
