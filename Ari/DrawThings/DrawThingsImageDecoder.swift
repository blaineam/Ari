//
//  DrawThingsImageDecoder.swift
//  Ari
//
//  Encodes and decodes the raw tensor blobs Draw Things sends over gRPC.
//
//  Verified against gRPCServerCLI-macOS: the payload is a 68-byte header of 17
//  little-endian UInt32s followed by float16 samples in [-1, 1]:
//
//      [0] 0            [1] 1 (CPU memory)   [2] 2 (NHWC)   [3] 0x20000 (16F)
//      [4] 0 (reserved) [5] N                [6] H          [7] W          [8] C
//
//  Note the dimension order — height precedes width. Square test renders hid
//  that for a long time; anything non-square came out scrambled.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import Accelerate

/// Shape of a Draw Things tensor: N frames of H×W×C.
struct DrawThingsTensorShape: Equatable {
    var frames: Int
    var height: Int
    var width: Int
    var channels: Int

    var samplesPerFrame: Int { height * width * channels }
    var totalSamples: Int { frames * samplesPerFrame }
}

enum DrawThingsTensor {

    static let headerByteCount = 68
    private static let headerWordCount = 17

    private static let memoryCPU: UInt32 = 1
    private static let formatNHWC: UInt32 = 2
    private static let dataTypeFloat16: UInt32 = 0x2_0000

    // MARK: - Header

    static func shape(of data: Data) -> DrawThingsTensorShape? {
        guard data.count >= headerByteCount else { return nil }
        let words: [UInt32] = data.prefix(headerByteCount).withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var out = [UInt32](repeating: 0, count: headerWordCount)
            for index in 0..<headerWordCount {
                out[index] = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
            }
            return out
        }

        let shape = DrawThingsTensorShape(
            frames: Int(words[5]),
            height: Int(words[6]),
            width: Int(words[7]),
            channels: Int(words[8])
        )
        // A finished image is 1, 3 or 4 channels, but a sampling preview is the
        // raw latent — 4 for SD, 16 for Flux and Wan 2.1, 48 for Wan 2.2. This
        // used to cap at 4, so every latent above SD's rejected here and
        // `decodePreview` returned nil: Flux and every video model generated
        // with no preview at all. The bound is only here to stop a misparsed
        // header describing an absurd tensor.
        guard shape.frames > 0, shape.height > 0, shape.width > 0,
              shape.channels > 0, shape.channels <= 128 else {
            return nil
        }
        return shape
    }

    private static func header(for shape: DrawThingsTensorShape) -> Data {
        var words = [UInt32](repeating: 0, count: headerWordCount)
        words[1] = memoryCPU
        words[2] = formatNHWC
        words[3] = dataTypeFloat16
        words[5] = UInt32(shape.frames)
        words[6] = UInt32(shape.height)
        words[7] = UInt32(shape.width)
        words[8] = UInt32(shape.channels)
        return words.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: - Half precision

    // Swift's `Float16` doesn't exist on x86_64 macOS, so the conversions go
    // through vImage instead. That keeps the universal build compiling and is
    // considerably faster than a per-sample loop — a 1024² image is 3M samples.

    /// float16 → Float.
    private static func floats(fromHalf payload: Data.SubSequence, count: Int) -> [Float] {
        var output = [Float](repeating: 0, count: count)
        payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var source = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: base),
                height: 1, width: vImagePixelCount(count), rowBytes: count * 2
            )
            output.withUnsafeMutableBufferPointer { destination in
                var target = vImage_Buffer(
                    data: destination.baseAddress,
                    height: 1, width: vImagePixelCount(count), rowBytes: count * 4
                )
                _ = vImageConvert_Planar16FtoPlanarF(&source, &target, 0)
            }
        }
        return output
    }

    /// Float → float16.
    private static func halves(fromFloats values: [Float]) -> [UInt16] {
        var output = [UInt16](repeating: 0, count: values.count)
        var mutable = values
        mutable.withUnsafeMutableBufferPointer { source in
            var input = vImage_Buffer(
                data: source.baseAddress,
                height: 1, width: vImagePixelCount(values.count), rowBytes: values.count * 4
            )
            output.withUnsafeMutableBufferPointer { destination in
                var target = vImage_Buffer(
                    data: destination.baseAddress,
                    height: 1, width: vImagePixelCount(values.count), rowBytes: values.count * 2
                )
                _ = vImageConvert_PlanarFtoPlanar16F(&input, &target, 0)
            }
        }
        return output
    }

    /// Maps [-1, 1] onto 0…255, clamping. NaN and Inf — which partially sampled
    /// latents do contain — come out as bytes rather than trapping the way
    /// `UInt8(_: Float)` does.
    private static func bytes(fromFloats values: [Float]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: values.count)
        var mutable = values
        mutable.withUnsafeMutableBufferPointer { source in
            var input = vImage_Buffer(
                data: source.baseAddress,
                height: 1, width: vImagePixelCount(values.count), rowBytes: values.count * 4
            )
            output.withUnsafeMutableBufferPointer { destination in
                var target = vImage_Buffer(
                    data: destination.baseAddress,
                    height: 1, width: vImagePixelCount(values.count), rowBytes: values.count
                )
                _ = vImageConvert_PlanarFtoPlanar8(&input, &target, 1, -1, 0)
            }
        }
        return output
    }

    /// Inverse of `bytes(fromFloats:)`: 0…255 back onto [-1, 1].
    private static func floats(fromBytes values: [UInt8]) -> [Float] {
        var output = [Float](repeating: 0, count: values.count)
        var mutable = values
        mutable.withUnsafeMutableBufferPointer { source in
            var input = vImage_Buffer(
                data: source.baseAddress,
                height: 1, width: vImagePixelCount(values.count), rowBytes: values.count
            )
            output.withUnsafeMutableBufferPointer { destination in
                var target = vImage_Buffer(
                    data: destination.baseAddress,
                    height: 1, width: vImagePixelCount(values.count), rowBytes: values.count * 4
                )
                _ = vImageConvert_Planar8toPlanarF(&input, &target, 1, -1, 0)
            }
        }
        return output
    }

    // MARK: - Decoding

    /// Decodes every frame in a tensor. Video models return N > 1.
    static func decodeFrames(_ data: Data) -> [CGImage] {
        guard let shape = shape(of: data) else { return [] }

        let payload = data.dropFirst(headerByteCount)
        let expected = shape.totalSamples * 2
        guard payload.count >= expected else { return [] }

        return (0..<shape.frames).compactMap { frame in
            let start = payload.startIndex + frame * shape.samplesPerFrame * 2
            let end = start + shape.samplesPerFrame * 2
            return image(
                fromFloat16: payload[start..<end],
                width: shape.width,
                height: shape.height,
                channels: shape.channels
            )
        }
    }

    /// Decodes the first frame only.
    static func decode(_ data: Data) -> CGImage? {
        decodeFrames(data).first
    }

    /// Renders a sampling preview. Draw Things sends previews as the raw latent
    /// (4, 16 or 48 channels at a fraction of the output resolution), so they
    /// need a per-family linear projection into RGB rather than a straight
    /// channel copy. A video latent arrives as N frames; the first one is the
    /// preview.
    static func decodePreview(_ data: Data, family: DrawThingsLatentFamily) -> CGImage? {
        guard let shape = shape(of: data) else { return nil }
        if shape.channels == 3 { return decode(data) }

        let payload = data.dropFirst(headerByteCount)
        let sampleCount = shape.samplesPerFrame
        guard payload.count >= sampleCount * 2 else { return nil }

        let factors = family.rgbFactors(channels: shape.channels)
        guard !factors.isEmpty else { return nil }

        let latent = floats(fromHalf: payload.prefix(sampleCount * 2), count: sampleCount)
        let pixels = shape.width * shape.height
        var projected = [Float](repeating: 0, count: pixels * 3)

        for pixel in 0..<pixels {
            var red: Float = 0, green: Float = 0, blue: Float = 0
            for channel in 0..<min(shape.channels, factors.count) {
                let value = latent[pixel * shape.channels + channel]
                let weight = factors[channel]
                red += value * weight.0
                green += value * weight.1
                blue += value * weight.2
            }
            projected[pixel * 3] = red
            projected[pixel * 3 + 1] = green
            projected[pixel * 3 + 2] = blue
        }

        // Latent projections land roughly in [-1, 1] — the same mapping the
        // pixel path uses, so previews and finals stay consistent.
        let rgb = bytes(fromFloats: projected)
        return makeImage(rgb: rgb, width: shape.width, height: shape.height, channels: 3)
    }

    private static func image(
        fromFloat16 payload: Data.SubSequence,
        width: Int,
        height: Int,
        channels: Int
    ) -> CGImage? {
        let sampleCount = width * height * channels
        // Draw Things emits [-1, 1]; map onto the 8-bit range.
        let samples = bytes(fromFloats: floats(fromHalf: payload, count: sampleCount))
        return makeImage(rgb: samples, width: width, height: height, channels: channels)
    }

    private static func makeImage(rgb: [UInt8], width: Int, height: Int, channels: Int) -> CGImage? {
        let colorSpace: CGColorSpace
        let bitmapInfo: CGBitmapInfo
        switch channels {
        case 1:
            colorSpace = CGColorSpaceCreateDeviceGray()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        case 3:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        case 4:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        default:
            return nil
        }

        guard let provider = CGDataProvider(data: Data(rgb) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8 * channels,
            bytesPerRow: width * channels,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Encoding

    /// Encodes an image into the tensor Draw Things expects in
    /// `ImageGenerationRequest.image` / `.mask`.
    ///
    /// The generation config's `startWidth`/`startHeight` must agree with the
    /// image, so callers pass the exact target size and the image is redrawn
    /// into it.
    static func encode(_ image: CGImage, width: Int, height: Int, channels: Int = 3) -> Data? {
        guard width > 0, height > 0, channels == 3 || channels == 1 else { return nil }

        let colorSpace = channels == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let alphaInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        let componentsPerPixel = channels == 1 ? 1 : 4

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * componentsPerPixel,
            space: colorSpace,
            bitmapInfo: channels == 1 ? CGImageAlphaInfo.none.rawValue : alphaInfo
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = context.data else { return nil }

        let shape = DrawThingsTensorShape(frames: 1, height: height, width: width, channels: channels)
        var out = header(for: shape)

        // Drop the padding byte the context needs but the tensor doesn't.
        var packed = [UInt8](repeating: 0, count: shape.samplesPerFrame)
        let pixels = base.bindMemory(to: UInt8.self, capacity: height * width * componentsPerPixel)
        if componentsPerPixel == channels {
            packed.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress?.update(from: pixels, count: shape.samplesPerFrame)
            }
        } else {
            for pixel in 0..<(width * height) {
                let source = pixel * componentsPerPixel
                let destination = pixel * channels
                for channel in 0..<channels {
                    packed[destination + channel] = pixels[source + channel]
                }
            }
        }

        // Inverse of the decode mapping: 0…255 -> [-1, 1] -> float16.
        let samples = halves(fromFloats: floats(fromBytes: packed))
        samples.withUnsafeBufferPointer { out.append(Data(buffer: $0)) }
        return out
    }

    /// Encodes any container format (PNG/JPEG/HEIC) Ari already holds in memory.
    static func encode(encodedImage data: Data, width: Int, height: Int, channels: Int = 3) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return encode(image, width: width, height: height, channels: channels)
    }

    /// Pixel dimensions of an encoded image without fully decoding it.
    static func pixelSize(ofEncodedImage data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (width, height)
    }
}

/// Latent layouts differ per model family, so previews need different
/// projections to look like the image being sampled.
enum DrawThingsLatentFamily: Sendable {
    case stableDiffusion1
    case stableDiffusionXL
    case flux
    case wan
    case unknown

    /// Approximate latent → RGB weights, one (r, g, b) triple per latent channel.
    func rgbFactors(channels: Int) -> [(Float, Float, Float)] {
        switch self {
        case .stableDiffusion1:
            return [(0.298, 0.207, 0.208),
                    (0.187, 0.286, 0.173),
                    (-0.158, 0.189, 0.264),
                    (-0.184, -0.271, -0.473)]
        case .stableDiffusionXL, .unknown:
            return [(0.3651, 0.4232, 0.4341),
                    (-0.2533, -0.0042, 0.1068),
                    (0.1076, 0.1111, -0.0362),
                    (-0.3165, -0.2492, -0.2188)]
        case .flux, .wan:
            // 16-channel latents: a neutral projection over the leading
            // channels still tracks composition well enough for a preview.
            guard channels > 0 else { return [] }
            return (0..<channels).map { index in
                let sign: Float = index.isMultiple(of: 2) ? 1 : -1
                let weight = sign * (0.30 / Float(max(1, channels / 4)))
                return (weight, weight * 0.95, weight * 0.9)
            }
        }
    }

    static func detect(fromVersion version: String?) -> DrawThingsLatentFamily {
        guard let version = version?.lowercased() else { return .unknown }
        if version.contains("wan") || version.contains("hunyuan") || version.contains("svd") {
            return .wan
        }
        if version.contains("flux") || version.contains("sd3") { return .flux }
        if version.contains("xl") { return .stableDiffusionXL }
        if version.hasPrefix("v1") || version.contains("v1_") || version.contains("sd1") {
            return .stableDiffusion1
        }
        return .unknown
    }
}

/// Kept for existing call sites that just want a `CGImage` from a payload.
public enum DrawThingsImageDecoder {
    public static func decode(_ data: Data) -> CGImage? {
        DrawThingsTensor.decode(data)
    }
}

/// Muxes the frames a video model returns into a playable file.
enum DrawThingsVideoWriter {

    static func write(frames: [Data], framesPerSecond: Int) async -> URL? {
        guard frames.count > 1 else { return nil }
        let images = frames.compactMap { CGImage.create(from: $0) }
        guard let first = images.first, images.count == frames.count else { return nil }

        let url = TempFileManager.shared.createTempURL(filename: "drawthings_video", ext: "mp4")
        // Clears any previous file at this fixed name AND recreates the
        // directory if it was reclaimed while the frames were being generated —
        // AVAssetWriter opens the file itself, so it has to exist by now.
        TempFileManager.shared.prepareForWriting(url)

        // H.264 needs even dimensions.
        let width = first.width - (first.width % 2)
        let height = first.height - (first.height % 2)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let timescale = CMTimeScale(max(1, framesPerSecond))
        for (index, image) in images.enumerated() {
            guard let buffer = pixelBuffer(from: image, width: width, height: height) else {
                writer.cancelWriting()
                return nil
            }
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: timescale))
        }

        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }

    private static func pixelBuffer(from image: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB,
            attributes as CFDictionary, &buffer
        ) == kCVReturnSuccess, let buffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

extension CGImage {
    /// Encodes to PNG.
    func drawThingsPNGData() -> Data? {
        guard let mutable = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                mutable, UTType.png.identifier as CFString, 1, nil
              ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, self, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutable as Data
    }

    static func create(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// JPEG, for progress frames that cross devices — a PNG of the same latent
    /// is several times larger and this is rewritten every few seconds.
    func drawThingsJPEGData(quality: CGFloat) -> Data? {
        guard let mutable = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                mutable, UTType.jpeg.identifier as CFString, 1, nil
              ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, self, [
            kCGImageDestinationLossyCompressionQuality: quality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutable as Data
    }
}
