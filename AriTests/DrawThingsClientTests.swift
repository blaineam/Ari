//
//  DrawThingsClientTests.swift
//  AriTests
//
//  Covers the parts of the Draw Things bridge that are easy to get subtly
//  wrong: the wire framing (trailers arrive in-band), the tensor layout
//  (height precedes width), catalog parsing, and the progress/ETA maths.
//

import XCTest
import UniformTypeIdentifiers
import CoreGraphics
import FlatBuffers
@testable import Ari

final class DrawThingsFramingTests: XCTestCase {

    private func frame(flags: UInt8, payload: Data) -> Data {
        var out = Data([flags])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    func testDrainsCompleteMessages() throws {
        var buffer = frame(flags: 0, payload: Data([1, 2, 3]))
        buffer.append(frame(flags: 0, payload: Data([4, 5])))

        let frames = try DrawThingsFraming.drain(&buffer)
        XCTAssertEqual(frames.count, 2)
        guard case .message(let first) = frames[0], case .message(let second) = frames[1] else {
            return XCTFail("expected two messages")
        }
        XCTAssertEqual(first, Data([1, 2, 3]))
        XCTAssertEqual(second, Data([4, 5]))
        XCTAssertTrue(buffer.isEmpty)
    }

    func testKeepsPartialFrameInBuffer() throws {
        let complete = frame(flags: 0, payload: Data([9, 9, 9]))
        var buffer = complete.dropLast(1)

        let frames = try DrawThingsFraming.drain(&buffer)
        XCTAssertTrue(frames.isEmpty)
        XCTAssertEqual(buffer.count, complete.count - 1, "partial frame must be kept for the next chunk")

        buffer.append(complete.suffix(1))
        let completed = try DrawThingsFraming.drain(&buffer)
        XCTAssertEqual(completed.count, 1)
    }

    /// URLSession has no trailers API — gRPC trailers arrive as a 0x80-flagged
    /// frame in the body. Treating one as a message is what made every call
    /// look like an unreadable compressed response.
    func testParsesInBandTrailers() throws {
        var buffer = frame(flags: 0, payload: Data([7]))
        buffer.append(frame(flags: 0x80, payload: Data("grpc-status: 0\r\n".utf8)))

        let frames = try DrawThingsFraming.drain(&buffer)
        XCTAssertEqual(frames.count, 2)
        guard case .trailers(let trailers) = frames[1] else {
            return XCTFail("expected trailers frame")
        }
        XCTAssertEqual(trailers["grpc-status"], "0")
        XCTAssertNil(DrawThingsFraming.error(from: trailers))
    }

    func testTrailersWithFailureStatusBecomeAnError() throws {
        let payload = Data("grpc-status: 3\r\ngrpc-message: bad configuration\r\n".utf8)
        var buffer = frame(flags: 0x80, payload: payload)

        let frames = try DrawThingsFraming.drain(&buffer)
        guard case .trailers(let trailers) = frames[0],
              let error = DrawThingsFraming.error(from: trailers) else {
            return XCTFail("expected an error from a non-zero status")
        }
        guard case .serverError(let code, let message) = error else {
            return XCTFail("expected serverError")
        }
        XCTAssertEqual(code, 3)
        XCTAssertEqual(message, "bad configuration")
    }
}

final class DrawThingsTensorTests: XCTestCase {

    private func makeImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        // A marker in one corner catches transposed dimensions.
        context.fill(CGRect(x: 0, y: 0, width: max(1, width / 4), height: max(1, height / 8)))
        return context.makeImage()!
    }

    /// Draw Things writes dimensions as [N, H, W, C]. Reading them as width
    /// then height only looks right for square images.
    func testEncodeUsesHeightBeforeWidth() throws {
        let image = makeImage(width: 64, height: 128)
        let tensor = try XCTUnwrap(DrawThingsTensor.encode(image, width: 64, height: 128))
        let shape = try XCTUnwrap(DrawThingsTensor.shape(of: tensor))

        XCTAssertEqual(shape.frames, 1)
        XCTAssertEqual(shape.height, 128)
        XCTAssertEqual(shape.width, 64)
        XCTAssertEqual(shape.channels, 3)
        XCTAssertEqual(tensor.count, 68 + 64 * 128 * 3 * 2)
    }

    func testRoundTripPreservesGeometryAndColour() throws {
        let image = makeImage(width: 64, height: 128)
        let tensor = try XCTUnwrap(DrawThingsTensor.encode(image, width: 64, height: 128))
        let decoded = try XCTUnwrap(DrawThingsTensor.decode(tensor))

        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 128)

        // Sample the middle of the image, which should still be pure red.
        let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(decoded, in: CGRect(x: -30, y: -100, width: 64, height: 128))
        let pixel = context.data!.bindMemory(to: UInt8.self, capacity: 4)
        XCTAssertGreaterThan(pixel[0], 200, "red channel should survive the float16 round trip")
        XCTAssertLessThan(pixel[2], 60, "blue channel should stay low in the red region")
    }

    /// Previews are the raw latent, and everything past Stable Diffusion has
    /// more than four channels — Flux and Wan 2.1 sixteen, Wan 2.2 forty-eight.
    /// A four-channel cap here meant `decodePreview` returned nil for all of
    /// them, and with no preview the progress row had nothing to hang off.
    func testLatentChannelCountsAreAccepted() throws {
        for channels in [4, 16, 48] {
            var header = [UInt32](repeating: 0, count: 17)
            header[5] = 1
            header[6] = 2
            header[7] = 2
            header[8] = UInt32(channels)
            var data = header.withUnsafeBufferPointer { Data(buffer: $0) }
            data.append(Data(repeating: 0, count: 2 * 2 * channels * 2))

            let shape = try XCTUnwrap(
                DrawThingsTensor.shape(of: data),
                "a \(channels)-channel latent is a preview, not a malformed tensor"
            )
            XCTAssertEqual(shape.channels, channels)
        }
    }

    func testAbsurdChannelCountIsStillRejected() {
        var header = [UInt32](repeating: 0, count: 17)
        header[5] = 1
        header[6] = 2
        header[7] = 2
        header[8] = 5000
        let data = header.withUnsafeBufferPointer { Data(buffer: $0) }

        XCTAssertNil(DrawThingsTensor.shape(of: data))
    }

    /// The fitted projections are a pasted table; a short one would silently
    /// drop the tail channels and tint every preview.
    func testFittedLatentFactorsCoverEveryChannel() {
        XCTAssertEqual(DrawThingsLatentFactors.wan22.count, 48)
        XCTAssertEqual(DrawThingsLatentFactors.flux.count, 16)

        XCTAssertEqual(DrawThingsLatentFamily.wan.rgbFactors(channels: 48).count, 48)
        XCTAssertEqual(DrawThingsLatentFamily.flux.rgbFactors(channels: 16).count, 16)

        // A latent with no measured table still falls back rather than crashing.
        XCTAssertEqual(DrawThingsLatentFamily.wan.rgbFactors(channels: 16).count, 16)
        XCTAssertEqual(DrawThingsLatentFamily.wan.rgbBias(channels: 16).0, 0)
    }

    func testDecodeRejectsTruncatedPayload() {
        var tensor = DrawThingsTensor.encode(makeImage(width: 32, height: 32), width: 32, height: 32)!
        tensor = tensor.prefix(tensor.count / 2)
        XCTAssertTrue(DrawThingsTensor.decodeFrames(tensor).isEmpty)
    }

    func testMultiFrameTensorDecodesEveryFrame() throws {
        // Build a 3-frame tensor by hand the way a video model would return one.
        let single = try XCTUnwrap(DrawThingsTensor.encode(makeImage(width: 32, height: 32), width: 32, height: 32))
        let pixels = single.dropFirst(68)
        var header = [UInt32](repeating: 0, count: 17)
        header[1] = 1; header[2] = 2; header[3] = 0x2_0000
        header[5] = 3; header[6] = 32; header[7] = 32; header[8] = 3
        var multi = header.withUnsafeBufferPointer { Data(buffer: $0) }
        for _ in 0..<3 { multi.append(pixels) }

        XCTAssertEqual(DrawThingsTensor.decodeFrames(multi).count, 3)
    }
}

final class DrawThingsCatalogTests: XCTestCase {

    private func makeReply(files: [String], modelsJSON: String) -> EchoReply {
        var override = MetadataOverride()
        override.models = Data(modelsJSON.utf8)
        var reply = EchoReply()
        reply.message = "HELLO Ari"
        reply.files = files
        reply.override = override
        return reply
    }

    func testUsesOverrideMetadataForNamesAndScale() {
        let reply = makeReply(
            files: ["ym_f16.ckpt", "ym_clip_vit_l14_f16.ckpt", "sdxl_vae_v1.0_f16.ckpt"],
            modelsJSON: """
            [{"name":"ym","file":"ym_f16.ckpt","version":"sdxl_base_v0.9","default_scale":16,
              "clip_encoder":"ym_clip_vit_l14_f16.ckpt","autoencoder":"sdxl_vae_v1.0_f16.ckpt"}]
            """
        )

        let catalog = DrawThingsCatalogParser.parse(reply)
        XCTAssertEqual(catalog.models.count, 1, "encoders and VAEs referenced by a model are not models")
        XCTAssertEqual(catalog.models.first?.name, "ym")
        XCTAssertEqual(catalog.models.first?.file, "ym_f16.ckpt")
        XCTAssertEqual(catalog.models.first?.defaultPixelSize, 1024)
    }

    func testPicksUpCatalogModelsMissingFromMetadata() {
        let reply = makeReply(files: ["sd_xl_base_1.0_q6p_q8p.ckpt", "clip_vit_l14_f16.ckpt"], modelsJSON: "[]")
        let catalog = DrawThingsCatalogParser.parse(reply)

        XCTAssertEqual(catalog.models.map(\.file), ["sd_xl_base_1.0_q6p_q8p.ckpt"])
        XCTAssertEqual(catalog.models.first?.name, "SD XL Base 1.0")
    }

    func testDetectsVideoModels() {
        let reply = makeReply(files: ["wan_v2.1_1.3b_f16.ckpt"], modelsJSON: "[]")
        XCTAssertTrue(DrawThingsCatalogParser.parse(reply).models.first?.isVideo == true)
    }

    func testEmptyServerResponseIsFlagged() {
        let catalog = DrawThingsCatalogParser.parse(makeReply(files: [], modelsJSON: "[]"))
        XCTAssertTrue(catalog.serverReportedNothing, "an empty catalog needs to be distinguishable from a healthy one")
    }

    /// Older builds stored the display name in SelectedDrawThingsModel; the
    /// server only understands file names.
    func testResolveAcceptsDisplayNameOrFileName() {
        let reply = makeReply(
            files: [],
            modelsJSON: #"[{"name":"ym","file":"ym_f16.ckpt","version":"sdxl_base_v0.9","default_scale":16}]"#
        )
        let catalog = DrawThingsCatalogParser.parse(reply)

        XCTAssertEqual(catalog.resolve("ym_f16.ckpt")?.file, "ym_f16.ckpt")
        XCTAssertEqual(catalog.resolve("ym")?.file, "ym_f16.ckpt")
        XCTAssertEqual(catalog.resolve(nil)?.file, "ym_f16.ckpt")
    }
}

final class DrawThingsConfigurationTests: XCTestCase {

    /// The generator doesn't emit a root accessor, so read the root offset by
    /// hand the way the server does.
    private func configuration(from data: Data) -> GenerationConfiguration {
        let buffer = ByteBuffer(data: data)
        let root = buffer.read(def: UInt32.self, position: 0)
        return GenerationConfiguration(buffer, o: Int32(root))
    }

    func testSizesAreConvertedToSixtyFourPixelUnits() {
        XCTAssertEqual(ProperFlatBufferBuilder.units(for: 1024), 16)
        XCTAssertEqual(ProperFlatBufferBuilder.units(for: 768), 12)
        XCTAssertEqual(ProperFlatBufferBuilder.units(for: 0), 1, "never emit a zero-sized generation")
    }

    func testConfigurationRoundTripsThroughFlatBuffer() {
        var request = DrawThingsGenerationRequest()
        request.modelFile = "ym_f16.ckpt"
        request.width = 512
        request.height = 768
        request.steps = 24
        request.guidanceScale = 6.5
        request.seed = 99
        request.clipSkip = 2

        let config = configuration(from: ProperFlatBufferBuilder.build(request))

        XCTAssertEqual(config.startWidth, 8)
        XCTAssertEqual(config.startHeight, 12)
        XCTAssertEqual(config.steps, 24)
        XCTAssertEqual(config.seed, 99)
        XCTAssertEqual(config.model, "ym_f16.ckpt")
        XCTAssertEqual(config.clipSkip, 2)
    }

    /// Sending a partial strength without an image makes the sampler start
    /// mid-schedule and return mush.
    func testStrengthIsIgnoredWithoutAnInputImage() {
        var request = DrawThingsGenerationRequest()
        request.strength = 0.4

        XCTAssertEqual(configuration(from: ProperFlatBufferBuilder.build(request)).strength, 1.0)
    }

    /// A video generation has to override the server's resolution-dependent
    /// shift: with it on, the frame count inflates the shift until the last
    /// sampling steps never reach clean latents and every frame comes back
    /// under a layer of noise.
    func testVideoTurnsOffResolutionDependentShift() {
        var request = DrawThingsGenerationRequest()
        request.numFrames = 17
        request.shift = DrawThingsGenerationRequest.videoShift
        request.resolutionDependentShift = false

        let config = configuration(from: ProperFlatBufferBuilder.build(request))

        XCTAssertEqual(config.numFrames, 17)
        XCTAssertEqual(config.shift, 5)
        XCTAssertFalse(config.resolutionDependentShift)
    }

    /// Left unset the field keeps the server's default, which is what a still
    /// image wants.
    func testStillImageLeavesResolutionDependentShiftAlone() {
        let config = configuration(from: ProperFlatBufferBuilder.build(DrawThingsGenerationRequest()))

        XCTAssertTrue(config.resolutionDependentShift)
    }

    /// The Karras samplers solve for epsilon; the video models are flow
    /// matching. Pointing one at Wan returns shapes buried in noise rather than
    /// an error, so an unsuitable pick gets substituted.
    func testVideoSamplerReplacesEpsilonSamplers() {
        XCTAssertEqual(
            DrawThingsGenerationRequest.videoSampler(replacing: .dpmpp2mkarras),
            .euleratrailing
        )
        XCTAssertEqual(
            DrawThingsGenerationRequest.videoSampler(replacing: .dpmppsdekarras),
            .euleratrailing
        )
    }

    func testVideoSamplerKeepsAFlowMatchingChoice() {
        XCTAssertEqual(
            DrawThingsGenerationRequest.videoSampler(replacing: .unipctrailing),
            .unipctrailing
        )
        XCTAssertEqual(DrawThingsGenerationRequest.videoSampler(replacing: .tcd), .tcd)
    }

    /// The reader uses this to decide whether a run has gone quiet. A video
    /// step takes minutes, so a flat window marked every clip dead.
    func testImpliedStepDurationComesFromTheETA() throws {
        var payload = ImageProgressPayload(
            conversationID: UUID(),
            stage: "sampling",
            step: 5,
            totalSteps: 20,
            fractionCompleted: 0.25,
            estimatedTimeRemaining: 320,
            previewJPEG: nil,
            updatedAt: Date(),
            isFinished: false
        )
        // 16 steps of work left in the publisher's estimate: 15 remaining + the decode.
        XCTAssertEqual(try XCTUnwrap(payload.impliedStepDuration), 20, accuracy: 0.001)

        payload.estimatedTimeRemaining = nil
        XCTAssertNil(payload.impliedStepDuration)
    }

    func testEffectiveStepsShrinkForImageToImage() {
        var request = DrawThingsGenerationRequest()
        request.steps = 20
        XCTAssertEqual(request.effectiveSteps, 20)

        request.inputImage = Data([0])
        request.strength = 0.5
        XCTAssertEqual(request.effectiveSteps, 10, "the sampler only runs the tail of the schedule")
    }
}

final class DrawThingsProfileTests: XCTestCase {

    private func model(file: String, version: String?) -> DrawThingsModel {
        DrawThingsModel(file: file, name: file, version: version, defaultScale: 12, modifier: nil)
    }

    /// The version string is the reliable identifier — a file can be renamed to
    /// anything — so it is tried before the file name.
    func testProfileMatchesOnTheServersVersionFirst() {
        let wan = model(file: "something_renamed.ckpt", version: "wan_v2.2_5b")
        XCTAssertEqual(DrawThingsModelProfiles.profile(for: wan)?.displayName, "Wan 2.2 TI2V 5B")

        let flux = model(file: "flux_1_schnell_q8p.ckpt", version: nil)
        XCTAssertEqual(DrawThingsModelProfiles.profile(for: flux)?.displayName, "FLUX.1")

        XCTAssertNil(DrawThingsModelProfiles.profile(for: model(file: "mystery.ckpt", version: nil)))
        XCTAssertNil(DrawThingsModelProfiles.profile(for: nil))
    }

    /// Wan's schedule is built in blocks of four plus one, so a frame count
    /// carried over from another model is not a valid clip length.
    func testFrameCountSnapsToWhatTheModelAccepts() {
        let profile = DrawThingsModelProfiles.wan22_5b
        XCTAssertEqual(profile.nearestFrameCount(to: 30), 33)
        XCTAssertEqual(profile.nearestFrameCount(to: 100), 81, "100 is nearer 81 than 121")
        XCTAssertEqual(profile.nearestFrameCount(to: 1), 17)

        // A still model has no frames to snap to.
        XCTAssertEqual(DrawThingsModelProfiles.sdxl.nearestFrameCount(to: 33), 1)
    }

    /// Every video profile has to carry the three settings whose absence turned
    /// a clip into noise: a flow sampler, a shift, and no resolution scaling.
    func testEveryVideoProfileIsFlowMatching() {
        for profile in DrawThingsModelProfiles.all where profile.isVideo {
            XCTAssertTrue(
                DrawThingsGenerationRequest.flowMatchingSamplers.contains(profile.sampler),
                "\(profile.displayName) would be driven by an epsilon sampler"
            )
            XCTAssertNotNil(profile.shift, "\(profile.displayName) has no shift")
            XCTAssertFalse(
                profile.resolutionDependentShift,
                "\(profile.displayName) would have its shift scaled by the frame count"
            )
            XCTAssertFalse(profile.frameChoices.isEmpty, "\(profile.displayName) offers no lengths")
            XCTAssertTrue(
                profile.frameChoices.contains(profile.defaultFrames),
                "\(profile.displayName) defaults to a length it does not offer"
            )
        }
    }

    /// Wan 2.2 A14B is two experts and needs both; the pairing is resolved from
    /// the file name because only one of them is a model in the catalog sense.
    func testTwoExpertPairingNamesTheOtherHalf() throws {
        let pairing = try XCTUnwrap(DrawThingsModelProfiles.wan22_a14b.refiner)
        XCTAssertEqual(
            pairing.refinerFile(for: "wan_v2.2_a14b_hne_i2v_q6p_svd.ckpt"),
            "wan_v2.2_a14b_lne_i2v_q6p_svd.ckpt"
        )
        // A model that isn't the high-noise half has no other half to find.
        XCTAssertNil(pairing.refinerFile(for: "wan_v2.2_5b_ti2v_q8p.ckpt"))
    }

    /// The profile's sizes are the ones the model was trained at, and an
    /// unlisted aspect falls back rather than inventing a shape.
    func testSizesComeFromTheProfile() {
        let profile = DrawThingsModelProfiles.wan22_5b
        XCTAssertEqual(profile.size(for: .landscape), DrawThingsSize(width: 1280, height: 704))
        XCTAssertEqual(profile.size(for: .portrait), DrawThingsSize(width: 704, height: 1280))
    }

    /// The refiner settings have to survive the round trip, or the second
    /// expert is named and then never configured.
    func testRefinerSettingsReachTheWire() {
        var request = DrawThingsGenerationRequest()
        request.modelFile = "wan_v2.2_a14b_hne_i2v_q6p_svd.ckpt"
        request.refinerModelFile = "wan_v2.2_a14b_lne_i2v_q6p_svd.ckpt"
        request.refinerStart = 0.5
        request.stage2Steps = 10
        request.stage2Guidance = 3.5
        request.stage2Shift = 5
        request.startFrameGuidance = 1.0

        let data = ProperFlatBufferBuilder.build(request)
        let buffer = ByteBuffer(data: data)
        let root = buffer.read(def: UInt32.self, position: 0)
        let config = GenerationConfiguration(buffer, o: Int32(root))

        XCTAssertEqual(config.refinerModel, "wan_v2.2_a14b_lne_i2v_q6p_svd.ckpt")
        XCTAssertEqual(config.refinerStart, 0.5)
        XCTAssertEqual(config.stage2Steps, 10)
        XCTAssertEqual(config.stage2Cfg, 3.5)
        XCTAssertEqual(config.stage2Shift, 5)
        XCTAssertEqual(config.startFrameCfg, 1.0)
    }
}

final class MediaEnhancementTests: XCTestCase {

    /// `isSupported` says the framework has the processor, not that the weights
    /// exist — the asset catalog answered "no URL" for the upscaling model on
    /// the machine this was written on. The availability check has to keep
    /// those apart or the UI offers a button that always fails.
    func testModelUnavailableIsNotTheSameAsNotYetDownloaded() {
        XCTAssertTrue(MediaEnhancementAvailability.modelUnavailable.isUnavailable)
        XCTAssertFalse(MediaEnhancementAvailability.needsModel(fractionAvailable: 0).isUnavailable)
        XCTAssertFalse(MediaEnhancementAvailability.ready.isUnavailable)
        XCTAssertNotNil(MediaEnhancementAvailability.modelUnavailable.explanation)
        XCTAssertNil(MediaEnhancementAvailability.ready.explanation)
    }

    /// A frame past the processor's ceiling has to be refused up front rather
    /// than part-way through a long clip.
    func testOversizeFramesAreRefusedBeforeAnyWork() {
        let limit = MediaEnhancementLimits.upscaleMaxSize
        let availability = MediaEnhancementService.upscaleAvailability(
            width: limit.width + 1, height: limit.height, isVideo: true
        )
        XCTAssertTrue(availability.isUnavailable)
        XCTAssertNotNil(availability.explanation)

        let interpolation = MediaEnhancementService.interpolateAvailability(
            width: MediaEnhancementLimits.interpolateMaxSize.width + 1, height: 1080
        )
        XCTAssertTrue(interpolation.isUnavailable)
    }

    /// Interpolation is far more permissive than upscaling, and a clip that
    /// can't be upscaled can still usually be smoothed.
    func testInterpolationAcceptsWhatUpscalingRefuses() throws {
        try XCTSkipIf(isSimulatorBuild,
                      "VideoToolbox frame processing is compiled out of simulator builds (MediaEnhancement.swift)")
        let tooBigToUpscale = MediaEnhancementLimits.upscaleMaxSize.width + 640
        XCTAssertTrue(
            MediaEnhancementService.upscaleAvailability(
                width: tooBigToUpscale, height: 1080, isVideo: true
            ).isUnavailable
        )
        XCTAssertFalse(
            MediaEnhancementService.interpolateAvailability(width: tooBigToUpscale, height: 1080)
                .isUnavailable
        )
    }

    /// Only the factors the machine reports are offered — asking for 2× when
    /// the revision provides 4× is rejected by the framework outright.
    func testScaleFactorsComeFromTheFramework() throws {
        try XCTSkipIf(isSimulatorBuild,
                      "VideoToolbox frame processing is compiled out of simulator builds (MediaEnhancement.swift)")
        let factors = MediaEnhancementLimits.upscaleScaleFactors
        XCTAssertFalse(factors.isEmpty, "this machine reports no scale factors")
        XCTAssertTrue(factors.contains(MediaEnhancementLimits.preferredScaleFactor))
    }
}

/// True in a simulator build, where MediaEnhancement deliberately reports
/// every VideoToolbox processor as unavailable.
private let isSimulatorBuild: Bool = {
    #if targetEnvironment(simulator)
    return true
    #else
    return false
    #endif
}()

final class MediaModelTests: XCTestCase {

    /// A zip entry must not be able to write outside the directory it is
    /// unpacked into. Checked on the name, because the path comparison this
    /// replaced rejected every legitimate entry: appending a component resolved
    /// /tmp to /private/tmp while the bare directory URL did not.
    func testEntryNamesThatEscapeAreRefused() {
        XCTAssertFalse(ZipArchive.isSafeEntryName("../escape.bin"))
        XCTAssertFalse(ZipArchive.isSafeEntryName("model/../../escape.bin"))
        XCTAssertFalse(ZipArchive.isSafeEntryName("/etc/passwd"))
        XCTAssertFalse(ZipArchive.isSafeEntryName("~/Library/thing"))
        XCTAssertFalse(ZipArchive.isSafeEntryName(""))
    }

    func testOrdinaryEntryNamesAreAccepted() {
        XCTAssertTrue(ZipArchive.isSafeEntryName("RealESRGAN-x4plus.mlpackage/Manifest.json"))
        XCTAssertTrue(ZipArchive.isSafeEntryName("RealESRGAN-x4plus.mlpackage/Data/"))
        XCTAssertTrue(
            ZipArchive.isSafeEntryName("a.mlpackage/Data/com.apple.CoreML/weights/weight.bin"),
            "a name containing dots in components is not traversal"
        )
    }

    /// Every catalog entry has to describe a real archive: the store refuses a
    /// download whose length doesn't match, so a wrong number here is a feature
    /// that can never install.
    func testCatalogEntriesAreComplete() {
        for model in MediaModelCatalog.all {
            XCTAssertGreaterThan(
                model.source.approximateBytes, 0, "\(model.id) has no size"
            )
            XCTAssertFalse(model.licence.isEmpty, "\(model.id) has no licence")
            // A zip's size is checked exactly on arrival, so it has to be the
            // real byte count rather than a figure rounded off a web page —
            // four of these were wrong that way and could never install.
            if case .zip(let url, let bytes) = model.source {
                XCTAssertEqual(url.scheme, "https")
                XCTAssertNotEqual(
                    bytes % 100_000, 0,
                    "\(model.id)'s size looks rounded rather than exact"
                )
            }
            if case .repositoryFolder(let repository, let commit, let matching, _) = model.source {
                XCTAssertFalse(repository.isEmpty)
                XCTAssertTrue(MediaModelStore.isFullCommitHash(commit), "\(model.id) is not pinned to a commit")
                XCTAssertTrue(matching.contains("*"), "\(model.id) matches no files")
            }
        }
        XCTAssertEqual(MediaModelCatalog.model(id: "realesrgan-x4plus")?.role, .upscale)
        XCTAssertNil(MediaModelCatalog.model(id: "nonexistent"))

        // Every role a menu offers needs at least one model behind it, and
        // the image menu must not offer an empty one (it used to iterate
        // allCases and showed an empty "Restore faces" submenu).
        for role in MediaModelCatalog.offeredRoles {
            XCTAssertFalse(
                MediaModelCatalog.models(for: role).isEmpty,
                "nothing provides \(role.rawValue)"
            )
        }
        XCTAssertEqual(Set(MediaModelCatalog.offeredRoles),
                       Set(MediaModelRole.allCases.filter { $0 != .restoreFaces }),
                       "only the withheld face restorer may be missing from the menu")
    }
}

final class CoreMLTilingTests: XCTestCase {

    /// The network takes one fixed tile, so anything larger is cut up. The
    /// tiles have to cover every pixel and the last one has to end flush rather
    /// than hang off the edge.
    func testTilesCoverTheImageAndEndFlush() {
        let tile = 512, overlap = 48
        for (width, height) in [(1280, 704), (1920, 1080), (513, 513), (2048, 1024)] {
            let origins = CoreMLImageProcessor.tileOrigins(
                width: width, height: height, tile: tile, overlap: overlap
            )
            XCTAssertFalse(origins.isEmpty)
            for origin in origins {
                XCTAssertGreaterThanOrEqual(origin.x, 0)
                XCTAssertGreaterThanOrEqual(origin.y, 0)
                XCTAssertLessThanOrEqual(origin.x + tile, max(width, tile))
                XCTAssertLessThanOrEqual(origin.y + tile, max(height, tile))
            }
            XCTAssertEqual(
                origins.map(\.x).max()! + tile, max(width, tile),
                "\(width)×\(height): the last column doesn't reach the edge"
            )
            XCTAssertEqual(
                origins.map(\.y).max()! + tile, max(height, tile),
                "\(width)×\(height): the last row doesn't reach the edge"
            )
        }
    }

    /// An image at or under one tile needs exactly one pass.
    func testSmallImagesAreASingleTile() {
        XCTAssertEqual(
            CoreMLImageProcessor.tileOrigins(width: 512, height: 512, tile: 512, overlap: 48).count, 1
        )
        XCTAssertEqual(
            CoreMLImageProcessor.tileOrigins(width: 200, height: 100, tile: 512, overlap: 48).count, 1
        )
    }

    /// Neighbours must actually share pixels, or there is nothing to cross-fade
    /// and the grid shows.
    func testNeighbouringTilesOverlap() {
        let tile = 512, overlap = 48
        let origins = CoreMLImageProcessor.tileOrigins(
            width: 1280, height: 704, tile: tile, overlap: overlap
        )
        let columns = Set(origins.map(\.x)).sorted()
        XCTAssertGreaterThan(columns.count, 1)
        for (left, right) in zip(columns, columns.dropFirst()) {
            XCTAssertLessThan(right - left, tile, "tiles at \(left) and \(right) don't overlap")
        }
    }
}

final class DeinterlacerTests: XCTestCase {

    private let width = 96
    private let height = 64

    /// A frame with a diagonal edge at a given horizontal offset — the shape
    /// that punishes naive vertical interpolation hardest, because averaging
    /// across a slope turns it into a staircase.
    private func diagonal(offset: Float) -> [Float] {
        var plane = [Float](repeating: 0, count: width * height * 3)
        for channel in 0..<3 {
            for row in 0..<height {
                for column in 0..<width {
                    let edge = Float(row) * 0.75 + offset
                    let value: Float = Float(column) < edge ? 0.85 : 0.15
                    plane[channel * width * height + row * width + column] = value
                }
            }
        }
        return plane
    }

    /// Weaves two instants into one frame the way a camera does: even rows from
    /// one, odd rows from the other.
    private func interlace(_ even: [Float], _ odd: [Float]) -> [Float] {
        var out = even
        for channel in 0..<3 {
            for row in stride(from: 1, to: height, by: 2) {
                for column in 0..<width {
                    let index = channel * width * height + row * width + column
                    out[index] = odd[index]
                }
            }
        }
        return out
    }

    private func meanError(_ a: [Float], _ b: [Float]) -> Float {
        var total: Float = 0
        for index in 0..<a.count { total += abs(a[index] - b[index]) }
        return total / Float(a.count)
    }

    /// Nothing is moving, so the frames either side hold the true missing rows
    /// and the result should be very close to exact.
    func testStaticSceneIsReconstructedAlmostExactly() {
        let frame = diagonal(offset: 10)
        let woven = interlace(frame, frame)
        let result = Deinterlacer.deinterlaceFrame(
            current: woven, previous: frame, next: frame,
            width: width, height: height, keepEvenRows: true
        )
        XCTAssertLessThan(
            meanError(result, frame), 0.01,
            "a still frame should come back as itself"
        )
    }

    /// Something is moving, so the temporal answer is wrong and the spatial one
    /// has to carry it — and it has to beat averaging straight down, which is
    /// the whole point of following the edge.
    func testMovingEdgeBeatsNaiveVerticalAveraging() {
        let truth = diagonal(offset: 10)
        let later = diagonal(offset: 26)
        let woven = interlace(truth, later)

        let result = Deinterlacer.deinterlaceFrame(
            current: woven, previous: nil, next: nil,
            width: width, height: height, keepEvenRows: true
        )

        // The baseline: replace each missing row with the mean of its
        // neighbours, ignoring direction.
        var naive = woven
        for channel in 0..<3 {
            for row in stride(from: 1, to: height - 1, by: 2) {
                for column in 0..<width {
                    let base = channel * width * height
                    naive[base + row * width + column] =
                        (woven[base + (row - 1) * width + column]
                         + woven[base + (row + 1) * width + column]) / 2
                }
            }
        }

        let directed = meanError(result, truth)
        let vertical = meanError(naive, truth)
        XCTAssertLessThan(
            directed, vertical,
            "edge-directed interpolation (\(directed)) should beat vertical (\(vertical))"
        )
    }

    /// The rows that were actually sampled must survive untouched — a
    /// deinterlacer that rewrites them is a blur filter.
    func testKeptFieldIsNotModified() {
        let truth = diagonal(offset: 10)
        let woven = interlace(truth, diagonal(offset: 26))
        let result = Deinterlacer.deinterlaceFrame(
            current: woven, previous: nil, next: nil,
            width: width, height: height, keepEvenRows: true
        )
        for channel in 0..<3 {
            for row in stride(from: 0, to: height, by: 2) {
                for column in stride(from: 0, to: width, by: 7) {
                    let index = channel * width * height + row * width + column
                    XCTAssertEqual(result[index], woven[index], accuracy: 0.0001)
                }
            }
        }
    }

    /// Bottom-field-first material keeps the other half.
    func testFieldOrderSelectsWhichRowsSurvive() {
        let truth = diagonal(offset: 10)
        let woven = interlace(diagonal(offset: 26), truth)
        let result = Deinterlacer.deinterlaceFrame(
            current: woven, previous: nil, next: nil,
            width: width, height: height, keepEvenRows: false
        )
        for channel in 0..<3 {
            for row in stride(from: 1, to: height, by: 2) {
                for column in stride(from: 0, to: width, by: 7) {
                    let index = channel * width * height + row * width + column
                    XCTAssertEqual(result[index], woven[index], accuracy: 0.0001)
                }
            }
        }
    }

    /// The action should only be offered for footage that is actually combed.
    func testCombingIsDetectedOnlyWhenPresent() {
        let progressive = diagonal(offset: 10)
        let combed = interlace(progressive, diagonal(offset: 40))

        let progressiveScore = Deinterlacer.combingScore(
            progressive, width: width, height: height
        )
        let combedScore = Deinterlacer.combingScore(combed, width: width, height: height)

        XCTAssertGreaterThan(
            combedScore, progressiveScore * 3 + 0.01,
            "combed \(combedScore) should stand out against progressive \(progressiveScore)"
        )
    }
}

final class InvisibleWatermarkTests: XCTestCase {

    // MARK: Fixtures

    /// Detail everywhere, so blocks have something to hide a change behind.
    /// The mark is only written where there is texture, so a smooth fixture
    /// tests the refusal path rather than the carrying path.
    private func texturedImage(width: Int = 256, height: Int = 256) -> CGImage {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let a = sin(Double(x) * 0.31) * cos(Double(y) * 0.27)
                let b = sin(Double(x &+ y) * 0.43)
                rgba[i] = UInt8(max(0, min(255, 128 + 95 * a)))
                rgba[i + 1] = UInt8(max(0, min(255, 124 + 88 * b)))
                rgba[i + 2] = UInt8(max(0, min(255, 140 + 70 * (a * b))))
                rgba[i + 3] = 255
            }
        }
        return makeImage(from: &rgba, width, height)
    }

    /// Smooth gradients: almost no block has enough detail to carry anything.
    private func smoothImage(width: Int = 256, height: Int = 256) -> CGImage {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                rgba[i] = UInt8((x * 255) / max(1, width - 1))
                rgba[i + 1] = UInt8((y * 255) / max(1, height - 1))
                rgba[i + 2] = 128
                rgba[i + 3] = 255
            }
        }
        return makeImage(from: &rgba, width, height)
    }

    private func makeImage(from rgba: inout [UInt8], _ width: Int, _ height: Int) -> CGImage {
        CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!.makeImage()!
    }

    private func encoded(_ image: CGImage, as type: UTType = .png, quality: CGFloat? = nil) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, type.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, quality.map {
            [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary
        })
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func reread(_ data: Data) throws -> WatermarkReading? {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return InvisibleWatermark.detect(in: try XCTUnwrap(
            CGImageSourceCreateImageAtIndex(source, 0, nil)
        ))
    }

    private func cropped(_ image: CGImage, _ x: Int, _ y: Int, _ w: Int, _ h: Int) throws -> CGImage {
        try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: w, height: h)))
    }

    private func samples(_ image: CGImage) -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(
            data: &rgba, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return rgba
    }

    private func withMarkingEnabled(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: InvisibleWatermark.settingsKey)
        defaults.set(true, forKey: InvisibleWatermark.settingsKey)
        defer {
            if let previous { defaults.set(previous, forKey: InvisibleWatermark.settingsKey) }
            else { defaults.removeObject(forKey: InvisibleWatermark.settingsKey) }
        }
        try body()
    }

    // MARK: The payload proves itself

    /// The whole reason the payload carries a checksum. Before it did, a
    /// marginal reading returned a plausible wrong identifier at a confidence
    /// indistinguishable from a correct one, and no threshold separated them.
    func testEverySingleBitCorruptionIsRejected() {
        let bits = WatermarkPayload(identifier: 0xA11C).bits
        for index in 0..<64 {
            var corrupted = bits
            corrupted[index].toggle()
            XCTAssertNil(
                WatermarkPayload.from(bits: corrupted),
                "a payload with bit \(index) flipped was accepted"
            )
        }
    }

    /// The detector tries thousands of geometric hypotheses, so the payload
    /// has to reject noise essentially always or it would call every picture
    /// generated.
    func testNoiseIsNotMistakenForAPayload() {
        var accepted = 0
        for _ in 0..<50_000 {
            let bits = (0..<64).map { _ in Bool.random() }
            if WatermarkPayload.from(bits: bits) != nil { accepted += 1 }
        }
        XCTAssertEqual(accepted, 0, "random bit patterns were read as a payload")
    }

    func testPayloadRoundTrips() throws {
        for identifier: UInt32 in [0, 1, 0xFFFF, 0x8000, 0x1234] {
            let payload = WatermarkPayload(identifier: identifier)
            XCTAssertEqual(WatermarkPayload.from(bits: payload.bits), payload)
        }
    }

    // MARK: Carrying the mark

    func testTheMarkComesBackOut() throws {
        let payload = WatermarkPayload(identifier: 0x0123)
        let marked = try XCTUnwrap(InvisibleWatermark.embed(payload, into: texturedImage()))
        let found = try XCTUnwrap(InvisibleWatermark.detect(in: marked))
        XCTAssertEqual(found.payload, payload)
        XCTAssertEqual(found.kind, .tiled)
        XCTAssertGreaterThan(found.confidence, 0.6)
    }

    func testIdentifiersRoundTripExactly() throws {
        for identifier: UInt32 in [0, 1, 0xFFFF, 0x8000, 0x1234] {
            let payload = WatermarkPayload(identifier: identifier)
            let marked = try XCTUnwrap(
                InvisibleWatermark.embed(payload, into: texturedImage(width: 320, height: 320))
            )
            let found = try XCTUnwrap(InvisibleWatermark.detect(in: marked))
            XCTAssertEqual(found.payload.identifier, identifier)
        }
    }

    /// The point of the whole redesign: a block with nothing to hide a change
    /// behind is left alone, byte for byte. Earlier schemes wrote into those
    /// blocks anyway and put up to 52 levels of visible blotching on flat art.
    func testFlatBlocksAreNotTouchedAtAll() throws {
        let plain = texturedImage(width: 256, height: 256)
        // Paint a flat patch into the middle of an otherwise textured picture.
        var rgba = samples(plain)
        for y in 96..<160 {
            for x in 96..<160 {
                let i = (y * 256 + x) * 4
                rgba[i] = 90; rgba[i + 1] = 120; rgba[i + 2] = 160
            }
        }
        let withFlatPatch = makeImage(from: &rgba, 256, 256)
        let marked = try XCTUnwrap(
            InvisibleWatermark.embed(WatermarkPayload(identifier: 0x0444), into: withFlatPatch)
        )
        let before = samples(withFlatPatch), after = samples(marked)
        // Interior of the patch, away from its edges.
        for y in 104..<152 {
            for x in 104..<152 {
                let i = (y * 256 + x) * 4
                for channel in 0..<3 {
                    XCTAssertEqual(
                        before[i + channel], after[i + channel],
                        "a flat pixel at \(x),\(y) was altered"
                    )
                }
            }
        }
        XCTAssertNotNil(InvisibleWatermark.detect(in: marked), "the textured part still carries it")
    }

    /// Best effort has to include admitting when the effort is futile: a
    /// picture of almost entirely flat colour is left exactly as it was rather
    /// than altered for a mark that could never be read.
    func testAPictureWithNoTextureIsLeftAlone() throws {
        XCTAssertNil(InvisibleWatermark.embed(
            WatermarkPayload(identifier: 1), into: smoothImage(width: 512, height: 512)
        ))
        try withMarkingEnabled {
            let original = try encoded(smoothImage(width: 512, height: 512))
            XCTAssertEqual(InvisibleWatermark.markIfEnabled(original), original)
        }
    }

    // MARK: Surviving what happens to pictures

    /// A crop renumbers every block. The bit a block carries comes from its
    /// coordinates, so a crop only shifts the payload's phase — and the
    /// detector searches for it. The identifier is asserted, not merely that
    /// something was found: an earlier search took the first alignment that
    /// spelled the magic word and read one bit of the identifier wrong.
    func testTheMarkSurvivesCropping() throws {
        let payload = WatermarkPayload(identifier: 0x0123)
        let marked = try XCTUnwrap(
            InvisibleWatermark.embed(payload, into: texturedImage(width: 512, height: 512))
        )
        for (x, y, width, height) in [
            (1, 1, 511, 511), (3, 5, 504, 496), (17, 23, 472, 462), (37, 61, 256, 256),
        ] {
            let found = try XCTUnwrap(
                InvisibleWatermark.detect(in: try cropped(marked, x, y, width, height)),
                "lost the mark cropping \(x),\(y) to \(width)x\(height)"
            )
            XCTAssertEqual(found.payload, payload, "wrong identifier after crop \(x),\(y)")
        }
    }

    /// The amplitude is a fraction of JPEG's own quantisation table, so the
    /// mark and the compression are measured against the same ruler.
    func testTheMarkSurvivesJPEG() throws {
        let payload = WatermarkPayload(identifier: 0x00CE)
        let marked = try XCTUnwrap(
            InvisibleWatermark.embed(payload, into: texturedImage(width: 512, height: 512))
        )
        for quality in [0.8, 0.6, 0.5] {
            let found = try XCTUnwrap(
                try reread(try encoded(marked, as: .jpeg, quality: quality)),
                "lost the mark at JPEG quality \(Int(quality * 100))"
            )
            XCTAssertEqual(found.payload, payload)
        }
    }

    func testTheMarkSurvivesCroppingThenJPEG() throws {
        let payload = WatermarkPayload(identifier: 0x0CFE)
        let marked = try XCTUnwrap(
            InvisibleWatermark.embed(payload, into: texturedImage(width: 512, height: 512))
        )
        let found = try XCTUnwrap(
            try reread(try encoded(try cropped(marked, 17, 23, 472, 462), as: .jpeg, quality: 0.6))
        )
        XCTAssertEqual(found.payload, payload)
    }

    // MARK: Not crying wolf

    /// The detector tries 64 grid alignments and 16 tile phases each, so it
    /// gets a thousand chances to find a mark that is not there.
    func testSearchingDoesNotInventMarks() throws {
        for (width, height) in [(256, 256), (128, 96), (512, 512), (320, 240)] {
            XCTAssertNil(
                InvisibleWatermark.detect(in: texturedImage(width: width, height: height)),
                "invented a mark in an unmarked \(width)x\(height) picture"
            )
            XCTAssertNil(InvisibleWatermark.detect(in: smoothImage(width: width, height: height)))
        }
        let plain = texturedImage(width: 512, height: 512)
        XCTAssertNil(InvisibleWatermark.detect(in: try cropped(plain, 17, 23, 472, 462)))
    }

    // MARK: Marks written by earlier builds

    /// Writes the mark the way 7.1.9 and earlier did, numbered by raster order.
    private func embedLegacyRasterMark(
        _ payload: WatermarkPayload, into image: CGImage, byCoordinates: Bool = false
    ) throws -> CGImage {
        let width = image.width, height = image.height
        var rgba = samples(image)
        func luma(_ index: Int) -> Float {
            0.299 * Float(rgba[index * 4]) + 0.587 * Float(rgba[index * 4 + 1])
                + 0.114 * Float(rgba[index * 4 + 2])
        }
        let bits = payload.legacyBits
        var index = 0
        for blockY in stride(from: 0, to: height - 7, by: 8) {
            for blockX in stride(from: 0, to: width - 7, by: 8) {
                let bit = byCoordinates
                    ? bits[((blockY / 8) % 8) * 8 + ((blockX / 8) % 8)]
                    : bits[index % bits.count]
                index += 1
                var patch = [Float](repeating: 0, count: 64)
                for row in 0..<8 {
                    for column in 0..<8 {
                        patch[row * 8 + column] = luma((blockY + row) * width + blockX + column)
                    }
                }
                var coefficients = InvisibleWatermark.dct(patch)
                let mean = (coefficients[1 * 8 + 3] + coefficients[3 * 8 + 1]) / 2
                let half: Float = 8
                coefficients[1 * 8 + 3] = bit ? mean + half : mean - half
                coefficients[3 * 8 + 1] = bit ? mean - half : mean + half
                let updated = InvisibleWatermark.inverseDCT(coefficients)
                for row in 0..<8 {
                    for column in 0..<8 {
                        let pixel = (blockY + row) * width + blockX + column
                        let delta = updated[row * 8 + column] - patch[row * 8 + column]
                        for channel in 0..<3 {
                            let value = Float(rgba[pixel * 4 + channel]) + delta
                            rgba[pixel * 4 + channel] = UInt8(max(0, min(255, value.rounded())))
                        }
                    }
                }
            }
        }
        return makeImage(from: &rgba, width, height)
    }

    /// Pictures marked by earlier builds are already out there, and a detector
    /// that stopped recognising them would break the one promise this feature
    /// makes. Both earlier numbering schemes are still read.
    func testPicturesMarkedByEarlierBuildsStillRead() throws {
        let payload = WatermarkPayload(identifier: 0x7777_8888)
        let source = texturedImage(width: 512, height: 512)

        let raster = try embedLegacyRasterMark(payload, into: source)
        let fromRaster = try XCTUnwrap(InvisibleWatermark.detect(in: raster))
        XCTAssertEqual(fromRaster.payload, payload)
        XCTAssertEqual(fromRaster.kind, .legacyRaster)

        let byCoordinates = try embedLegacyRasterMark(payload, into: source, byCoordinates: true)
        let fromBlock = try XCTUnwrap(InvisibleWatermark.detect(in: byCoordinates))
        XCTAssertEqual(fromBlock.payload, payload)
        XCTAssertEqual(fromBlock.kind, .legacyBlock)
    }

    // MARK: What the reading says

    func testTheReadingSaysHowItWasFound() throws {
        let payload = WatermarkPayload(identifier: 0x0304)
        let marked = try XCTUnwrap(
            InvisibleWatermark.embed(payload, into: texturedImage(width: 512, height: 512))
        )
        let untouched = try XCTUnwrap(InvisibleWatermark.detect(in: marked))
        XCTAssertEqual(untouched.kind, .tiled)
        XCTAssertFalse(untouched.wasRealigned, "an untouched picture needs no re-alignment")
        XCTAssertEqual(untouched.coverage, 1, accuracy: 0.05)

        let crop = try XCTUnwrap(
            InvisibleWatermark.detect(in: try cropped(marked, 17, 23, 472, 462))
        )
        XCTAssertTrue(crop.wasRealigned, "a cropped picture has to be re-aligned to read")
    }

    // MARK: Mechanics

    /// The transform the scheme is built on has to be its own inverse, or a
    /// mark written in one basis is read in another.
    func testTheTransformRoundTrips() {
        var samples = [Float](repeating: 0, count: 64)
        for index in 0..<64 { samples[index] = Float((index * 37) % 251) }
        let restored = InvisibleWatermark.inverseDCT(InvisibleWatermark.dct(samples))
        for index in 0..<64 {
            XCTAssertEqual(restored[index], samples[index], accuracy: 0.01)
        }
    }

    func testPicturesTooSmallToCarryAMark() {
        XCTAssertNil(InvisibleWatermark.embed(
            WatermarkPayload(identifier: 1), into: texturedImage(width: 4, height: 4)
        ))
        XCTAssertNil(InvisibleWatermark.detect(in: texturedImage(width: 4, height: 4)))
    }

    // MARK: Marking encoded data

    func testMarkingEncodedDataPutsTheMarkIn() throws {
        try withMarkingEnabled {
            let marked = InvisibleWatermark.markIfEnabled(
                try encoded(texturedImage(width: 320, height: 320)), identifier: 0x00CE
            )
            let found = try XCTUnwrap(try reread(marked), "nothing marked the encoded picture")
            XCTAssertEqual(found.payload.identifier, 0x00CE)
        }
    }

    /// Several paths mark, and two can meet on one picture — the generator's
    /// own temp file and the copy on its way to storage. The second call has
    /// to leave the first one's identifier alone.
    func testMarkingIsIdempotent() throws {
        try withMarkingEnabled {
            let once = InvisibleWatermark.markIfEnabled(
                try encoded(texturedImage(width: 320, height: 320)), identifier: 0x0F0D
            )
            let twice = InvisibleWatermark.markIfEnabled(once, identifier: 0x1111)
            XCTAssertEqual(twice, once, "a second pass rewrote an already-marked picture")
            XCTAssertEqual(try XCTUnwrap(try reread(twice)).payload.identifier, 0x0F0D)
        }
    }

    func testMarkingReportsPNGBytes() throws {
        try withMarkingEnabled {
            let jpeg = try encoded(texturedImage(width: 320, height: 320), as: .jpeg, quality: 0.9)
            XCTAssertFalse(InvisibleWatermark.isPNG(jpeg))
            XCTAssertTrue(InvisibleWatermark.isPNG(InvisibleWatermark.markIfEnabled(jpeg)))
        }
    }

    func testMarkingHonoursTheSetting() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: InvisibleWatermark.settingsKey)
        defaults.set(false, forKey: InvisibleWatermark.settingsKey)
        defer {
            if let previous { defaults.set(previous, forKey: InvisibleWatermark.settingsKey) }
            else { defaults.removeObject(forKey: InvisibleWatermark.settingsKey) }
        }
        let original = try encoded(texturedImage(width: 320, height: 320))
        XCTAssertEqual(InvisibleWatermark.markIfEnabled(original), original)
    }

    /// Data that is not a picture at all — an mp4 from a video model reaching
    /// a shared path, say — comes back untouched rather than lost.
    func testMarkingLeavesNonPicturesAlone() throws {
        withMarkingEnabled {
            let notAPicture = Data("ftypisomnot a picture at all".utf8)
            XCTAssertEqual(InvisibleWatermark.markIfEnabled(notAPicture), notAPicture)
        }
    }
}


final class ColorizerTests: XCTestCase {

    /// Lab is only useful here if it round-trips: a colour that shifts on the
    /// way out would show up as a cast over the whole picture rather than as an
    /// obvious failure.
    func testLabRoundTripsThroughRGB() {
        let samples: [(UInt8, UInt8, UInt8)] = [
            (0, 0, 0), (255, 255, 255), (128, 128, 128),
            (220, 30, 40), (20, 120, 200), (90, 200, 90), (250, 200, 40)
        ]
        for (r, g, b) in samples {
            let l = Colorizer.lightness(r, g, b)
            // The model supplies a and b; here they come from the same
            // conversion, so a faithful round trip must return the original.
            let (ar, ag, ab) = labComponents(r, g, b)
            _ = ar
            let (r2, g2, b2) = Colorizer.rgb(l: l, a: ag, b: ab)
            XCTAssertLessThanOrEqual(abs(Int(r) - Int(r2)), 2, "red drifted for \(r),\(g),\(b)")
            XCTAssertLessThanOrEqual(abs(Int(g) - Int(g2)), 2, "green drifted for \(r),\(g),\(b)")
            XCTAssertLessThanOrEqual(abs(Int(b) - Int(b2)), 2, "blue drifted for \(r),\(g),\(b)")
        }
    }

    /// Reference sRGB→Lab, used only to produce the a and b the model would.
    private func labComponents(_ r8: UInt8, _ g8: UInt8, _ b8: UInt8) -> (Float, Float, Float) {
        func linear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4) }
        func pivot(_ t: Float) -> Float { t > 0.008856 ? powf(t, 1.0 / 3) : (7.787 * t + 16.0 / 116) }
        let r = linear(Float(r8) / 255), g = linear(Float(g8) / 255), b = linear(Float(b8) / 255)
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        let fx = pivot(x), fy = pivot(y), fz = pivot(z)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// Lightness has to match the definition the network was trained on, or
    /// every prediction is made from the wrong input.
    func testLightnessSpansTheFullRange() {
        XCTAssertEqual(Colorizer.lightness(0, 0, 0), 0, accuracy: 0.01)
        XCTAssertEqual(Colorizer.lightness(255, 255, 255), 100, accuracy: 0.01)
        XCTAssertGreaterThan(Colorizer.lightness(255, 255, 255), Colorizer.lightness(128, 128, 128))
    }

    /// Colour is returned at the model's size and has to be stretched back over
    /// the original picture. The corners must land on the corners, or the whole
    /// image is tinted with a shifted copy of itself.
    func testResamplingKeepsTheCorners() {
        let source: [Float] = [0, 10, 20, 30]  // 2x2
        let bigger = Colorizer.resample(source, from: (2, 2), to: (5, 5))
        XCTAssertEqual(bigger.first!, 0, accuracy: 0.001)
        XCTAssertEqual(bigger.last!, 30, accuracy: 0.001)
        XCTAssertEqual(bigger[4], 10, accuracy: 0.001, "top-right corner")
        XCTAssertEqual(bigger[20], 20, accuracy: 0.001, "bottom-left corner")

        let same = Colorizer.resample(source, from: (2, 2), to: (2, 2))
        XCTAssertEqual(same, source)
    }

    /// Shrinking and growing both have to work — one direction for the input,
    /// the other for the colour coming back.
    func testResamplingBothWays() {
        var gradient = [Float](repeating: 0, count: 64 * 64)
        for row in 0..<64 {
            for column in 0..<64 { gradient[row * 64 + column] = Float(column) }
        }
        let small = Colorizer.resample(gradient, from: (64, 64), to: (16, 16))
        XCTAssertEqual(small.count, 256)
        XCTAssertEqual(small[0], 0, accuracy: 0.001)
        XCTAssertEqual(small[15], 63, accuracy: 0.001)

        let back = Colorizer.resample(small, from: (16, 16), to: (64, 64))
        XCTAssertEqual(back.count, 4096)
        XCTAssertEqual(back[0], 0, accuracy: 0.001)
        XCTAssertEqual(back[63], 63, accuracy: 0.001)
    }
}

final class StoryboardTests: XCTestCase {

    /// A model asked for JSON returns it wrapped in prose or a fenced block
    /// about as often as not. Failing on that would make the feature feel
    /// unreliable for a reason that has nothing to do with the idea.
    func testShotListSurvivesTheWrappingModelsAddAnyway() {
        let bare = """
        [{"description":"A lighthouse at dusk","action":"the beam sweeps left","narration":"It had stood there eighty years."}]
        """
        let fenced = "Sure! Here's the shot list:\n```json\n\(bare)\n```\nLet me know if you'd like changes."
        let chatty = "Of course.\n\(bare)\nThat should work nicely."

        for reply in [bare, fenced, chatty] {
            let shots = StoryboardDrafter.parse(reply)
            XCTAssertEqual(shots.count, 1, "failed on: \(reply.prefix(30))")
            XCTAssertEqual(shots.first?.description, "A lighthouse at dusk")
            XCTAssertEqual(shots.first?.action, "the beam sweeps left")
        }
    }

    /// Optional fields really are optional, and a shot with no description is
    /// not a shot.
    func testPartialAndEmptyShots() {
        let shots = StoryboardDrafter.parse("""
        [{"description":"A gull on a post"},
         {"description":"   "},
         {"description":"Waves","action":"","narration":""}]
        """)
        XCTAssertEqual(shots.count, 2)
        XCTAssertEqual(shots.first?.action, "")
        XCTAssertTrue(StoryboardDrafter.parse("no json here at all").isEmpty)
        XCTAssertTrue(StoryboardDrafter.parse("").isEmpty)
    }

    /// The model sees one sentence, not fields — but an empty action must not
    /// leave a dangling comma on the end of the prompt.
    func testPromptJoinsTheShotAndItsAction() {
        var segment = StoryboardSegment(description: "A lighthouse at dusk")
        XCTAssertEqual(segment.prompt, "A lighthouse at dusk")

        segment.action = "the beam sweeps left"
        XCTAssertEqual(segment.prompt, "A lighthouse at dusk, the beam sweeps left")

        segment.action = "   "
        XCTAssertEqual(segment.prompt, "A lighthouse at dusk")
    }

    /// Regenerating one shot must replace that shot and leave the others alone
    /// — the whole reason the film is kept as separate pieces.
    func testReplacingOneShotLeavesTheRestUntouched() {
        var board = Storyboard(title: "Test")
        board.segments = (1...3).map { StoryboardSegment(description: "Shot \($0)") }
        let untouched = board.segments[0]
        let last = board.segments[2]

        var middle = board.segments[1]
        middle.description = "Rewritten"
        middle.state = .ready
        middle.clipFilename = "shot.mp4"
        board.replace(middle)

        XCTAssertEqual(board.segments[0], untouched)
        XCTAssertEqual(board.segments[2], last)
        XCTAssertEqual(board.segments[1].description, "Rewritten")
        XCTAssertTrue(board.segments[1].isReady)

        // A shot that isn't in this film changes nothing.
        board.replace(StoryboardSegment(description: "Stranger"))
        XCTAssertEqual(board.segments.count, 3)
    }

    /// Continuity hands each shot the frame before it, so the previous shot has
    /// to be findable — and the first shot must have nothing to inherit.
    func testEachShotKnowsTheOneBeforeIt() {
        var board = Storyboard(title: "Test")
        board.segments = (1...3).map { StoryboardSegment(description: "Shot \($0)") }

        XCTAssertNil(board.segment(before: board.segments[0].id), "the first shot has no predecessor")
        XCTAssertEqual(board.segment(before: board.segments[1].id)?.description, "Shot 1")
        XCTAssertEqual(board.segment(before: board.segments[2].id)?.description, "Shot 2")
        XCTAssertNil(board.segment(before: UUID()))
    }

    /// Assembling a partial film is deliberate — it is how someone watches what
    /// they have and decides what to fix.
    func testPartialFilmsAreAssemblableButNotComplete() {
        var board = Storyboard(title: "Test")
        board.segments = (1...3).map { StoryboardSegment(description: "Shot \($0)") }
        XCTAssertFalse(board.isAssemblable)
        XCTAssertFalse(board.isComplete)

        var first = board.segments[0]
        first.state = .ready
        first.clipFilename = "one.mp4"
        board.replace(first)
        XCTAssertTrue(board.isAssemblable, "one finished shot is enough to watch")
        XCTAssertFalse(board.isComplete)

        for index in 1..<3 {
            var segment = board.segments[index]
            segment.state = .ready
            segment.clipFilename = "shot.mp4"
            board.replace(segment)
        }
        XCTAssertTrue(board.isComplete)

        // "Ready" without a clip is not ready.
        var broken = board.segments[0]
        broken.clipFilename = nil
        board.replace(broken)
        XCTAssertFalse(board.isComplete)
    }

    func testDurationsAddUp() {
        var board = Storyboard(title: "Test")
        board.segments = [
            StoryboardSegment(description: "a", frames: 33, framesPerSecond: 16),
            StoryboardSegment(description: "b", frames: 17, framesPerSecond: 16)
        ]
        XCTAssertEqual(board.segments[0].duration, 33.0 / 16, accuracy: 0.001)
        XCTAssertEqual(board.totalDuration, 50.0 / 16, accuracy: 0.001)
    }

    /// The instruction and the parser have to agree about the field names, or
    /// drafting silently returns nothing.
    func testTheInstructionAsksForWhatTheParserReads() {
        let instruction = StoryboardDrafter.instruction(premise: "a storm at sea", shots: 4)
        XCTAssertTrue(instruction.contains("a storm at sea"))
        XCTAssertTrue(instruction.contains("4 short shots"))
        for field in ["description", "action", "narration"] {
            XCTAssertTrue(instruction.contains("\"\(field)\""), "instruction never mentions \(field)")
        }
    }
}

final class VideoPipelineTests: XCTestCase {

    /// Order is not the user's problem, so it has to be right whatever order
    /// the operations were picked in: fields rebuilt while they still exist,
    /// damage removed before anything magnifies it, invented frames made from
    /// finished ones.
    func testOperationsAreSortedIntoTheOnlyOrderThatWorks() {
        // NAFNet is the offered denoiser; DnCNN was withheld from the catalog
        // (2026-09-16), and a model the catalog does not offer has no role.
        let scrambled: [VideoOperation] = [
            .interpolate(multiplier: 2),
            .model(MediaModelCatalog.realESRGANx4.id),
            .colorize,
            .model(MediaModelCatalog.nafnet.id),
            .deinterlace(.topFieldFirst)
        ]
        let ordered = orderedForPipeline(scrambled).map(\.id)
        XCTAssertEqual(ordered, [
            "deinterlace-topFieldFirst",
            "model-\(MediaModelCatalog.nafnet.id)",
            "colorize",
            "model-realesrgan-x4plus",
            "interpolate-2"
        ])
    }

    /// Two operations at the same stage have no principled order between them,
    /// so they must keep the order they were chosen in rather than being
    /// rearranged behind the user's back.
    func testEqualStagesKeepTheOrderTheyWereChosenIn() {
        // Denoise and deblur are both restorers (stage 1).
        let denoise = "model-\(MediaModelCatalog.nafnet.id)"
        let deblur = "model-\(MediaModelCatalog.nafnetDeblur.id)"
        let first: [VideoOperation] = [
            .model(MediaModelCatalog.nafnet.id), .model(MediaModelCatalog.nafnetDeblur.id)
        ]
        XCTAssertEqual(orderedForPipeline(first).map(\.id), [denoise, deblur])
        XCTAssertEqual(orderedForPipeline(first.reversed()).map(\.id), [deblur, denoise])
    }

    /// Only interpolation changes how many frames there are, which is what
    /// makes it a separate pass rather than a step in the frame loop.
    func testOnlyInterpolationIsTemporal() {
        XCTAssertTrue(VideoOperation.interpolate(multiplier: 4).isTemporal)
        for operation: VideoOperation in [
            .deinterlace(.bottomFieldFirst), .colorize, .model(MediaModelCatalog.faceRestore.id)
        ] {
            XCTAssertFalse(operation.isTemporal, "\(operation.label) should not be temporal")
        }
    }

    func testEmptyAndSingleOperationLists() {
        XCTAssertTrue(orderedForPipeline([]).isEmpty)
        XCTAssertEqual(orderedForPipeline([.colorize]).map(\.id), ["colorize"])
    }

    /// Upscaling has to run after restoration: magnifying damage makes more
    /// damage, and no later step removes it.
    func testUpscalingComesAfterRestoration() {
        let ordered = orderedForPipeline([
            .model(MediaModelCatalog.realESRGANx4.id),
            .model(MediaModelCatalog.faceRestore.id)
        ])
        XCTAssertEqual(ordered.first?.id, "model-facerestore-lite")
        XCTAssertEqual(ordered.last?.id, "model-realesrgan-x4plus")
    }
}

final class PhotoRestorerTests: XCTestCase {

    private let width = 128
    private let height = 128

    /// Flat sky with a thin bright scratch through it.
    private func scratched() -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            for channel in 0..<3 { rgba[index * 4 + channel] = 120 }
        }
        for y in 0..<height {
            let x = width / 3 + y / 8
            guard x < width else { continue }
            for channel in 0..<3 { rgba[(y * width + x) * 4 + channel] = 250 }
        }
        return rgba
    }

    /// Dense texture and no damage at all — the case the first version of this
    /// detector failed, flagging a quarter of the picture as scratches.
    private func textured() -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = UInt8((x &* 37 &+ y &* 61) % 256)
                for channel in 0..<3 { rgba[(y * width + x) * 4 + channel] = value }
            }
        }
        return rgba
    }

    private func flaggedFraction(_ rgba: [UInt8], _ sensitivity: RestorationSensitivity) -> Float {
        let mask = PhotoRestorer.damageMask(
            rgba: rgba, width: width, height: height, sensitivity: sensitivity
        )
        return Float(mask.reduce(0) { $0 + ($1 > 127 ? 1 : 0) }) / Float(width * height)
    }

    func testAScratchInFlatSkyIsFound() {
        let mask = PhotoRestorer.damageMask(
            rgba: scratched(), width: width, height: height, sensitivity: .normal
        )
        var found = 0
        for y in 0..<height {
            let x = width / 3 + y / 8
            guard x < width else { continue }
            if mask[y * width + x] > 127 { found += 1 }
        }
        XCTAssertGreaterThan(Float(found) / Float(height), 0.8, "most of the scratch should be found")
    }

    /// The regression that matters: texture is not damage. An absolute
    /// threshold called a quarter of a photograph damaged, and inpainting that
    /// left the result further from the original than the damage had.
    func testTextureIsNotMistakenForDamage() {
        for sensitivity in RestorationSensitivity.allCases {
            let fraction = flaggedFraction(textured(), sensitivity)
            XCTAssertLessThan(
                fraction, 0.05,
                "\(sensitivity.rawValue) called \(Int(fraction * 100))% of clean texture damaged"
            )
        }
    }

    /// An undamaged flat area gives the inpainter nothing to do.
    func testCleanFlatAreasAreLeftAlone() {
        var flat = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            for channel in 0..<3 { flat[index * 4 + channel] = 128 }
        }
        XCTAssertLessThan(flaggedFraction(flat, .heavy), 0.01)
    }

    /// The sensitivities have to mean something, in the order they are offered.
    func testHeavierSettingsFlagMore() {
        let rgba = scratched()
        let light = flaggedFraction(rgba, .light)
        let normal = flaggedFraction(rgba, .normal)
        let heavy = flaggedFraction(rgba, .heavy)
        XCTAssertLessThanOrEqual(light, normal)
        XCTAssertLessThanOrEqual(normal, heavy)
    }
}

final class DispatchQueueETATests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func prompt(
        _ status: QueuedPrompt.PromptStatus,
        startedSecondsAgo: TimeInterval? = nil,
        ranFor: TimeInterval? = nil
    ) -> QueuedPrompt {
        var prompt = QueuedPrompt(prompt: "test")
        prompt.status = status
        if let startedSecondsAgo {
            prompt.startedAt = now.addingTimeInterval(-startedSecondsAgo)
        }
        if let ranFor, let started = prompt.startedAt {
            prompt.completedAt = started.addingTimeInterval(ranFor)
        }
        return prompt
    }

    func testAveragesFinishedRunsForWaitingPrompts() {
        let prompts = [
            prompt(.completed, startedSecondsAgo: 300, ranFor: 40),
            prompt(.completed, startedSecondsAgo: 200, ranFor: 60),
            prompt(.queued),
            prompt(.queued)
        ]
        // Average of 40 and 60 is 50; two waiting prompts is 100s.
        let eta = QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: nil)
        XCTAssertEqual(try XCTUnwrap(eta), 100, accuracy: 0.001)
    }

    func testLiveEstimateIsAddedToTheWaitingWork() {
        let prompts = [
            prompt(.completed, startedSecondsAgo: 300, ranFor: 50),
            prompt(.processing, startedSecondsAgo: 10),
            prompt(.queued)
        ]
        let eta = QueuedPrompt.QueueETA.estimate(
            prompts: prompts, liveRemaining: 12, now: now, fallbackAverage: nil
        )
        // 12s left on the running one + 50s for the one still waiting.
        XCTAssertEqual(try XCTUnwrap(eta), 62, accuracy: 0.001)
    }

    /// A remote batch has no live progress, so the running prompt is estimated
    /// from the average minus however long it has been going.
    func testRunningPromptFallsBackToAverageMinusElapsed() {
        let prompts = [
            prompt(.completed, startedSecondsAgo: 600, ranFor: 100),
            prompt(.processing, startedSecondsAgo: 30)
        ]
        let eta = QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: nil)
        XCTAssertEqual(try XCTUnwrap(eta), 70, accuracy: 0.001)
    }

    func testOverrunningPromptKeepsAFloorInsteadOfHittingZero() {
        let prompts = [
            prompt(.completed, startedSecondsAgo: 600, ranFor: 100),
            prompt(.processing, startedSecondsAgo: 500)
        ]
        let eta = try? XCTUnwrap(QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: nil))
        XCTAssertEqual(eta ?? 0, 10, accuracy: 0.001, "a long-running prompt should not read as finished")
    }

    func testFallsBackToTheStoredAverageOnAFreshBatch() {
        let prompts = [prompt(.queued), prompt(.queued), prompt(.queued)]
        let eta = QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: 25)
        XCTAssertEqual(try XCTUnwrap(eta), 75, accuracy: 0.001)
    }

    func testNoEstimateWithoutAnyHistory() {
        let prompts = [prompt(.queued), prompt(.processing, startedSecondsAgo: 5)]
        XCTAssertNil(QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: nil))
    }

    func testCompletedQueueHasNoEstimate() {
        let prompts = [prompt(.completed, startedSecondsAgo: 300, ranFor: 40)]
        XCTAssertNil(QueuedPrompt.QueueETA.estimate(prompts: prompts, now: now, fallbackAverage: 40))
    }

    func testFormatting() {
        XCTAssertEqual(QueuedPrompt.QueueETA.format(45), "45s")
        XCTAssertEqual(QueuedPrompt.QueueETA.format(90), "1m 30s")
        XCTAssertEqual(QueuedPrompt.QueueETA.format(120), "2m")
        XCTAssertEqual(QueuedPrompt.QueueETA.format(3720), "1h 2m")
    }
}

final class DrawThingsProgressTests: XCTestCase {

    private func samplingResponse(step: Int32) -> ImageGenerationResponse {
        var sampling = ImageGenerationSignpostProto.Sampling()
        sampling.step = step
        var signpost = ImageGenerationSignpostProto()
        signpost.sampling = sampling
        var response = ImageGenerationResponse()
        response.currentSignpost = signpost
        return response
    }

    func testProgressAdvancesWithSamplingSteps() {
        var tracker = DrawThingsProgressTracker(estimatedSteps: 10, latentFamily: .stableDiffusionXL)
        let progress = tracker.update(with: samplingResponse(step: 5))

        XCTAssertEqual(progress?.stage, .sampling)
        XCTAssertEqual(progress?.step, 5)
        XCTAssertEqual(progress?.totalSteps, 10)
        XCTAssertEqual(progress?.fractionCompleted ?? 0, 0.48, accuracy: 0.05)
    }

    /// Draw Things rounds the image-to-image schedule its own way, so a step
    /// past the estimate has to raise the total rather than overflow the bar.
    func testTotalGrowsWhenTheServerRunsMoreStepsThanExpected() {
        var tracker = DrawThingsProgressTracker(estimatedSteps: 4, latentFamily: .stableDiffusionXL)
        _ = tracker.update(with: samplingResponse(step: 4))
        let progress = tracker.update(with: samplingResponse(step: 6))

        XCTAssertEqual(progress?.totalSteps, 6)
        XCTAssertLessThanOrEqual(progress?.fractionCompleted ?? 0, 1.0)
    }

    func testDecodeSignpostCompletesSampling() {
        var tracker = DrawThingsProgressTracker(estimatedSteps: 8, latentFamily: .stableDiffusionXL)
        _ = tracker.update(with: samplingResponse(step: 8))

        var response = ImageGenerationResponse()
        var signpost = ImageGenerationSignpostProto()
        signpost.imageDecoded = ImageGenerationSignpostProto.ImageDecoded()
        response.currentSignpost = signpost

        let progress = tracker.update(with: response)
        XCTAssertEqual(progress?.stage, .decoding)
        XCTAssertNil(progress?.estimatedTimeRemaining)
    }

    func testStatusTextReadsAsProgress() {
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.step = 3
        progress.totalSteps = 20
        progress.estimatedTimeRemaining = 95

        XCTAssertEqual(progress.statusText, "Generating 3/20 · 1m 35s left")
    }
}
