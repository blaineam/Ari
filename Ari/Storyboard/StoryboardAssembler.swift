//
//  StoryboardAssembler.swift
//  Ari
//
//  Joining the shots into one film, and taking the frame that carries over.
//

import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum StoryboardError: LocalizedError {
    case nothingToAssemble
    case segmentUnreadable(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .nothingToAssemble:
            return "No shots have been generated yet."
        case .segmentUnreadable(let name):
            return "Couldn't read the clip for \(name)."
        case .exportFailed(let detail):
            return "Couldn't write the film: \(detail)"
        }
    }
}

enum StoryboardAssembler {

    /// Joins every ready shot, in order, into one file.
    ///
    /// Shots that haven't been generated are skipped rather than treated as an
    /// error: assembling a partial film is how someone watches what they have
    /// so far and decides what to fix next, which is the entire point of
    /// keeping the shots separate.
    static func assemble(
        _ storyboard: Storyboard,
        clips: [UUID: URL],
        to destination: URL
    ) async throws -> URL {
        let ordered = storyboard.segments.compactMap { segment -> (StoryboardSegment, URL)? in
            guard segment.isReady, let url = clips[segment.id] else { return nil }
            return (segment, url)
        }
        guard !ordered.isEmpty else { throw StoryboardError.nothingToAssemble }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw StoryboardError.exportFailed("couldn't create a video track")
        }

        var cursor = CMTime.zero
        for (segment, url) in ordered {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw StoryboardError.segmentUnreadable(segment.description)
            }
            let duration = try await asset.load(.duration)
            try track.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: source, at: cursor
            )
            // The first shot's orientation applies to the film; a later shot
            // that disagrees would otherwise be silently rotated.
            if cursor == .zero {
                track.preferredTransform = try await source.load(.preferredTransform)
            }
            cursor = CMTimeAdd(cursor, duration)
        }

        try? FileManager.default.removeItem(at: destination)
        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw StoryboardError.exportFailed("couldn't create an export session")
        }
        try await export.export(to: destination, as: .mp4)
        return destination
    }

    /// The last frame of a clip, for handing to the next shot as its opening
    /// frame — what makes a sequence read as one film.
    ///
    /// Asks for the frame at the very end and accepts whatever the decoder
    /// gives back: an exact seek to the final presentation time often lands
    /// past the last sample and returns nothing at all.
    static func lastFrame(of url: URL) async throws -> CGImage? {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { return nil }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = .zero

        let target = CMTimeSubtract(duration, CMTime(value: 1, timescale: 600))
        return try? await generator.image(at: target).image
    }

    /// Writes a frame out as PNG, for handing to the generator.
    static func write(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw StoryboardError.exportFailed("couldn't encode the frame")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StoryboardError.exportFailed("couldn't write the frame")
        }
    }
}
