//
//  SelfHostedMediaNetworkTests.swift
//  AriTests
//
//  The ComfyUI and LocalAI clients on the wire, against ProviderStub: what each
//  request looks like, how replies and failures come back, and the full
//  generate-to-temp-file path for pictures and clips.
//

import ImageIO
import XCTest
@testable import Ari

#if canImport(UIKit)
import UIKit
#endif

final class SelfHostedMediaNetworkTests: XCTestCase {

    private static let keys = [
        ComfyUISettings.serverURLKey, ComfyUISettings.selectedModelKey, ComfyUISettings.checkpointsKey,
        ComfyUISettings.workflowsKey, ComfyUISettings.stepsKey, ComfyUISettings.guidanceKey,
        ComfyUISettings.shapeKey, ComfyUISettings.freeAfterRunKey,
        LocalAISettings.serverURLKey, LocalAISettings.selectedModelKey, LocalAISettings.cachedModelsKey,
        LocalAISettings.videoModelsKey, LocalAISettings.stepsKey, LocalAISettings.widthKey,
        LocalAISettings.heightKey, LocalAISettings.numFramesKey, LocalAISettings.fpsKey,
    ]

    private var defaults: SavedDefaults!

    override func setUp() {
        super.setUp()
        defaults = SavedDefaults(Self.keys)
        ProviderStub.install()
        ProviderStub.chunkSize = 4096
    }

    override func tearDown() {
        ProviderStub.uninstall()
        defaults.restore()
        super.tearDown()
    }

    private func comfy(token: String? = nil) throws -> ComfyUIClient {
        var client = try XCTUnwrap(ComfyUIClient(serverURL: "http://gpu.local:8188", token: token))
        client.session = ProviderStub.session()
        return client
    }

    private func localAI(apiKey: String? = nil) throws -> LocalAIClient {
        var client = try XCTUnwrap(LocalAIClient(serverURL: "http://gpu.local:8080/v1", apiKey: apiKey))
        client.session = ProviderStub.session()
        return client
    }

    private func requests(containing fragment: String) -> [ProviderStub.Recorded] {
        ProviderStub.recorded.filter { $0.url.contains(fragment) }
    }

    private var png: Data {
        #if canImport(UIKit)
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        #else
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #endif
    }

    private func history(_ promptID: String, outputs: [String: Any]) -> ProviderStub.Reply {
        .json([promptID: ["status": ["status_str": "success", "completed": true], "outputs": outputs]])
    }

    // MARK: ComfyUI client

    func testComfyUIDiscoverySendsTheTokenAndParsesTheServer() async throws {
        ProviderStub.route("object_info/CheckpointLoaderSimple") { _, _ in
            .json(["CheckpointLoaderSimple": ["input": ["required": ["ckpt_name": [["flux1-schnell.safetensors", "sdxl.safetensors"]]]]]])
        }
        ProviderStub.route("system_stats") { _, _ in
            .json(["system": ["comfyui_version": "0.3.60"],
                   "devices": [["name": "cuda:0 NVIDIA GeForce RTX 3090 Ti : cudaMallocAsync", "vram_total": 25_769_803_776]]])
        }
        let client = try comfy(token: "secret")

        let checkpoints = try await client.fetchCheckpoints()
        XCTAssertEqual(checkpoints, ["flux1-schnell.safetensors", "sdxl.safetensors"])
        let summary = try await client.fetchSystemSummary()
        XCTAssertTrue(summary.hasPrefix("ComfyUI 0.3.60 · NVIDIA GeForce RTX 3090 Ti"), summary)
        XCTAssertTrue(summary.hasSuffix("24 GB"), summary)
        XCTAssertEqual(ProviderStub.recorded.first?.header("Authorization"), "Bearer secret")
    }

    func testComfyUISystemSummaryFallsBackWhenTheBodyIsNotJSON() async throws {
        ProviderStub.route("system_stats") { _, _ in .text("ok") }
        let summary = try await comfy().fetchSystemSummary()
        XCTAssertEqual(summary, "ComfyUI")
    }

    func testComfyUIErrorsCarryTheServersMessageOrStatus() async throws {
        let client = try comfy()
        ProviderStub.enqueue(.json(["error": ["message": "Prompt outputs failed validation"],
                                    "node_errors": ["3": ["class_type": "KSampler",
                                                          "errors": [["message": "Value not in list", "details": "ckpt_name"]]]]],
                                   status: 400))
        do {
            _ = try await client.queue(["1": ["class_type": "KSampler", "inputs": [:]]], clientID: "c")
            XCTFail("expected a rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("KSampler"), error.localizedDescription)
        }

        ProviderStub.enqueue(.text("nope", status: 503))
        do {
            _ = try await client.fetchCheckpoints()
            XCTFail("expected an HTTP error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("503"), error.localizedDescription)
        }

        ProviderStub.enqueue(.json(["number": 1]))
        do {
            _ = try await client.queue([:], clientID: "c")
            XCTFail("a reply without prompt_id is an error")
        } catch {}
    }

    func testComfyUIUploadSendsMultipartAndReturnsTheStoredName() async throws {
        let client = try comfy()
        ProviderStub.enqueue(.json(["name": "ari-1.png", "subfolder": "chat", "type": "input"]))
        let name = try await client.uploadImage(png)
        XCTAssertEqual(name, "chat/ari-1.png")
        let sent = try XCTUnwrap(ProviderStub.last)
        XCTAssertTrue(sent.url.hasSuffix("/upload/image"))
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertTrue(sent.header("Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        XCTAssertTrue(sent.text.contains("name=\"overwrite\""))

        ProviderStub.enqueue(.json(["name": "plain.png"]))
        let plain = try await client.uploadImage(png)
        XCTAssertEqual(plain, "plain.png")

        ProviderStub.enqueue(.json(["ok": true]))
        do {
            _ = try await client.uploadImage(png)
            XCTFail("a reply without a name is an error")
        } catch {}
    }

    func testComfyUIRunPollsUntilFinishedThenDownloads() async throws {
        let client = try comfy()
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "p1", "number": 1]) }
        var polls = 0
        ProviderStub.route("/history/p1") { _, _ in
            polls += 1
            if polls == 1 { return .json([:]) }
            return self.history("p1", outputs: ["9": ["images": [["filename": "out.png", "subfolder": "", "type": "output"]]]])
        }
        var stages: [DrawThingsStage] = []
        let files = try await client.run(["1": ["class_type": "SaveImage", "inputs": [:]]], isVideo: false) { stages.append($0.stage) }
        XCTAssertEqual(files.map(\.filename), ["out.png"])
        XCTAssertEqual(polls, 2)
        XCTAssertEqual(stages.first, .connecting)
        XCTAssertEqual(stages.last, .receiving)

        let queued = try XCTUnwrap(requests(containing: "/prompt").first?.json)
        XCTAssertNotNil(queued["client_id"] as? String)
        XCTAssertNotNil(queued["prompt"] as? [String: Any])

        ProviderStub.route("/view") { _, _ in .data(Data("pixels".utf8)) }
        let data = try await client.download(files[0])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "pixels")
        let view = try XCTUnwrap(requests(containing: "/view").last?.url)
        XCTAssertTrue(view.contains("filename=out.png") && view.contains("type=output"), view)
    }

    func testComfyUIRunReportsAnExecutionError() async throws {
        let client = try comfy()
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "bad"]) }
        ProviderStub.route("/history/bad") { _, _ in
            .json(["bad": ["status": ["status_str": "error", "completed": false,
                                      "messages": [["execution_error", ["node_type": "VAEDecode", "exception_message": "CUDA out of memory"]]]],
                           "outputs": [:]]])
        }
        do {
            _ = try await client.run([:], isVideo: false, progress: nil)
            XCTFail("expected the run to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("out of memory"), error.localizedDescription)
        }
    }

    private func stubQueuedJob() {
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "p1"]) }
    }

    private var finished: ProviderStub.Reply {
        history("p1", outputs: ["9": ["videos": [["filename": "out.mp4", "subfolder": "", "type": "output"]]]])
    }

    func testComfyUIRunSurvivesUnansweredStatusChecks() async throws {
        var client = try comfy()
        client.retryDelay = 0
        stubQueuedJob()
        var polls = 0
        ProviderStub.route("/history/p1") { _, _ in
            polls += 1
            switch polls {
            case 1: return .failure(URLError(.timedOut))
            case 2: return .failure(URLError(.networkConnectionLost))
            case 3: return .text("busy", status: 503)
            case 4: return .json([:])
            case 5: return .failure(URLError(.timedOut))
            default: return self.finished
            }
        }
        ProviderStub.route("/queue") { _, _ in .json(["queue_running": [[0, "p1"]], "queue_pending": []]) }
        let files = try await client.run([:], isVideo: true, progress: nil)
        XCTAssertEqual(files.map(\.filename), ["out.mp4"])
        XCTAssertEqual(requests(containing: "/prompt").count, 1, "the job must not be queued twice")
    }

    func testComfyUIRunWakesAServerThatGoesQuietMidJob() async throws {
        var client = try comfy()
        client.retryDelay = 0
        var woken: [URL] = []
        client.rewake = { woken.append($0) }
        stubQueuedJob()
        var polls = 0
        ProviderStub.route("/history/p1") { _, _ in
            polls += 1
            switch polls {
            case 1: return .json([:])
            case 2: return .failure(URLError(.timedOut))
            default: return self.finished
            }
        }
        _ = try await client.run([:], isVideo: true, progress: nil)
        XCTAssertEqual(woken, [client.root])
        XCTAssertEqual(requests(containing: "/prompt").count, 1)
    }

    func testComfyUIRunGivesUpAfterALongSilence() async throws {
        var client = try comfy()
        client.retryDelay = 0.01
        client.outageTolerance = 0.05
        stubQueuedJob()
        ProviderStub.route("/history/p1") { _, _ in .failure(URLError(.timedOut)) }
        do {
            _ = try await client.run([:], isVideo: true, progress: nil)
            XCTFail("expected the run to give up")
        } catch ComfyUIError.lostContact {}
        XCTAssertGreaterThan(requests(containing: "/history/p1").count, 1)
    }

    func testComfyUIRunReportsAJobTheServerForgot() async throws {
        var client = try comfy()
        client.retryDelay = 0
        stubQueuedJob()
        var polls = 0
        ProviderStub.route("/history/p1") { _, _ in
            polls += 1
            return polls == 1 ? .failure(URLError(.cannotConnectToHost)) : .json([:])
        }
        ProviderStub.route("/queue") { _, _ in .json(["queue_running": [], "queue_pending": []]) }
        do {
            _ = try await client.run([:], isVideo: false, progress: nil)
            XCTFail("expected a missing job")
        } catch ComfyUIError.jobGone {}
    }

    func testComfyUIDownloadRetriesATimeoutButNotARefusal() async throws {
        var client = try comfy()
        client.retryDelay = 0
        let file = ComfyUIOutputFile(filename: "out.mp4", subfolder: "", type: "output")
        ProviderStub.enqueue(.failure(URLError(.timedOut)), .data(Data("clip".utf8)))
        let data = try await client.download(file)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "clip")

        ProviderStub.enqueue(.text("no", status: 404))
        do {
            _ = try await client.download(file)
            XCTFail("a 404 is final")
        } catch {}
        XCTAssertEqual(requests(containing: "/view").count, 3)
    }

    func testStoppingAComfyUIRunInterruptsTheServer() async throws {
        let client = try comfy()
        stubQueuedJob()
        ProviderStub.route("/history/p1") { _, _ in .json([:]) }
        ProviderStub.route("/interrupt") { _, _ in .json([:]) }
        let run = Task { try await client.run([:], isVideo: true, progress: nil) }
        while requests(containing: "/history/p1").isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(requests(containing: "/interrupt").count, 1)
    }

    func testComfyUIInterruptAndFreeMemoryPostToTheServer() async throws {
        let client = try comfy()
        ProviderStub.route("/interrupt") { _, _ in .json([:]) }
        ProviderStub.route("/free") { _, _ in .json([:]) }
        await client.interrupt()
        await client.freeMemory()
        XCTAssertEqual(requests(containing: "/interrupt").first?.request.httpMethod, "POST")
        let free = try XCTUnwrap(requests(containing: "/free").first?.json)
        XCTAssertEqual(free["unload_models"] as? Bool, true)
        XCTAssertEqual(free["free_memory"] as? Bool, true)
    }

    // MARK: ComfyUI end to end

    func testGenerateFromACheckpointWritesAPicture() async throws {
        ComfyUISettings.serverURL = "http://gpu.local:8188"
        ComfyUISettings.checkpoints = ["sdxl.safetensors"]
        UserDefaults.standard.set(true, forKey: ComfyUISettings.freeAfterRunKey)
        let picture = png
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/upload/image") { _, _ in .json(["name": "in.png", "subfolder": ""]) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "c1"]) }
        ProviderStub.route("/history/c1") { _, _ in
            self.history("c1", outputs: ["9": ["images": [["filename": "out.png", "subfolder": "", "type": "output"]]]])
        }
        ProviderStub.route("/view") { _, _ in .data(picture) }
        ProviderStub.route("/free") { _, _ in .json([:]) }

        let client = CloudModelClient()
        let url = await client.generateComfyUIMedia(prompt: "a lighthouse", selection: "comfyui",
                                                    inputImage: picture, negativePrompt: "fog")
        let file = try XCTUnwrap(url, client.lastImageGenerationError ?? "no file")
        XCTAssertEqual(file.pathExtension, "png")
        XCTAssertFalse(try Data(contentsOf: file).isEmpty)

        let graph = try XCTUnwrap(requests(containing: "/prompt").first?.json?["prompt"] as? [String: Any])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: graph), as: UTF8.self)
        XCTAssertTrue(text.contains("sdxl.safetensors"))
        XCTAssertTrue(text.contains("a lighthouse"))
        XCTAssertTrue(text.contains("fog"))
        XCTAssertTrue(text.contains("in.png"), "the attached picture is the image-to-image source")
        try? FileManager.default.removeItem(at: file)
    }

    func testGenerateFromAVideoWorkflowWritesAnMP4() async throws {
        ComfyUISettings.serverURL = "http://gpu.local:8188"
        let workflow = ComfyUIWorkflow(name: "Wan", json: """
        {"1":{"class_type":"CLIPTextEncode","inputs":{"text":"{{prompt}}"}},
         "2":{"class_type":"SaveVideo","inputs":{"filename_prefix":"wan"}}}
        """)
        ComfyUISettings.workflows = [workflow]
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "v1"]) }
        ProviderStub.route("/history/v1") { _, _ in
            self.history("v1", outputs: ["2": ["images": [["filename": "wan.mp4", "subfolder": "video", "type": "output"]]]])
        }
        ProviderStub.route("/view") { _, _ in .data(Data("mp4".utf8)) }

        let client = CloudModelClient()
        var updates: [DrawThingsProgress] = []
        client.drawThingsProgressHandler = { updates.append($0) }
        let url = await client.generateComfyUIMedia(prompt: "waves", selection: "wf:\(workflow.id)")
        XCTAssertFalse(updates.isEmpty)
        XCTAssertEqual(Set(updates.map(\.engineName)), ["ComfyUI"])
        let last = try XCTUnwrap(updates.last)
        let line = await LiveGenerationPreview.localLine(last)
        XCTAssertTrue(line.hasPrefix("Generating video with ComfyUI"), line)
        let file = try XCTUnwrap(url, client.lastImageGenerationError ?? "no file")
        XCTAssertEqual(file.pathExtension, "mp4")
        let sent = try XCTUnwrap(requests(containing: "/prompt").first?.text)
        XCTAssertTrue(sent.contains("waves"))
        try? FileManager.default.removeItem(at: file)
    }

    func testGenerateExplainsWhatIsMissing() async throws {
        let client = CloudModelClient()
        let unset = await client.generateComfyUIMedia(prompt: "x")
        XCTAssertNil(unset)
        XCTAssertNotNil(client.lastImageGenerationError)

        ComfyUISettings.serverURL = "http://gpu.local:8188"
        ComfyUISettings.checkpoints = []
        client.lastImageGenerationError = nil
        let noCheckpoint = await client.generateComfyUIMedia(prompt: "x", selection: "comfyui")
        XCTAssertNil(noCheckpoint)
        XCTAssertTrue(client.lastImageGenerationError?.contains("checkpoints") == true, client.lastImageGenerationError ?? "")

        client.lastImageGenerationError = nil
        let removed = await client.generateComfyUIMedia(prompt: "x", selection: "wf:gone")
        XCTAssertNil(removed)
        XCTAssertNotNil(client.lastImageGenerationError)

        ComfyUISettings.checkpoints = ["a.safetensors"]
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "w1"]) }
        ProviderStub.route("/history/w1") { _, _ in
            self.history("w1", outputs: ["9": ["gifs": [["filename": "clip.webm", "subfolder": "", "type": "output"]]]])
        }
        client.lastImageGenerationError = nil
        let webm = await client.generateComfyUIMedia(prompt: "x", selection: "ckpt:a.safetensors")
        XCTAssertNil(webm)
        XCTAssertNotNil(client.lastImageGenerationError, "WebM can't be played, so it is refused with a message")
    }

    // MARK: ComfyUI shape

    func testShapesKeepTheSamePixelCount() {
        func size(_ shape: ComfyUIShape, _ base: Int = 1024, photo: CGSize? = nil) -> [Int] {
            let s = shape.size(base: base, photo: photo)
            return [s.width, s.height]
        }
        XCTAssertEqual(size(.automatic), [1024, 1024])
        XCTAssertEqual(size(.square), [1024, 1024])
        XCTAssertEqual(size(.landscape), [1344, 768])
        XCTAssertEqual(size(.portrait), [768, 1344])
        XCTAssertEqual(size(.classicLandscape), [1152, 896])
        XCTAssertEqual(size(.classicPortrait), [896, 1152])
        XCTAssertEqual(size(.landscape, 512), [704, 384])
        XCTAssertEqual(size(.automatic, photo: CGSize(width: 4032, height: 3024)), [1152, 896])
        XCTAssertEqual(size(.square, photo: CGSize(width: 4032, height: 3024)), [1024, 1024],
                       "a chosen shape wins over the picture's")
        XCTAssertEqual(size(.automatic, photo: CGSize(width: 10000, height: 100)),
                       size(.automatic, photo: CGSize(width: 300, height: 100)))
        XCTAssertEqual(size(.automatic, photo: .zero), [1024, 1024])
    }

    func testPictureSizeFollowsItsRotation() throws {
        XCTAssertEqual(ComfyUIShape.pixelSize(of: try jpeg(width: 40, height: 20, orientation: 1)),
                       CGSize(width: 40, height: 20))
        XCTAssertEqual(ComfyUIShape.pixelSize(of: try jpeg(width: 40, height: 20, orientation: 6)),
                       CGSize(width: 20, height: 40), "a phone photo is stored sideways")
        XCTAssertNil(ComfyUIShape.pixelSize(of: Data("not a picture".utf8)))
    }

    func testTheStoredShapeFallsBackToAutomatic() {
        UserDefaults.standard.removeObject(forKey: ComfyUISettings.shapeKey)
        XCTAssertEqual(ComfyUIShape.current(), .automatic)
        UserDefaults.standard.set("9:16", forKey: ComfyUISettings.shapeKey)
        XCTAssertEqual(ComfyUIShape.current(), .portrait)
        UserDefaults.standard.set("7:1", forKey: ComfyUISettings.shapeKey)
        XCTAssertEqual(ComfyUIShape.current(), .automatic)
        XCTAssertEqual(Set(ComfyUIShape.allCases.map(\.label)).count, ComfyUIShape.allCases.count)
    }

    func testAnImportedWorkflowIsSentTheChosenShape() async throws {
        let sent = try await sizeSent(shape: "16:9", picture: nil)
        XCTAssertEqual(sent, [1344, 768])
    }

    func testAutomaticShapeFollowsTheAttachedPicture() async throws {
        let sent = try await sizeSent(shape: "", picture: try jpeg(width: 300, height: 400, orientation: 1))
        XCTAssertEqual(sent, [896, 1152])
    }

    /// The width and height an imported workflow arrives at the server with.
    private func sizeSent(shape: String, picture: Data?) async throws -> [Int] {
        ComfyUISettings.serverURL = "http://gpu.local:8188"
        UserDefaults.standard.set(shape, forKey: ComfyUISettings.shapeKey)
        let workflow = ComfyUIWorkflow(name: "Sized", json: """
        {"1":{"class_type":"CLIPTextEncode","inputs":{"text":"{{prompt}}"}},
         "2":{"class_type":"EmptyLatentImage","inputs":{"width":"{{width}}","height":"{{height}}"}},
         "3":{"class_type":"SaveImage","inputs":{"filename_prefix":"s"}}}
        """)
        ComfyUISettings.workflows = [workflow]
        let output = png
        ProviderStub.route("/ws") { _, _ in .failure(URLError(.badServerResponse)) }
        ProviderStub.route("/upload/image") { _, _ in .json(["name": "in.png", "subfolder": ""]) }
        ProviderStub.route("/prompt") { _, _ in .json(["prompt_id": "s1"]) }
        ProviderStub.route("/history/s1") { _, _ in
            self.history("s1", outputs: ["3": ["images": [["filename": "s.png", "subfolder": "", "type": "output"]]]])
        }
        ProviderStub.route("/view") { _, _ in .data(output) }

        let client = CloudModelClient()
        let url = await client.generateComfyUIMedia(prompt: "x", selection: "wf:\(workflow.id)", inputImage: picture)
        let file = try XCTUnwrap(url, client.lastImageGenerationError ?? "no file")
        try? FileManager.default.removeItem(at: file)
        let graph = try XCTUnwrap(requests(containing: "/prompt").first?.json?["prompt"] as? [String: Any])
        let inputs = try XCTUnwrap((graph["2"] as? [String: Any])?["inputs"] as? [String: Any])
        return [try XCTUnwrap(inputs["width"] as? Int), try XCTUnwrap(inputs["height"] as? Int)]
    }

    private func jpeg(width: Int, height: Int, orientation: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: LocalAI

    func testLocalAIListsModelsWithTheKey() async throws {
        ProviderStub.route("v1/models") { _, _ in .json(["object": "list", "data": [["id": "flux.1-dev"], ["id": "wan-2.1-t2v"]]]) }
        let models = try await localAI(apiKey: "k").fetchModels()
        XCTAssertEqual(models, ["flux.1-dev", "wan-2.1-t2v"])
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer k")
        XCTAssertTrue(ProviderStub.last?.url.hasSuffix(":8080/v1/models") == true, ProviderStub.last?.url ?? "")
    }

    func testLocalAIInlineAndSameHostPayloads() async throws {
        let client = try localAI(apiKey: "k")
        ProviderStub.enqueue(.json(["data": [["b64_json": Data("inline".utf8).base64EncodedString()]]]))
        let inline = try await client.generateImage(LocalAIMedia.ImageRequest(model: "flux", prompt: "p"))
        XCTAssertEqual(String(decoding: inline, as: UTF8.self), "inline")

        ProviderStub.enqueue(.json(["data": [["url": "/generated-videos/clip.mp4"]]]), .data(Data("clip".utf8)))
        let clip = try await client.generateVideo(LocalAIMedia.VideoRequest(model: "wan", prompt: "p"))
        XCTAssertEqual(String(decoding: clip, as: UTF8.self), "clip")
        XCTAssertEqual(ProviderStub.last?.url, "http://gpu.local:8080/generated-videos/clip.mp4")
        XCTAssertEqual(ProviderStub.last?.header("Authorization"), "Bearer k")
    }

    func testLocalAIRefusesOffHostLinksEmptyRepliesAndErrors() async throws {
        let client = try localAI(apiKey: "k")
        ProviderStub.enqueue(.json(["data": [["url": "https://elsewhere.example/steal.png"]]]))
        do {
            _ = try await client.generateImage(LocalAIMedia.ImageRequest(model: "m", prompt: "p"))
            XCTFail("a link to another host must not be followed")
        } catch {}
        XCTAssertFalse(ProviderStub.recorded.contains { $0.url.contains("elsewhere.example") })

        ProviderStub.enqueue(.json(["data": []]))
        do {
            _ = try await client.generateImage(LocalAIMedia.ImageRequest(model: "m", prompt: "p"))
            XCTFail("an empty reply is an error")
        } catch {}

        ProviderStub.enqueue(.json(["error": ["message": "model not found"]], status: 500))
        do {
            _ = try await client.generateImage(LocalAIMedia.ImageRequest(model: "m", prompt: "p"))
            XCTFail("expected the server's error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("model not found"), error.localizedDescription)
        }

        ProviderStub.enqueue(.text("", status: 502))
        do {
            _ = try await client.fetchModels()
            XCTFail("expected an HTTP error")
        } catch {}
    }

    func testGenerateLocalAIPictureAndClip() async throws {
        LocalAISettings.serverURL = "http://gpu.local:8080"
        LocalAISettings.selectedModel = "flux"
        LocalAISettings.videoModels = ["wan-t2v"]
        UserDefaults.standard.set(12, forKey: LocalAISettings.stepsKey)
        let picture = png
        ProviderStub.route("v1/images/generations") { _, _ in .json(["data": [["b64_json": picture.base64EncodedString()]]]) }
        ProviderStub.route("/video") { _, _ in .json(["data": [["b64_json": Data("mp4".utf8).base64EncodedString()]]]) }

        let client = CloudModelClient()
        var updates: [DrawThingsProgress] = []
        client.drawThingsProgressHandler = { updates.append($0) }
        let imageURL = await client.generateLocalAIMedia(prompt: "a fox", negativePrompt: "blur")
        let first = try XCTUnwrap(updates.first)
        let line = await LiveGenerationPreview.localLine(first)
        XCTAssertTrue(line.hasPrefix("Generating image with LocalAI"), line)
        let image = try XCTUnwrap(imageURL, client.lastImageGenerationError ?? "no picture")
        XCTAssertEqual(image.pathExtension, "png")
        let imageBody = try XCTUnwrap(requests(containing: "v1/images/generations").first?.json)
        XCTAssertEqual(imageBody["model"] as? String, "flux")
        XCTAssertEqual(imageBody["negative_prompt"] as? String, "blur")
        XCTAssertEqual(imageBody["step"] as? Int, 12)

        let clipURL = await client.generateLocalAIMedia(prompt: "a river", model: "wan-t2v", inputImage: picture)
        let clip = try XCTUnwrap(clipURL, client.lastImageGenerationError ?? "no clip")
        XCTAssertEqual(clip.pathExtension, "mp4")
        let videoBody = try XCTUnwrap(requests(containing: "/video").first?.json)
        XCTAssertEqual(videoBody["model"] as? String, "wan-t2v")
        XCTAssertNotNil(videoBody["start_image"] as? String)
        for url in [image, clip] { try? FileManager.default.removeItem(at: url) }
    }

    func testGenerateLocalAIExplainsWhatIsMissing() async {
        let client = CloudModelClient()
        let unset = await client.generateLocalAIMedia(prompt: "x")
        XCTAssertNil(unset)
        XCTAssertNotNil(client.lastImageGenerationError)

        LocalAISettings.serverURL = "http://gpu.local:8080"
        LocalAISettings.selectedModel = ""
        client.lastImageGenerationError = nil
        let noModel = await client.generateLocalAIMedia(prompt: "x", model: "localai")
        XCTAssertNil(noModel)
        XCTAssertNotNil(client.lastImageGenerationError)

        LocalAISettings.selectedModel = "flux"
        ProviderStub.route("v1/images/generations") { _, _ in .json(["error": ["message": "out of VRAM"]], status: 500) }
        client.lastImageGenerationError = nil
        let failed = await client.generateLocalAIMedia(prompt: "x")
        XCTAssertNil(failed)
        XCTAssertTrue(client.lastImageGenerationError?.contains("out of VRAM") == true, client.lastImageGenerationError ?? "")
    }
}
