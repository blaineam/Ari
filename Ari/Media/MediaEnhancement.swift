//
//  MediaEnhancement.swift
//  Ari
//
//  Upscaling and frame interpolation, done by the system rather than by a model
//  Ari ships.
//
//  macOS 26 and iOS 26 carry `VTFrameProcessor`, which does super-resolution and
//  frame-rate conversion on the Neural Engine. That removes the whole apparatus
//  a bundled model would need — no weights in the app, no licence to honour, no
//  download manager, no conversion to Core ML. The one model involved is
//  Apple's, and the framework fetches it on first use; all Ari does is ask and
//  report how far along it is.
//
//  The limits below are the framework's, read from the SDK rather than assumed:
//  super-resolution offers a single scale factor and refuses frames past a
//  fixed size, and it is better to say so before a long job than to fail in the
//  middle of one.
//

import Foundation
import AVFoundation
import CoreImage
import CoreVideo
import VideoToolbox

// MARK: - What the machine can do

enum MediaEnhancementAvailability: Equatable {
    /// Ready to run now.
    case ready
    /// Supported, but Apple's model has to come down first.
    case needsModel(fractionAvailable: Float)
    /// The framework offers it and the configuration is legal, but the asset
    /// catalog has no model to give — `isSupported` being true is not a promise
    /// that the weights exist for this OS build.
    case modelUnavailable
    /// Not possible here, with a reason worth showing someone.
    case unavailable(String)

    var isUsable: Bool { self != .unavailable("") && !isUnavailable }

    var isUnavailable: Bool {
        switch self {
        case .unavailable, .modelUnavailable: return true
        case .ready, .needsModel: return false
        }
    }

    var explanation: String? {
        switch self {
        case .ready:
            return nil
        case .needsModel(let fraction):
            return fraction > 0
                ? "Downloading the upscaling model — \(Int(fraction * 100))%"
                : "The upscaling model needs to download first."
        case .modelUnavailable:
            return "This version of macOS isn't serving Apple's upscaling model yet."
        case .unavailable(let reason):
            return reason
        }
    }
}

enum MediaEnhancementError: LocalizedError {
    case unsupported(String)
    case frameTooLarge(width: Int, height: Int, maxWidth: Int, maxHeight: Int)
    case sessionFailed
    case processingFailed(String)
    case noVideoTrack

    var errorDescription: String? {
        switch self {
        case .unsupported(let detail):
            return detail
        case .frameTooLarge(let width, let height, let maxWidth, let maxHeight):
            return "\(width)×\(height) is past what the upscaler accepts "
                + "(\(maxWidth)×\(maxHeight)). Generate smaller and upscale after."
        case .sessionFailed:
            return "Couldn't start the video processor."
        case .processingFailed(let detail):
            return "Processing failed: \(detail)"
        case .noVideoTrack:
            return "That file has no video track."
        }
    }
}

// MARK: - Limits

/// The framework's own bounds, kept in one place so a caller can check before
/// committing to a long job rather than discovering them part-way through.
enum MediaEnhancementLimits {

    /// Super-resolution input ceilings, from the VideoToolbox headers.
    static var upscaleMaxSize: (width: Int, height: Int) {
        #if os(macOS)
        return (1920, 1080)
        #else
        return (1440, 1080)
        #endif
    }

    /// Stills are allowed to be taller than video.
    static var upscaleMaxImageSize: (width: Int, height: Int) {
        #if os(macOS)
        return (1920, 1920)
        #else
        return (1440, 1920)
        #endif
    }

    /// Frame-rate conversion is far more permissive — it runs on optical flow
    /// rather than a super-resolution model.
    static var interpolateMaxSize: (width: Int, height: Int) {
        #if os(macOS)
        return (8192, 4320)
        #else
        return (4096, 2160)
        #endif
    }

    /// The scale factors this machine offers. Measured rather than assumed:
    /// only 4× is available in the first revision, and asking for 2× is
    /// refused outright.
    static var upscaleScaleFactors: [Int] {
        #if targetEnvironment(simulator)
        return []
        #else
        guard VTSuperResolutionScalerConfiguration.isSupported else { return [] }
        return VTSuperResolutionScalerConfiguration.supportedScaleFactors
        #endif
    }

    static var preferredScaleFactor: Int { upscaleScaleFactors.first ?? 4 }

    /// Why none of this works in the simulator.
    ///
    /// `VTFrameProcessor` is device-only, and not in the usual sense of running
    /// slowly or falling back: the symbols are absent from the simulator SDK
    /// entirely, so every use of them has to be compiled out rather than merely
    /// guarded at run time. Saying so plainly beats a silent nil — someone
    /// testing upscaling on a simulator should learn that in a sentence rather
    /// than from an empty result.
    static let simulatorExplanation =
        "Apple's upscaler and frame interpolator only exist on a real device, not in the Simulator."
}

// MARK: - Service

/// Runs the system's video processors and reports progress while it does.
@MainActor
final class MediaEnhancementService: ObservableObject {

    static let shared = MediaEnhancementService()

    /// 0…1 through the current job, or nil when nothing is running.
    @Published private(set) var progress: Double?
    /// What it is doing, for a status line.
    @Published private(set) var stage: String?
    /// How much of Apple's upscaling model is on this machine.
    @Published private(set) var modelFraction: Float = 0

    /// Set once the asset catalog has refused to supply the model, so the UI
    /// stops offering an upscale that cannot run. Deliberately not persisted —
    /// a later OS build may start serving it.
    private nonisolated(unsafe) static var modelKnownUnavailable = false

    private init() {}

    // MARK: Availability

    /// Whether a frame of this size can be upscaled, and whether the model is
    /// here yet.
    nonisolated static func upscaleAvailability(
        width: Int,
        height: Int,
        isVideo: Bool
    ) -> MediaEnhancementAvailability {
        #if targetEnvironment(simulator)
        return .unavailable(MediaEnhancementLimits.simulatorExplanation)
        #else
        guard VTSuperResolutionScalerConfiguration.isSupported else {
            return .unavailable("This Mac's upscaler isn't available.")
        }
        let limit = isVideo
            ? MediaEnhancementLimits.upscaleMaxSize
            : MediaEnhancementLimits.upscaleMaxImageSize
        guard width <= limit.width, height <= limit.height else {
            return .unavailable(
                "\(width)×\(height) is past the upscaler's limit of \(limit.width)×\(limit.height)."
            )
        }
        guard let configuration = makeUpscaleConfiguration(
            width: width, height: height, isVideo: isVideo
        ) else {
            return .unavailable("The upscaler refused \(width)×\(height).")
        }
        switch configuration.configurationModelStatus {
        case .ready:
            return .ready
        case .downloading, .downloadRequired:
            if modelKnownUnavailable { return .modelUnavailable }
            return .needsModel(fractionAvailable: configuration.configurationModelPercentageAvailable)
        @unknown default:
            return .ready
        }
        #endif
    }

    nonisolated static func interpolateAvailability(width: Int, height: Int) -> MediaEnhancementAvailability {
        #if targetEnvironment(simulator)
        return .unavailable(MediaEnhancementLimits.simulatorExplanation)
        #else
        guard VTFrameRateConversionConfiguration.isSupported else {
            return .unavailable("Frame interpolation isn't available on this Mac.")
        }
        let limit = MediaEnhancementLimits.interpolateMaxSize
        guard width <= limit.width, height <= limit.height else {
            return .unavailable(
                "\(width)×\(height) is past the interpolator's limit of \(limit.width)×\(limit.height)."
            )
        }
        return .ready
        #endif
    }

    #if !targetEnvironment(simulator)
    private nonisolated static func makeUpscaleConfiguration(
        width: Int,
        height: Int,
        isVideo: Bool
    ) -> VTSuperResolutionScalerConfiguration? {
        VTSuperResolutionScalerConfiguration(
            frameWidth: width,
            frameHeight: height,
            scaleFactor: MediaEnhancementLimits.preferredScaleFactor,
            inputType: isVideo ? .video : .image,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        )
    }
    #endif

    // MARK: Apple's model

    /// Asks the framework for the upscaling model and follows it down.
    ///
    /// The status goes back to `downloadRequired` if a download fails, so a
    /// caller that wants certainty should check availability again afterwards
    /// rather than trusting the absence of an error.
    func downloadUpscalingModel(width: Int = 1280, height: Int = 704, isVideo: Bool = true) async throws {
        #if targetEnvironment(simulator)
        throw MediaEnhancementError.unsupported(MediaEnhancementLimits.simulatorExplanation)
        #else
        guard let configuration = Self.makeUpscaleConfiguration(
            width: width, height: height, isVideo: isVideo
        ) else {
            throw MediaEnhancementError.unsupported("The upscaler refused \(width)×\(height).")
        }
        guard configuration.configurationModelStatus != .ready else {
            modelFraction = 1
            return
        }

        stage = String(localized: "Fetching the upscaling model")
        modelFraction = configuration.configurationModelPercentageAvailable
        defer { stage = nil }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                configuration.downloadConfigurationModel { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            // The catalog answers with no URL for a model it isn't serving, and
            // the framework reports that as a download failure rather than as
            // "there is nothing to download". Remember it either way: retrying
            // produces the same answer immediately.
            Self.modelKnownUnavailable = true
            throw MediaEnhancementError.unsupported(
                MediaEnhancementAvailability.modelUnavailable.explanation ?? "No upscaling model."
            )
        }
        modelFraction = configuration.configurationModelPercentageAvailable
        if configuration.configurationModelStatus != .ready {
            Self.modelKnownUnavailable = true
        }
        #endif
    }

    // MARK: Stills

    /// Upscales an image with whatever this machine can actually do.
    ///
    /// Apple's processor first when its model is present, because it needs no
    /// download and no tiling. When the asset catalog has nothing to give — and
    /// on the machine this was written on it does not — Real-ESRGAN through
    /// Core ML does the same job for a 31 MB download.
    func upscaleUsingBestAvailable(
        image: CGImage,
        preferring descriptor: MediaModel = MediaModelCatalog.realESRGANx4
    ) async throws -> CGImage {
        let system = Self.upscaleAvailability(
            width: image.width, height: image.height, isVideo: false
        )
        if case .ready = system {
            return try await upscale(image: image)
        }

        stage = String(localized: "Upscaling")
        progress = 0
        defer { stage = nil; progress = nil }

        return try await run(descriptor, on: image)
    }

    /// Runs any catalogued image model over a picture, fetching it first if
    /// this is its first use.
    func run(_ descriptor: MediaModel, on image: CGImage) async throws -> CGImage {
        stage = descriptor.role.label
        progress = 0
        defer { stage = nil; progress = nil }

        // Damage repair is two steps, not one — find the damage, then fill it
        // — and it needs the whole picture to find it. See PhotoRestorer.
        if descriptor.role == .repairDamage {
            let restorer = try await PhotoRestorer.make(descriptor)
            let (repaired, _) = try await restorer.restore(image)
            progress = 1
            return repaired
        }

        // Colour is its own shape of model — one channel in, two out, and it
        // must see the whole picture rather than a tile. See Colorizer.
        if descriptor.role == .colorize {
            let colorizer = try await Colorizer.make(descriptor)
            let result = try await colorizer.colorize(image)
            progress = 1
            return result
        }

        let processor = try await CoreMLImageProcessor.make(descriptor)
        // One report per tile; coalesced so a many-tile picture doesn't
        // redraw every view watching the service on each one.
        let reporter = ThrottledProgress { [weak self] fraction in
            Task { @MainActor in self?.progress = fraction }
        }
        let report: @Sendable (Double) -> Void = { reporter.report($0) }
        return try await processor.process(image, progress: report)
    }

    /// Upscales one image through Apple's processor specifically.
    func upscale(image: CGImage) async throws -> CGImage {
        #if targetEnvironment(simulator)
        throw MediaEnhancementError.unsupported(MediaEnhancementLimits.simulatorExplanation)
        #else
        let width = image.width, height = image.height
        switch Self.upscaleAvailability(width: width, height: height, isVideo: false) {
        case .unavailable(let reason):
            throw MediaEnhancementError.unsupported(reason)
        case .modelUnavailable:
            throw MediaEnhancementError.unsupported(
                MediaEnhancementAvailability.modelUnavailable.explanation ?? "No upscaling model."
            )
        case .needsModel:
            try await downloadUpscalingModel(width: width, height: height, isVideo: false)
        case .ready:
            break
        }

        guard let configuration = Self.makeUpscaleConfiguration(
            width: width, height: height, isVideo: false
        ) else {
            throw MediaEnhancementError.unsupported("The upscaler refused \(width)×\(height).")
        }

        stage = String(localized: "Upscaling")
        progress = 0
        defer { stage = nil; progress = nil }

        let processor = VTFrameProcessor()
        guard (try? processor.startSession(configuration: configuration)) != nil else {
            throw MediaEnhancementError.sessionFailed
        }
        defer { processor.endSession() }

        let scale = MediaEnhancementLimits.preferredScaleFactor
        guard let source = Self.pixelBuffer(from: image, attributes: configuration.sourcePixelBufferAttributes),
              let destination = Self.pixelBuffer(
                width: width * scale,
                height: height * scale,
                attributes: configuration.destinationPixelBufferAttributes
              ),
              let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: .zero),
              let parameters = VTSuperResolutionScalerParameters(
                sourceFrame: sourceFrame,
                previousFrame: nil,
                previousOutputFrame: nil,
                opticalFlow: nil,
                submissionMode: .random,
                destinationFrame: destinationFrame
              )
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the frames")
        }

        try await processor.process(parameters: parameters)
        progress = 1

        guard let output = Self.cgImage(from: destination) else {
            throw MediaEnhancementError.processingFailed("couldn't read the result back")
        }
        return output
        #endif
    }

    // MARK: Video

    /// Raises a clip's frame rate by inserting interpolated frames between the
    /// ones that exist.
    ///
    /// This is the piece that makes a short generated clip watchable: Wan
    /// produces 33 frames, and at 8 fps that is four seconds of visible
    /// stepping. Interpolating 4× turns it into 32 fps of the same four
    /// seconds. The frames come from optical flow, so nothing is invented that
    /// the two neighbours don't already imply.
    @discardableResult
    func interpolate(
        videoAt source: URL,
        to destination: URL,
        multiplier: Int
    ) async throws -> URL {
        #if targetEnvironment(simulator)
        throw MediaEnhancementError.unsupported(MediaEnhancementLimits.simulatorExplanation)
        #else
        guard multiplier > 1 else { return source }

        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaEnhancementError.noVideoTrack
        }
        let size = try await track.load(.naturalSize)
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        let sourceRate = try await track.load(.nominalFrameRate)

        if case .unavailable(let reason) = Self.interpolateAvailability(width: width, height: height) {
            throw MediaEnhancementError.unsupported(reason)
        }
        guard let configuration = VTFrameRateConversionConfiguration(
            frameWidth: width,
            frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTFrameRateConversionConfiguration.defaultRevision
        ) else {
            throw MediaEnhancementError.unsupported("The interpolator refused \(width)×\(height).")
        }

        stage = String(localized: "Reading frames")
        progress = 0
        defer { stage = nil; progress = nil }

        let frames = try await Self.readFrames(track: track, asset: asset, configuration: configuration)
        guard frames.count > 1 else {
            throw MediaEnhancementError.processingFailed("the clip has only one frame")
        }

        let processor = VTFrameProcessor()
        guard (try? processor.startSession(configuration: configuration)) != nil else {
            throw MediaEnhancementError.sessionFailed
        }
        defer { processor.endSession() }

        // Phases between each pair: 4× means thirds… no, quarters at 1/4, 2/4, 3/4.
        let phases = (1..<multiplier).map { Float($0) / Float(multiplier) }
        let outputRate = max(1, Double(sourceRate)) * Double(multiplier)
        let timescale: CMTimeScale = 600
        let writer = try Self.makeWriter(destination: destination, width: width, height: height)
        guard let input = writer.inputs.first else {
            throw MediaEnhancementError.processingFailed("no writer input")
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: configuration.sourcePixelBufferAttributes
        )
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        stage = String(localized: "Interpolating")
        var outputIndex = 0
        func append(_ buffer: CVPixelBuffer) async {
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let time = CMTime(
                value: CMTimeValue(Double(outputIndex) / outputRate * Double(timescale)),
                timescale: timescale
            )
            adaptor.append(buffer, withPresentationTime: time)
            outputIndex += 1
        }

        for index in 0..<(frames.count - 1) {
            try Task.checkCancellation()
            await append(frames[index])

            let sourceFrame = VTFrameProcessorFrame(
                buffer: frames[index],
                presentationTimeStamp: CMTime(value: CMTimeValue(index * 600), timescale: timescale)
            )
            let nextFrame = VTFrameProcessorFrame(
                buffer: frames[index + 1],
                presentationTimeStamp: CMTime(value: CMTimeValue((index + 1) * 600), timescale: timescale)
            )
            var destinations: [VTFrameProcessorFrame] = []
            for phase in phases {
                guard let buffer = Self.pixelBuffer(
                    width: width, height: height,
                    attributes: configuration.destinationPixelBufferAttributes
                ),
                let frame = VTFrameProcessorFrame(
                    buffer: buffer,
                    presentationTimeStamp: CMTime(
                        value: CMTimeValue(Double(index) * 600 + Double(phase) * 600),
                        timescale: timescale
                    )
                ) else { continue }
                destinations.append(frame)
            }

            if let sourceFrame, let nextFrame, destinations.count == phases.count,
               let parameters = VTFrameRateConversionParameters(
                sourceFrame: sourceFrame,
                nextFrame: nextFrame,
                opticalFlow: nil,
                interpolationPhase: phases,
                submissionMode: .sequential,
                destinationFrames: destinations
               ) {
                try await processor.process(parameters: parameters)
                for frame in destinations { await append(frame.buffer) }
            }

            progress = Double(index + 1) / Double(frames.count - 1)
        }
        await append(frames[frames.count - 1])

        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error {
            throw MediaEnhancementError.processingFailed(error.localizedDescription)
        }
        progress = 1
        return destination
        #endif
    }

    /// Decodes the whole clip up front. These are short generated clips — tens
    /// of frames — and holding them beats interleaving a reader with a
    /// processor that wants both neighbours of every pair.
    #if !targetEnvironment(simulator)
    private static func readFrames(
        track: AVAssetTrack,
        asset: AVAsset,
        configuration: VTFrameRateConversionConfiguration
    ) async throws -> [CVPixelBuffer] {
        let reader = try AVAssetReader(asset: asset)
        var settings = configuration.sourcePixelBufferAttributes
        settings[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as CFDictionary
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()

        var frames: [CVPixelBuffer] = []
        while let sample = output.copyNextSampleBuffer() {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { frames.append(buffer) }
        }
        if reader.status == .failed, let error = reader.error {
            throw MediaEnhancementError.processingFailed(error.localizedDescription)
        }
        return frames
    }
    #endif

    private static func makeWriter(
        destination: URL,
        width: Int,
        height: Int
    ) throws -> AVAssetWriter {
        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        return writer
    }

    // MARK: Buffers

    private static func pixelBuffer(
        from image: CGImage,
        attributes: [String: Any]
    ) -> CVPixelBuffer? {
        guard let buffer = pixelBuffer(
            width: image.width, height: image.height, attributes: attributes
        ) else { return nil }
        CIContext().render(CIImage(cgImage: image), to: buffer)
        return buffer
    }

    private static func pixelBuffer(
        width: Int,
        height: Int,
        attributes: [String: Any]
    ) -> CVPixelBuffer? {
        // The configuration publishes the attributes its processor wants —
        // pixel format included — so they are taken from there rather than
        // guessed, and only the size is supplied here.
        var options = attributes
        options[kCVPixelBufferWidthKey as String] = width
        options[kCVPixelBufferHeightKey as String] = height
        let format = (options[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
            ?? kCVPixelFormatType_32BGRA

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, format, options as CFDictionary, &buffer
        )
        return status == kCVReturnSuccess ? buffer : nil
    }

    private static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }
}
