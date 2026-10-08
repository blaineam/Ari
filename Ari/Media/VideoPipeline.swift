//
//  VideoPipeline.swift
//  Ari
//
//  Running the enhancement tools over a whole video, in the right order.
//
//  Every model in Ari worked on a single picture, which is why de-interlacing
//  and colourising and upscaling were all image-only: nothing read frames,
//  applied something, and wrote them back. This is that missing piece, and
//  because a pipeline is a list of operations by construction, stacking comes
//  free with it.
//
//  Order is not the user's problem. De-interlacing has to come first, while the
//  original fields are still there to reason about; restoration before
//  upscaling, so the upscaler is given something clean to magnify rather than
//  magnifying the damage; interpolation last, so the invented frames are
//  interpolated between finished ones. The pipeline sorts whatever it is given.
//
//  Interpolation runs as a second pass over the finished file rather than
//  inside the frame loop. It needs pairs of frames and its own processor
//  session, and there is already a verified path for it — reusing that beats a
//  second implementation inside the loop that would have to be verified again.
//

import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import VideoToolbox

/// One thing the pipeline can do to a video.
enum VideoOperation: Identifiable, Hashable, Sendable {
    case deinterlace(FieldOrder)
    case degrain
    /// Any catalogued per-frame model — denoise, face restoration, upscaling.
    case model(String)
    case colorize
    case interpolate(multiplier: Int)

    var id: String {
        switch self {
        case .deinterlace(let order): return "deinterlace-\(order.rawValue)"
        case .degrain: return "degrain"
        case .model(let id): return "model-\(id)"
        case .colorize: return "colorize"
        case .interpolate(let multiplier): return "interpolate-\(multiplier)"
        }
    }

    var label: String {
        switch self {
        case .deinterlace(.topFieldFirst): return String(localized: "De-interlace (top field first)")
        case .deinterlace(.bottomFieldFirst): return String(localized: "De-interlace (bottom field first)")
        case .degrain: return String(localized: "Remove film grain")
        case .model(let id): return MediaModelCatalog.model(id: id)?.displayName ?? id
        case .colorize: return String(localized: "Add color")
        case .interpolate(let multiplier): return String(localized: "Interpolate ×\(multiplier)")
        }
    }

    /// Where this belongs in the running order. Lower runs first.
    ///
    /// The numbers are the argument: fields must be rebuilt before anything
    /// interprets the picture; damage must be removed before it is magnified;
    /// invented frames must come last so they are invented from finished ones.
    var stage: Int {
        switch self {
        case .deinterlace: return 0
        // Before the per-frame restorers: grain is what those would otherwise
        // spend their capacity on, and a denoiser that has already smeared the
        // grain into the picture leaves nothing for this to key on.
        case .degrain: return 1
        case .model(let id):
            switch MediaModelCatalog.model(id: id)?.role {
            case .denoise, .deblur, .restoreFaces: return 1
            case .upscale: return 3
            default: return 2
            }
        case .colorize: return 2
        case .interpolate: return 4
        }
    }

    /// True when this changes the number of frames rather than their contents,
    /// which is what makes it a separate pass.
    var isTemporal: Bool {
        if case .interpolate = self { return true }
        return false
    }
}

/// Puts a set of operations into the only order that makes sense.
func orderedForPipeline(_ operations: [VideoOperation]) -> [VideoOperation] {
    // Stable within a stage, so two restorers stay in the order they were
    // chosen — there is no principled ordering between them, and surprising
    // someone by reordering their own choices is worse than either order.
    operations.enumerated()
        .sorted { ($0.element.stage, $0.offset) < ($1.element.stage, $1.offset) }
        .map(\.element)
}

@MainActor
final class VideoPipeline: ObservableObject {

    static let shared = VideoPipeline()

    @Published private(set) var stage: String?
    @Published private(set) var progress: Double?
    /// Which pass of how many, so a three-operation job doesn't look like it
    /// restarts from zero twice.
    @Published private(set) var pass: (index: Int, total: Int)?
    /// Seconds left on the pass in flight, measured from the frames it has
    /// already done rather than guessed from the file's length.
    @Published private(set) var remaining: TimeInterval?

    /// Read by the frame loop, which runs off the main actor.
    private let cancelFlag = CancelFlag()
    /// Changes at the start and end of every run, so a progress report still
    /// in flight from a finished run can't put a bar back up.
    private var runToken = 0

    private init() {}

    func cancel() { cancelFlag.set(true) }

    /// Runs the operations over `source` and writes the result to `destination`.
    @discardableResult
    func run(
        source: URL,
        destination: URL,
        operations: [VideoOperation]
    ) async throws -> URL {
        cancelFlag.set(false)
        let ordered = orderedForPipeline(operations)
        guard !ordered.isEmpty else { return source }
        runToken += 1

        let perFrame = ordered.filter { !$0.isTemporal }
        let temporal = ordered.filter(\.isTemporal)

        defer { runToken += 1; stage = nil; progress = nil; pass = nil; remaining = nil }

        // Interpolation is its own pass; everything else shares one sweep over
        // the frames, so the count people see matches the work that happens.
        let passCount = (perFrame.isEmpty ? 0 : 1) + temporal.count
        var passIndex = 0

        var current = source
        if !perFrame.isEmpty {
            passIndex += 1
            pass = (passIndex, passCount)
            let intermediate = temporal.isEmpty
                ? destination
                : TempFileManager.shared.createTempURL(filename: "pipeline-pass1", ext: "mp4")
            current = try await applyPerFrame(perFrame, source: current, destination: intermediate)
        }

        for operation in temporal {
            guard case .interpolate(let multiplier) = operation else { continue }
            try Task.checkCancellation()
            passIndex += 1
            pass = (passIndex, passCount)
            progress = nil
            remaining = nil
            stage = operation.label
            current = try await MediaEnhancementService.shared.interpolate(
                videoAt: current, to: destination, multiplier: multiplier
            )
        }

        if current != destination {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: current, to: destination)
        }

        // Everything above rebuilds the picture, one frame at a time, into a
        // file that has never held anything but a video track. Put the rest of
        // the original back.
        try await Self.restoreSoundAndMetadata(from: source, onto: destination)
        return destination
    }

    // MARK: One pass over the frames

    /// What the frame loop tells the interface.
    enum FrameReport: Sendable {
        case stage(String)
        case progress(Double, remaining: TimeInterval?)
    }

    /// A flag both sides of the actor boundary can read.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    }

    /// Runs the per-frame operations, OFF the main actor.
    ///
    /// Decoding a frame, converting it to planes and back, de-interlacing and
    /// grain removal are synchronous work on every one of hundreds of frames.
    /// This loop used to run on the main actor, where it held the main thread
    /// for as long as the clip took — a ten-second clip at 960×540 is minutes
    /// of that on an iPhone, and the "What each tool does" showcase starts its
    /// film demo by itself when the model is already downloaded, so opening
    /// the sheet locked up the whole app. Only the progress crosses back now.
    private func applyPerFrame(
        _ operations: [VideoOperation],
        source: URL,
        destination: URL
    ) async throws -> URL {
        let flag = cancelFlag
        let token = runToken
        let report: @Sendable (FrameReport) -> Void = { [weak self] update in
            Task { @MainActor in self?.receive(update, token: token) }
        }
        let work = Task.detached(priority: .userInitiated) {
            try await VideoPipeline.processFrames(
                operations, source: source, destination: destination, cancel: flag, report: report
            )
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func receive(_ update: FrameReport, token: Int) {
        guard token == runToken else { return }
        switch update {
        case .stage(let label):
            if stage != label { stage = label }
        case .progress(let done, let left):
            progress = done
            remaining = left
        }
    }

    nonisolated private static func processFrames(
        _ operations: [VideoOperation],
        source: URL,
        destination: URL,
        cancel: CancelFlag,
        report: @escaping @Sendable (FrameReport) -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaEnhancementError.noVideoTrack
        }
        let nominalRate = try await track.load(.nominalFrameRate)
        let rate = Double(nominalRate > 0 ? nominalRate : 30)
        let transform = (try? await track.load(.preferredTransform)) ?? .identity

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        reader.startReading()

        let passStartedAt = Date()
        var lastReportedAt = Date.distantPast
        var lastStage: String?

        // Prepared lazily: an upscaling step changes the frame size, and the
        // writer has to be told the real one. Waiting for the first finished
        // frame is how it finds out without guessing.
        var writer: AVAssetWriter?
        var input: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var index = 0

        let total = try? await asset.load(.duration).seconds
        let expectedFrames = max(1, Int((total ?? 1) * rate))

        // De-interlacing wants the frames either side, so a small window of
        // originals is kept alongside the one being written.
        var window: [[Float]] = []
        var windowSize = (0, 0)
        let needsNeighbours = operations.contains {
            switch $0 {
            case .deinterlace, .degrain: return true
            default: return false
            }
        }

        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if cancel.isSet { break }
            guard let buffer = CMSampleBufferGetImageBuffer(sample),
                  let image = FramePixels.image(from: buffer) else { continue }

            var working = image
            if needsNeighbours {
                let planes = FramePixels.planes(from: image)
                window.append(planes)
                windowSize = (image.width, image.height)
                if window.count > 3 { window.removeFirst() }
            }

            for operation in operations {
                try Task.checkCancellation()
                let label = operation.label
                if label != lastStage {
                    lastStage = label
                    report(.stage(label))
                }
                working = try await apply(
                    operation, to: working, window: window, windowSize: windowSize
                )
            }

            if writer == nil {
                let prepared = try makeWriter(
                    destination: destination, width: working.width, height: working.height, transform: transform
                )
                writer = prepared.writer
                input = prepared.input
                adaptor = prepared.adaptor
                prepared.writer.startWriting()
                prepared.writer.startSession(atSourceTime: .zero)
            }
            guard let input, let adaptor, let pool = adaptor.pixelBufferPool,
                  let outBuffer = FramePixels.buffer(from: working, pool: pool) else { continue }

            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let time = CMTime(
                value: CMTimeValue(Double(index) / rate * 600), timescale: 600
            )
            adaptor.append(outBuffer, withPresentationTime: time)
            index += 1
            let done = min(1, Double(index) / Double(expectedFrames))
            // Measured, not modelled: how long the frames so far took, scaled by
            // how many are left. The first few frames include model loading, so
            // it settles down rather than being right immediately — which is
            // still better than a spinner that promises nothing at all.
            var left: TimeInterval?
            if done > 0.02 {
                let elapsed = Date().timeIntervalSince(passStartedAt)
                left = elapsed / done - elapsed
            }
            // A few times a second is plenty for a bar, and it keeps the main
            // actor's queue from filling with one hop per frame.
            if Date().timeIntervalSince(lastReportedAt) > 0.1 || done >= 1 {
                lastReportedAt = Date()
                report(.progress(done, remaining: left))
            }
        }

        guard let writer, let input else {
            throw MediaEnhancementError.processingFailed("the clip had no readable frames")
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error {
            throw MediaEnhancementError.processingFailed(error.localizedDescription)
        }
        return destination
    }

    nonisolated private static func apply(
        _ operation: VideoOperation,
        to image: CGImage,
        window: [[Float]],
        windowSize: (Int, Int)
    ) async throws -> CGImage {
        switch operation {
        case .deinterlace(let order):
            // The middle of the window is the frame being rebuilt; the ones
            // either side are what make the temporal half of the decision
            // possible at all.
            guard window.count >= 2 else { return image }
            let middle = window.count >= 3 ? window[1] : window[0]
            let previous = window.count >= 3 ? window[0] : nil
            let next = window.count >= 3 ? window[2] : window.last
            let rebuilt = Deinterlacer.deinterlaceFrame(
                current: middle, previous: previous, next: next,
                width: windowSize.0, height: windowSize.1,
                keepEvenRows: order == .topFieldFirst
            )
            return FramePixels.image(
                fromPlanes: rebuilt, width: windowSize.0, height: windowSize.1
            ) ?? image

        case .degrain:
            // Grain is the one kind of noise that is genuinely easier to remove
            // from moving pictures than from stills: it is uncorrelated frame to
            // frame while the picture underneath is not, so three frames of the
            // same scene disagree about the grain and agree about everything
            // else. A per-frame denoiser cannot use that and has to guess which
            // detail is grain; this does not have to guess.
            guard window.count >= 3 else { return image }
            let rebuilt = degrain(
                previous: window[0], current: window[1], next: window[2],
                width: windowSize.0, height: windowSize.1
            )
            return FramePixels.image(
                fromPlanes: rebuilt, width: windowSize.0, height: windowSize.1
            ) ?? image

        case .model(let id):
            guard let descriptor = MediaModelCatalog.model(id: id) else { return image }
            return try await MediaEnhancementService.shared.run(descriptor, on: image)

        case .colorize:
            return try await MediaEnhancementService.shared.run(
                MediaModelCatalog.colorizer, on: image
            )

        case .interpolate:
            return image  // handled as its own pass
        }
    }

    /// Temporal median of three frames, applied only where they agree.
    ///
    /// The median of three is the right estimator rather than the mean: grain is
    /// a symmetric outlier, and a mean is dragged towards whichever frame has
    /// the brightest speck. The agreement test is what keeps it from ghosting —
    /// where the three frames differ by more than grain plausibly explains,
    /// something in the picture moved, and the current frame is kept untouched
    /// rather than blended with where that thing used to be.
    ///
    /// The threshold is deliberately generous. Under-cleaning a moving edge is
    /// invisible; over-cleaning it leaves a trail behind everything that moves,
    /// which is the artefact people recognise instantly as "processed".
    nonisolated static func degrain(
        previous: [Float], current: [Float], next: [Float], width: Int, height: Int
    ) -> [Float] {
        let count = min(current.count, min(previous.count, next.count))
        guard count > 0 else { return current }

        // Grain amplitude, measured from this frame rather than assumed: the
        // median absolute frame-to-frame difference is grain plus a little
        // motion, and the median is what stops the motion half dominating it.
        var differences = [Float](repeating: 0, count: count)
        for index in 0..<count {
            differences[index] = abs(current[index] - previous[index])
        }
        let sorted = differences.sorted()
        let typical = sorted[count / 2]
        // Two and a half times the typical disagreement: below it the frames are
        // arguing about grain, above it about content.
        let threshold = max(0.004, typical * 2.5)

        var output = current
        for index in 0..<count {
            let a = previous[index], b = current[index], c = next[index]
            // Average the neighbours that agree with this pixel, and ignore the
            // ones that don't. A median of three only gets grain down by about a
            // quarter — that is all a median of three can do — while averaging
            // three agreeing samples gets it down by about two fifths, and the
            // agreement test is what makes averaging safe: a neighbour showing
            // something that moved never gets into the sum.
            var total = b
            var samples: Float = 1
            if abs(a - b) <= threshold { total += a; samples += 1 }
            if abs(c - b) <= threshold { total += c; samples += 1 }
            output[index] = total / samples
        }
        return output
    }

    /// Puts the original soundtrack and metadata back onto a processed file.
    ///
    /// The pipeline writes pictures: it reads video samples, rebuilds them and
    /// writes them out, and an `AVAssetWriter` given one video input produces a
    /// file with one video track and nothing else. So a home movie came back
    /// silent, stripped of its creation date and camera information — which for
    /// the job people actually bring a home movie to this for is not a
    /// restoration at all.
    ///
    /// Done as a pass-through export rather than a re-encode: the audio is
    /// copied sample for sample and the rebuilt video is not touched a second
    /// time. If the original has no audio, there is nothing to do and the file
    /// is left exactly as written.
    static func restoreSoundAndMetadata(from original: URL, onto processed: URL) async throws {
        let source = AVURLAsset(url: original)
        let audioTracks = (try? await source.loadTracks(withMediaType: .audio)) ?? []
        let metadata = (try? await source.load(.metadata)) ?? []
        guard !audioTracks.isEmpty || !metadata.isEmpty else { return }

        let result = AVURLAsset(url: processed)
        guard let videoTrack = try await result.loadTracks(withMediaType: .video).first else { return }

        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { return }

        let processedDuration = try await result.load(.duration)
        try video.insertTimeRange(
            CMTimeRange(start: .zero, duration: processedDuration), of: videoTrack, at: .zero
        )
        video.preferredTransform = try await videoTrack.load(.preferredTransform)

        // Interpolation changes the frame count but not the running time, so the
        // soundtrack still lines up. Clamping to the shorter of the two is
        // insurance against a codec rounding the last frame rather than a real
        // expectation that they differ.
        for track in audioTracks {
            guard let audio = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }
            let available = (try await track.load(.timeRange)).duration
            let span = CMTimeMinimum(processedDuration, available)
            try? audio.insertTimeRange(
                CMTimeRange(start: .zero, duration: span), of: track, at: .zero
            )
        }

        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ) else { return }
        export.metadata = metadata

        let muxed = TempFileManager.shared.createTempURL(filename: "pipeline-muxed", ext: "mp4")
        try? FileManager.default.removeItem(at: muxed)
        try await export.export(to: muxed, as: .mp4)

        try? FileManager.default.removeItem(at: processed)
        try FileManager.default.moveItem(at: muxed, to: processed)
    }

    nonisolated static let colorProperties: [String: String] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    nonisolated private static func makeWriter(
        destination: URL, width: Int, height: Int, transform: CGAffineTransform = .identity
    ) throws -> (writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // Stated, not left to the encoder. Untagged, the RGB frames were
            // converted to YUV with one matrix and read back with another,
            // so every pass moved the colour — green and blue up by a tenth
            // on a warm test frame, compounding pass after pass into the tint
            // that made film clean-up look magenta.
            AVVideoColorPropertiesKey: Self.colorProperties,
        ])
        // The track's rotation, carried over. A phone records landscape pixels
        // with a quarter-turn in the track's transform, so a writer that leaves
        // this at identity turns every portrait clip on its side — the same
        // mistake as ignoring a photograph's EXIF orientation, in the place it
        // is easiest not to notice.
        input.transform = transform
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        return (writer, input, adaptor)
    }
}

// MARK: - Frame conversion

/// Moving one frame between the representations the tools want.
enum FramePixels {

    /// The frame's numbers as they are, in device RGB.
    ///
    /// Not through VideoToolbox: that honours the buffer's colour tags and
    /// returns a colour-managed image, so every later draw into another space
    /// converted it — and each pass through the pipeline brightened the clip
    /// and pushed it towards magenta. Inside the pipeline a frame is only
    /// numbers; the tags matter to the encoder alone.
    static func image(from buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
            return image
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        return CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )?.makeImage()
    }

    /// Planar RGB in 0…1 — what the de-interlacer reads.
    static func planes(from image: CGImage) -> [Float] {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var out = [Float](repeating: 0, count: width * height * 3)
        let plane = width * height
        for index in 0..<plane {
            out[index] = Float(rgba[index * 4]) / 255
            out[plane + index] = Float(rgba[index * 4 + 1]) / 255
            out[2 * plane + index] = Float(rgba[index * 4 + 2]) / 255
        }
        return out
    }

    static func image(fromPlanes planes: [Float], width: Int, height: Int) -> CGImage? {
        let plane = width * height
        guard planes.count >= plane * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: plane * 4)
        for index in 0..<plane {
            for channel in 0..<3 {
                let value = planes[channel * plane + index]
                rgba[index * 4 + channel] = UInt8(max(0, min(255, value * 255)))
            }
        }
        return CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    }

    /// Marks a frame as Rec. 709, matching `VideoPipeline.colorProperties`.
    static func tagAsRec709(_ buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    static func buffer(from image: CGImage, pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
                == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        tagAsRec709(buffer)
        // Device RGB, the space `image(from:)` gives every frame, so drawing
        // copies the numbers rather than converting them.
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(
            image,
            in: CGRect(x: 0, y: 0, width: context.width, height: context.height)
        )
        return buffer
    }
}
