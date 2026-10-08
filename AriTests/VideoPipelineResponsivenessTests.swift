//
//  VideoPipelineResponsivenessTests.swift
//  AriTests
//
//  "What each tool does" froze the whole app on iPhone. The sheet starts its
//  film demo by itself when the denoiser is already downloaded, and the video
//  pipeline ran its frame loop — decode, planes, grain removal, re-encode — on
//  the main actor, holding the main thread for the length of the clip. This
//  runs the same pipeline over a real clip while a main-actor heartbeat ticks,
//  and fails if the heartbeat is ever starved for long.
//
//  Grain removal needs no model, so it runs in the simulator; it is also the
//  heaviest per-frame step that ran on the main thread.
//

import XCTest
import AVFoundation
import CoreVideo
@testable import Ari

@MainActor
final class VideoPipelineResponsivenessTests: XCTestCase {

    private let width = 320
    private let height = 180
    private let frames = 16

    /// The longest the main thread may go without running the heartbeat. A
    /// frame of grain removal alone takes longer than this in a debug build,
    /// so any frame processed on the main actor trips it.
    private let longestAllowedStall: TimeInterval = 0.5

    @available(*, deprecated)
    func testTheFrameLoopLeavesTheMainThreadFree() async throws {
        let source = try await writeNoisyClip()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("responsive-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }

        let heartbeat = Heartbeat()
        heartbeat.start()
        let started = Date()
        let output = try await VideoPipeline.shared.run(
            source: source, destination: destination, operations: [.degrain]
        )
        let elapsed = Date().timeIntervalSince(started)
        heartbeat.stop()

        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path), "no output clip")
        XCTAssertGreaterThan(heartbeat.ticks, 3, "the heartbeat never ran — the main actor was blocked throughout")
        XCTAssertLessThan(
            heartbeat.longestGap, longestAllowedStall,
            "the main thread stalled for \(heartbeat.longestGap)s of a \(elapsed)s run"
        )
    }

    /// Cancelling a run stops the frame loop rather than leaving it working
    /// in the background after the sheet has gone.
    @available(*, deprecated)
    func testCancellingStopsTheRun() async throws {
        let source = try await writeNoisyClip()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancel-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let run = Task { @MainActor in
            try await VideoPipeline.shared.run(source: source, destination: destination, operations: [.degrain])
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        run.cancel()
        do {
            _ = try await run.value
        } catch is CancellationError {
            // Expected.
        } catch {
            // AVFoundation may surface the interruption as its own error; any
            // way out is fine as long as it comes back.
        }
        XCTAssertNil(VideoPipeline.shared.progress, "the pipeline still reports progress after cancelling")
    }

    // MARK: Helpers

    /// Ticks on the main actor and remembers the longest wait between ticks.
    @MainActor
    private final class Heartbeat {
        private(set) var ticks = 0
        private(set) var longestGap: TimeInterval = 0
        private var task: Task<Void, Never>?

        func start() {
            var last = Date()
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    let now = Date()
                    guard let self else { return }
                    self.ticks += 1
                    self.longestGap = max(self.longestGap, now.timeIntervalSince(last))
                    last = now
                }
            }
        }

        func stop() { task?.cancel() }
    }

    @available(*, deprecated)
    private func writeNoisyClip() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("noisy-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: VideoPipeline.colorProperties,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        var seed: UInt64 = 0x5EED
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            let buffer = try XCTUnwrap(makeNoisyBuffer(seed: &seed))
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return url
    }

    private func makeNoisyBuffer(seed: inout UInt64) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let grain = Int((seed >> 59) & 0x1F) - 16
                let o = y * row + x * 4
                base[o] = UInt8(clamping: 60 + x / 4 + grain)
                base[o + 1] = UInt8(clamping: 110 + y / 3 + grain)
                base[o + 2] = UInt8(clamping: 190 - x / 5 + grain)
                base[o + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        FramePixels.tagAsRec709(buffer)
        return buffer
    }
}
