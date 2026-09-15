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
        narrations: [UUID: URL] = [:],
        to destination: URL
    ) async throws -> URL {
        let cut = try await compose(storyboard, clips: clips, narrations: narrations)

        try? FileManager.default.removeItem(at: destination)
        guard let export = AVAssetExportSession(
            asset: cut.composition, presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw StoryboardError.exportFailed("couldn't create an export session")
        }
        try await export.export(to: destination, as: .mp4)
        return destination
    }

    /// The current cut, as something a player can play right now.
    ///
    /// Split out from `assemble` because watching the film and exporting it are
    /// different acts: a composition costs nothing to build and can be handed
    /// straight to `AVPlayer`, so the studio's player shows the film as it
    /// stands after every regenerated shot without anyone waiting on an export.
    /// The time ranges come back with it because the timeline needs to know
    /// which shot the playhead is inside, and recomputing that from durations
    /// would be the same arithmetic done twice.
    struct Cut {
        var composition: AVComposition
        /// Each included shot and where it sits in the cut, in order.
        var ranges: [(id: UUID, range: CMTimeRange)]
        var duration: CMTime
    }

    static func compose(
        _ storyboard: Storyboard,
        clips: [UUID: URL],
        narrations: [UUID: URL] = [:]
    ) async throws -> Cut {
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
        // Shots have sound now. Draw Things returns frames and nothing else, so
        // a video-only composition was right for as long as it was the only
        // generator — but Grok Imagine and Veo return a finished clip with an
        // audio track, and a cut built without one plays and exports silent.
        // Added lazily: a film with no sound anywhere should not carry an empty
        // audio track into its export.
        var audio: AVMutableCompositionTrack?
        var narration: AVMutableCompositionTrack?

        var cursor = CMTime.zero
        var ranges: [(id: UUID, range: CMTimeRange)] = []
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

            if let sound = try await asset.loadTracks(withMediaType: .audio).first {
                if audio == nil {
                    audio = composition.addMutableTrack(
                        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                // Clamped to the picture's length: a generated clip's audio can
                // run a few frames past its video, and letting it would push
                // every later shot out of sync with its own sound.
                let available = try await sound.load(.timeRange).duration
                try? audio?.insertTimeRange(
                    CMTimeRange(start: .zero, duration: CMTimeMinimum(duration, available)),
                    of: sound, at: cursor
                )
            } else if let audio {
                // A silent shot between two that have sound still has to take up
                // its own time, or everything after it plays early.
                audio.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: duration))
            }

            // The voice-over rides on its own track, above whatever the shot
            // already carries — a generated clip's own audio is atmosphere, and
            // replacing it with the narration would throw that away.
            if let spoken = narrations[segment.id],
               let line = try? await AVURLAsset(url: spoken).loadTracks(withMediaType: .audio).first {
                if narration == nil {
                    narration = composition.addMutableTrack(
                        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                // Clipped to the shot rather than allowed to run into the next
                // one: a line too long for its shot is the writer's problem to
                // see, not something to smear across the cut.
                let spokenLength = try await AVURLAsset(url: spoken).load(.duration)
                try? narration?.insertTimeRange(
                    CMTimeRange(start: .zero, duration: CMTimeMinimum(duration, spokenLength)),
                    of: line, at: cursor
                )
            }

            ranges.append((segment.id, CMTimeRange(start: cursor, duration: duration)))
            cursor = CMTimeAdd(cursor, duration)
        }

        return Cut(composition: composition, ranges: ranges, duration: cursor)
    }

    /// A poster frame from the middle of a clip, for the timeline.
    ///
    /// The middle rather than the first frame: generated clips very often open
    /// on the handed-over frame from the shot before, so a strip of first
    /// frames is a strip of the previous shots.
    static func posterFrame(of url: URL, maximumWidth: CGFloat = 320) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return nil }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumWidth, height: maximumWidth)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

        let middle = CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
        return try? await generator.image(at: middle).image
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
