//
//  DrawThingsTransportTests.swift
//  AriTests
//
//  The Draw Things gRPC client over its real URLSession transport, answered
//  by ProviderStub with gRPC-framed protobuf bodies: the catalog (Echo), file
//  existence, a full image generation with signposts, previews and the final
//  tensor, and how each kind of failure — HTTP status, trailers-only status,
//  in-band trailers, compressed frames, silence, a dead socket — reaches the
//  caller. Also the app-side wrapper that turns a generation into a file.
//

import XCTest
import CoreGraphics
import SwiftProtobuf
@testable import Ari

final class DrawThingsTransportTests: XCTestCase {

    private var defaults: SavedDefaults!

    override func setUp() {
        super.setUp()
        defaults = SavedDefaults(["availableDrawThingsModels", "DrawThings_Catalog", "DrawThings_Server_URL",
                                     "SelectedDrawThingsModel", "DrawThings_AdvancedSettings"])
        ProviderStub.install()
    }

    override func tearDown() {
        ProviderStub.uninstall()
        defaults.restore()
        super.tearDown()
    }

    // MARK: helpers

    private func trailers(_ status: Int, _ message: String? = nil) -> Data {
        var text = "grpc-status: \(status)\r\n"
        if let message { text += "grpc-message: \(message)\r\n" }
        var frame = DrawThingsFraming.frame(Data(text.utf8))
        frame[frame.startIndex] = 0x80
        return frame
    }

    private func grpcBody(_ messages: [Data], status: Int = 0) -> ProviderStub.Reply {
        var body = Data()
        for message in messages { body.append(DrawThingsFraming.frame(message)) }
        body.append(trailers(status))
        return .data(body, headers: ["Content-Type": "application/grpc"])
    }

    private func echoReply(files: [String], models: [[String: Any]] = [], loras: [[String: Any]] = []) throws -> Data {
        var reply = EchoReply()
        reply.files = files
        if !models.isEmpty || !loras.isEmpty {
            var override = MetadataOverride()
            override.models = try JSONSerialization.data(withJSONObject: models)
            override.loras = try JSONSerialization.data(withJSONObject: loras)
            reply.override = override
        }
        return try reply.serializedData()
    }

    private func image(width: Int = 64, height: Int = 64) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func signpost(_ build: (inout ImageGenerationSignpostProto) -> Void) -> ImageGenerationResponse {
        var response = ImageGenerationResponse()
        var proto = ImageGenerationSignpostProto()
        build(&proto)
        response.currentSignpost = proto
        return response
    }

    private func sampling(_ step: Int32) -> ImageGenerationResponse {
        signpost { proto in
            var sampling = ImageGenerationSignpostProto.Sampling()
            sampling.step = step
            proto.sampling = sampling
        }
    }

    private func generationStream(frames: Int = 1) throws -> ProviderStub.Reply {
        var messages: [ImageGenerationResponse] = []
        var download = ImageGenerationResponse()
        var remote = RemoteDownloadResponse()
        remote.bytesReceived = 50
        remote.bytesExpected = 100
        download.remoteDownload = remote
        messages.append(download)
        messages.append(signpost { $0.textEncoded = .init() })
        messages.append(signpost { $0.imageEncoded = .init() })
        messages.append(sampling(1))
        messages.append(sampling(2))
        messages.append(signpost { $0.imageDecoded = .init() })
        messages.append(signpost { $0.faceRestored = .init() })
        messages.append(signpost { $0.imageUpscaled = .init() })
        var size = ImageGenerationResponse()
        size.downloadSize = 4096
        messages.append(size)
        var result = ImageGenerationResponse()
        let tensor = try XCTUnwrap(DrawThingsTensor.encode(image(), width: 64, height: 64))
        result.generatedImages = Array(repeating: tensor, count: frames)
        messages.append(result)
        return grpcBody(try messages.map { try $0.serializedData() })
    }

    private func expectDrawThingsError(_ work: () async throws -> Void, _ check: (DrawThingsError) -> Void,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("expected an error", file: file, line: line)
        } catch let error as DrawThingsError {
            check(error)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    // MARK: - Catalog

    func testEchoBuildsTheCatalogAndCachesIt() async throws {
        let reply = try echoReply(
            files: ["sd_xl_base_1.0_f16.ckpt", "flux_1_schnell_q8p.ckpt", "clip_vit_l14_f16.ckpt", "t5_xxl_encoder_q6p.ckpt",
                    "wan_v2.2_5b_ti2v_q8p.ckpt"],
            models: [["file": "wan_v2.2_5b_ti2v_q8p.ckpt", "name": "Wan 2.2 5B", "version": "wan_v2.2_5b",
                      "default_scale": 12, "text_encoder": "t5_xxl_encoder_q6p.ckpt"]],
            loras: [["file": "detail_lora_f16.ckpt", "name": ""]])
        ProviderStub.enqueue(grpcBody([reply]))
        let client = DrawThingsGRPCClientV2(baseURL: "http://192.168.1.50:7888", sharedSecret: "s3cret")
        let catalog = try await client.fetchCatalog()

        XCTAssertEqual(catalog.models.map(\.file).sorted(),
                       ["flux_1_schnell_q8p.ckpt", "sd_xl_base_1.0_f16.ckpt", "wan_v2.2_5b_ti2v_q8p.ckpt"],
                       "encoders the metadata points at are not models")
        XCTAssertEqual(catalog.model(forFile: "wan_v2.2_5b_ti2v_q8p.ckpt")?.defaultPixelSize, 768)
        XCTAssertTrue(catalog.model(forFile: "wan_v2.2_5b_ti2v_q8p.ckpt")?.isVideo == true)
        XCTAssertEqual(catalog.loras.first?.name, "Detail Lora", "an empty name is prettified from the file")
        XCTAssertEqual(DrawThingsGRPCClientV2.cachedCatalog()?.models.count, 3)
        XCTAssertEqual((UserDefaults.standard.dictionary(forKey: "availableDrawThingsModels") as? [String: String])?["wan_v2.2_5b_ti2v_q8p.ckpt"],
                       "Wan 2.2 5B")

        let sent = try XCTUnwrap(ProviderStub.last)
        XCTAssertEqual(sent.url, "http://192.168.1.50:7888/ImageGenerationService/Echo")
        XCTAssertEqual(sent.header("Content-Type"), "application/grpc")
        XCTAssertEqual(sent.header("TE"), "trailers")
        var buffer = sent.body
        guard case .message(let payload)? = try DrawThingsFraming.drain(&buffer).first else { return XCTFail("unframed request") }
        let request = try EchoRequest(serializedBytes: payload)
        XCTAssertEqual(request.name, "Ari")
        XCTAssertEqual(request.sharedSecret, "s3cret")
    }

    func testModelListingWrappers() async throws {
        ProviderStub.enqueue(grpcBody([try echoReply(files: ["sd_v1.5_f16.ckpt"])]))
        let models = try await DrawThingsGRPCClientV2().fetchModelsThrowing()
        XCTAssertEqual(models, ["sd_v1.5_f16.ckpt": "SD V1.5"])

        ProviderStub.enqueue(.failure(URLError(.cannotConnectToHost)))
        let none = await DrawThingsGRPCClientV2().fetchModels()
        XCTAssertEqual(none, [:])

        UserDefaults.standard.set("http://127.0.0.1:7888", forKey: "DrawThings_Server_URL")
        ProviderStub.enqueue(grpcBody([try echoReply(files: ["sd_v1.5_f16.ckpt"])]))
        let viaApp = await CloudModelClient().fetchDrawThingsModels()
        XCTAssertEqual(viaApp.count, 1)
        ProviderStub.enqueue(grpcBody([try echoReply(files: [])]))
        let catalog = try await CloudModelClient().fetchDrawThingsCatalog()
        XCTAssertTrue(catalog.serverReportedNothing)
    }

    func testAnInvalidServerURLClearsTheCachedModelList() async {
        UserDefaults.standard.set(["x": "y"], forKey: "availableDrawThingsModels")
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2(baseURL: "http://8.8.8.8:7888").fetchCatalog() }) {
            guard case .invalidServerURL = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "availableDrawThingsModels")?.count, 0)
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2(baseURL: "nope").filesExist(["a"]) }) {
            guard case .invalidServerURL = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testFilesExistPairsNamesWithAnswers() async throws {
        var response = FileExistenceResponse()
        response.files = ["a.ckpt", "b.ckpt", "c.ckpt"]
        response.existences = [true, false]
        ProviderStub.enqueue(grpcBody([try response.serializedData()]))
        let result = try await DrawThingsGRPCClientV2(sharedSecret: "k").filesExist(["a.ckpt", "b.ckpt", "c.ckpt"])
        XCTAssertEqual(result, ["a.ckpt": true, "b.ckpt": false], "a file with no answer is left out")
        XCTAssertTrue(ProviderStub.last?.url.hasSuffix("/ImageGenerationService/FilesExist") == true)

        ProviderStub.enqueue(grpcBody([]))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().filesExist(["a"]) }) {
            guard case .invalidResponse = $0 else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Failures

    func testEachKindOfServerFailureIsReportedDistinctly() async throws {
        ProviderStub.enqueue(.data(Data(), headers: ["grpc-status": "16", "grpc-message": "shared%20secret%20missing"]))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .serverError(16, "shared secret missing") = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue($0.localizedDescription.contains("UNAUTHENTICATED"))
        }

        ProviderStub.enqueue(.data(Data(), status: 503))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .networkError("HTTP 503") = $0 else { return XCTFail("\($0)") }
        }

        ProviderStub.enqueue(grpcBody([], status: 13))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .serverError(13, "no detail") = $0 else { return XCTFail("\($0)") }
        }

        ProviderStub.enqueue(grpcBody([]))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .invalidResponse = $0 else { return XCTFail("\($0)") }
        }

        var compressed = DrawThingsFraming.frame(Data(repeating: 7, count: 30))
        compressed[compressed.startIndex] = 0x01
        ProviderStub.enqueue(.data(compressed))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .compressionUnsupported = $0 else { return XCTFail("\($0)") }
        }

        ProviderStub.enqueue(.failure(URLError(.timedOut)))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .serverSilent = $0 else { return XCTFail("\($0)") }
        }

        ProviderStub.enqueue(.failure(URLError(.cannotConnectToHost)))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().fetchCatalog() }) {
            guard case .networkError = $0 else { return XCTFail("\($0)") }
        }
    }

    func testErrorTextNamesEveryGRPCStatus() {
        let names = (0...17).map(DrawThingsError.statusName)
        XCTAssertEqual(names.first, "OK")
        XCTAssertEqual(names[16], "UNAUTHENTICATED")
        XCTAssertEqual(names[17], "UNKNOWN_STATUS")
        XCTAssertEqual(Set(names).count, 18)
        let messages = [DrawThingsError.invalidServerURL, .networkError("x"), .invalidResponse, .compressionUnsupported,
                        .noImageReturned, .serverSilent].compactMap(\.errorDescription)
        XCTAssertEqual(Set(messages).count, 6)
    }

    // MARK: - Generation

    func testGenerationReportsEveryStageAndReturnsThePicture() async throws {
        ProviderStub.enqueue(try generationStream())
        var request = DrawThingsGenerationRequest()
        request.prompt = "a green field"
        request.negativePrompt = "blurry"
        request.steps = 2
        request.width = 64
        request.height = 64
        request.modelFile = "sd_xl_base_1.0_f16.ckpt"
        request.inputImage = image().drawThingsPNGData()
        request.maskImage = image().drawThingsPNGData()

        var stages: [DrawThingsStage] = []
        var result: DrawThingsResult?
        for try await event in DrawThingsGRPCClientV2(sharedSecret: "s").generate(request) {
            switch event {
            case .progress(let progress): stages.append(progress.stage)
            case .completed(let done): result = done
            }
        }
        XCTAssertEqual(stages, [.connecting, .downloadingModel, .encodingText, .encodingImage, .sampling, .sampling,
                                .decoding, .restoringFaces, .upscaling, .receiving, .finished])
        let picture = try XCTUnwrap(result)
        XCTAssertEqual(picture.frames.count, 1)
        XCTAssertFalse(picture.isVideo)
        XCTAssertTrue(picture.frames[0].starts(with: [0x89, 0x50, 0x4E, 0x47]), "frames come back as PNG")

        var buffer = try XCTUnwrap(ProviderStub.last?.body)
        guard case .message(let payload)? = try DrawThingsFraming.drain(&buffer).first else { return XCTFail("unframed") }
        let sent = try ImageGenerationRequest(serializedBytes: payload)
        XCTAssertEqual(sent.prompt, "a green field")
        XCTAssertEqual(sent.negativePrompt, "blurry")
        XCTAssertEqual(sent.user, "Ari")
        XCTAssertEqual(sent.sharedSecret, "s")
        XCTAssertTrue(sent.hasImage)
        XCTAssertTrue(sent.hasMask)
        XCTAssertEqual(sent.scaleFactor, 1, "0 crashes gRPCServerCLI")
        XCTAssertFalse(sent.configuration.isEmpty)
    }

    func testGenerationWithoutAPictureIsAnError() async throws {
        ProviderStub.enqueue(grpcBody([try sampling(1).serializedData()]))
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().generateFrames(DrawThingsGenerationRequest()) }) {
            guard case .noImageReturned = $0 else { return XCTFail("\($0)") }
        }

        var request = DrawThingsGenerationRequest()
        request.inputImage = Data("not an image".utf8)
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2().generateFrames(request) }) {
            guard case .invalidResponse = $0 else { return XCTFail("\($0)") }
        }
        await expectDrawThingsError({ _ = try await DrawThingsGRPCClientV2(baseURL: "ftp://x").generateFrames(DrawThingsGenerationRequest()) }) {
            guard case .invalidServerURL = $0 else { return XCTFail("\($0)") }
        }
    }

    func testGenerateFramesReturnsTheFinishedFrames() async throws {
        ProviderStub.enqueue(try generationStream(frames: 2))
        let frames = try await DrawThingsGRPCClientV2().generateFrames(DrawThingsGenerationRequest())
        XCTAssertEqual(frames.count, 2)
    }

    func testTheAppTurnsAGenerationIntoAFileAndReportsProgress() async throws {
        UserDefaults.standard.set("http://127.0.0.1:7888", forKey: "DrawThings_Server_URL")
        UserDefaults.standard.set("sd_xl_base_1.0_f16.ckpt", forKey: "SelectedDrawThingsModel")
        ProviderStub.enqueue(try generationStream())
        let client = CloudModelClient()
        var progress: [DrawThingsProgress] = []
        client.drawThingsProgressHandler = { progress.append($0) }
        let url = await client.generateImage(from: "a field", apiKey: "", provider: .drawThings)
        let file = try XCTUnwrap(url)
        defer { TempFileManager.shared.cleanup(file) }
        XCTAssertTrue(try Data(contentsOf: file).starts(with: [0x89, 0x50, 0x4E, 0x47]))
        XCTAssertEqual(progress.last?.stage, .finished)
        XCTAssertEqual(progress.last?.fractionCompleted, 1)
        XCTAssertNil(client.lastImageGenerationError)

        ProviderStub.enqueue(grpcBody([try sampling(1).serializedData()]))
        let none = await client.generateImage(from: "a field", apiKey: "", provider: .drawThings)
        XCTAssertNil(none)
        XCTAssertEqual(client.lastImageGenerationError, DrawThingsError.noImageReturned.localizedDescription)

        ProviderStub.enqueue(.data(Data(), status: 500))
        let failed = await client.generateImage(from: "a field", apiKey: "", provider: .drawThings)
        XCTAssertNil(failed)
        XCTAssertEqual(client.lastImageGenerationError, DrawThingsError.networkError("HTTP 500").localizedDescription)
    }

    // MARK: - Progress text

    func testProgressStatusText() {
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.step = 12
        progress.totalSteps = 10
        progress.estimatedTimeRemaining = 75
        XCTAssertTrue(progress.statusText.hasPrefix("Generating 10/10 · "), progress.statusText)
        XCTAssertTrue(progress.statusText.hasSuffix(" left"))
        progress.stage = .downloadingModel
        progress.downloadFraction = 0.42
        progress.estimatedTimeRemaining = 0.1
        XCTAssertEqual(progress.statusText, "Downloading model 42%")
        let labels = [DrawThingsStage.connecting, .encodingText, .encodingImage, .sampling, .decoding, .secondPass,
                      .restoringFaces, .upscaling, .downloadingModel, .receiving, .finished].map(\.label)
        XCTAssertEqual(Set(labels).count, 11)
    }

    func testSecondPassSignpostsAreTrackedAsRefining() throws {
        var tracker = DrawThingsProgressTracker(estimatedSteps: 4, latentFamily: .detect(fromVersion: "sdxl"))
        _ = tracker.update(with: signpost { $0.secondPassImageEncoded = .init() })
        XCTAssertEqual(tracker.current.stage, .secondPass)
        let second = signpost { proto in
            var sampling = ImageGenerationSignpostProto.SecondPassSampling()
            sampling.step = 6
            proto.secondPassSampling = sampling
        }
        let progress = try XCTUnwrap(tracker.update(with: second))
        XCTAssertEqual(progress.stage, .secondPass)
        XCTAssertEqual(progress.totalSteps, 6, "a step past the estimate raises the estimate")
        _ = tracker.update(with: signpost { $0.secondPassImageDecoded = .init() })
        XCTAssertEqual(tracker.current.stage, .decoding)
        XCTAssertNil(tracker.update(with: ImageGenerationResponse()), "nothing new, no update")
    }
}
