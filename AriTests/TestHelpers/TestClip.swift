//
//  TestClip.swift
//  AriTests
//
//  Tiny real video and audio files for tests that need AVFoundation to read
//  something: an h264 mp4 of flat frames, a silent CAF tone, and a muxed
//  mp4 that carries both.
//

import XCTest
import AVFoundation
import CoreVideo

enum TestClip {

    /// `frames` flat grey frames at 24 fps, `side` pixels square.
    static func writeVideo(to url: URL, frames: Int, side: Int = 64) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: side, kCVPixelBufferHeightKey as String: side,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels) {
                memset(base, Int32(40 + (frame * 10) % 200), CVPixelBufferGetDataSize(pixels))
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
    }

    /// `seconds` of silence as a mono 8 kHz CAF.
    static func writeSilence(to url: URL, seconds: Double) throws {
        try? FileManager.default.removeItem(at: url)
        let frames = AVAudioFrameCount(8000 * seconds)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
    }   // `file` closes (and flushes) here

    /// A video-only mp4 plus an AAC soundtrack, muxed by re-encoding.
    static func writeVideoWithSound(to url: URL, frames: Int, scratch: URL) async throws {
        let video = scratch.appendingPathComponent("v-\(UUID().uuidString).mp4")
        let sound = scratch.appendingPathComponent("a-\(UUID().uuidString).caf")
        try await writeVideo(to: video, frames: frames)
        try writeSilence(to: sound, seconds: Double(frames) / 24)

        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let soundAsset = AVURLAsset(url: sound)
        let duration = try await videoAsset.load(.duration)
        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let soundTracks = try await soundAsset.loadTracks(withMediaType: .audio)
        let videoTrack = try XCTUnwrap(videoTracks.first)
        let soundTrack = try XCTUnwrap(soundTracks.first)
        let outVideo = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let outSound = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try outVideo.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoTrack, at: .zero)
        try outSound.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: soundTrack, at: .zero)

        try? FileManager.default.removeItem(at: url)
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetMediumQuality))
        try await export.export(to: url, as: .mp4)
    }
}
