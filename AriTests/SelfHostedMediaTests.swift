//
//  SelfHostedMediaTests.swift
//  AriTests
//
//  ComfyUI and LocalAI: building and filling ComfyUI graphs, reading its
//  history and rejection payloads, and LocalAI's request bodies and the two
//  shapes its media responses come in. No server needed.
//

import XCTest
@testable import Ari

final class ComfyUIGraphTests: XCTestCase {

    private func json(_ object: Any) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
    }

    private func inputs(_ graph: ComfyUIGraph.Graph, _ id: String) -> [String: Any] {
        (graph[id] as? [String: Any])?["inputs"] as? [String: Any] ?? [:]
    }

    /// A minimal exported text-to-image workflow with no placeholders.
    private var plainWorkflow: [String: Any] {
        [
            "4": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": "model.safetensors"]],
            "6": ["class_type": "CLIPTextEncode", "inputs": ["text": "old prompt", "clip": ["4", 1]]],
            "7": ["class_type": "CLIPTextEncode", "inputs": ["text": "old negative", "clip": ["4", 1]]],
            "5": ["class_type": "EmptyLatentImage", "inputs": ["width": 512, "height": 512, "batch_size": 1]],
            "3": ["class_type": "KSampler", "inputs": [
                "model": ["4", 0], "positive": ["6", 0], "negative": ["7", 0], "latent_image": ["5", 0],
                "seed": 42, "steps": 20, "cfg": 7, "sampler_name": "euler", "scheduler": "normal", "denoise": 1
            ]],
            "8": ["class_type": "VAEDecode", "inputs": ["samples": ["3", 0], "vae": ["4", 2]]],
            "9": ["class_type": "SaveImage", "inputs": ["images": ["8", 0], "filename_prefix": "ComfyUI"]]
        ]
    }

    func testCheckpointGraphTextToImage() {
        let p = ComfyUIGraph.Parameters(prompt: "a fox", negativePrompt: "blurry", seed: 7, steps: 12, guidance: 5, width: 768, height: 512)
        let graph = ComfyUIGraph.checkpointGraph(checkpoint: "sd_xl_base_1.0.safetensors", parameters: p)
        XCTAssertEqual(inputs(graph, "2")["text"] as? String, "a fox")
        XCTAssertEqual(inputs(graph, "3")["text"] as? String, "blurry")
        XCTAssertEqual(ComfyUIGraph.classType(of: graph, node: "4"), "EmptyLatentImage")
        XCTAssertEqual(inputs(graph, "4")["width"] as? Int, 768)
        XCTAssertEqual(inputs(graph, "5")["seed"] as? Int, 7)
        XCTAssertEqual(inputs(graph, "5")["steps"] as? Int, 12)
        XCTAssertEqual(inputs(graph, "5")["denoise"] as? Double, 1.0)
        XCTAssertNil(graph["8"])
        // Serialises — ComfyUI gets JSON.
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: ["prompt": graph]))
    }

    func testCheckpointGraphImageToImageUsesUploadedPicture() {
        var p = ComfyUIGraph.Parameters(prompt: "a fox", seed: 1)
        p.imageName = "ari-1234.png"
        p.denoise = 0.6
        let graph = ComfyUIGraph.checkpointGraph(checkpoint: "model.safetensors", parameters: p)
        XCTAssertEqual(ComfyUIGraph.classType(of: graph, node: "4"), "VAEEncode")
        XCTAssertEqual(inputs(graph, "8")["image"] as? String, "ari-1234.png")
        XCTAssertEqual(inputs(graph, "5")["denoise"] as? Double, 0.6)
    }

    func testDefaultsFollowCheckpointFamily() {
        XCTAssertEqual(ComfyUIGraph.defaults(forCheckpoint: "flux1-dev-fp8.safetensors").guidance, 1.0)
        XCTAssertEqual(ComfyUIGraph.defaults(forCheckpoint: "flux1-schnell.safetensors").steps, 4)
        XCTAssertEqual(ComfyUIGraph.defaults(forCheckpoint: "v1-5-pruned-emaonly.safetensors").size, 512)
        XCTAssertEqual(ComfyUIGraph.defaults(forCheckpoint: "sd_xl_base_1.0.safetensors").size, 1024)
    }

    func testFillWithoutPlaceholdersFollowsSamplerWiring() throws {
        var p = ComfyUIGraph.Parameters(prompt: "a \"quoted\" fox", negativePrompt: "blurry", seed: 99)
        p.imageName = nil
        let graph = try ComfyUIGraph.fill(workflowJSON: json(plainWorkflow), parameters: p)
        XCTAssertEqual(inputs(graph, "6")["text"] as? String, "a \"quoted\" fox")
        XCTAssertEqual(inputs(graph, "7")["text"] as? String, "blurry")
        // The exported seed is replaced so ComfyUI doesn't serve a cached run.
        XCTAssertEqual(inputs(graph, "3")["seed"] as? Int, 99)
    }

    func testFillKeepsNegativeWhenRequestHasNone() throws {
        let p = ComfyUIGraph.Parameters(prompt: "a fox", seed: 1)
        let graph = try ComfyUIGraph.fill(workflowJSON: json(plainWorkflow), parameters: p)
        XCTAssertEqual(inputs(graph, "7")["text"] as? String, "old negative")
    }

    func testFillReplacesPlaceholdersWithTypedValues() throws {
        let workflowJSON = """
        {"1":{"class_type":"WanTextEncode","inputs":{"prompt":"style: {{prompt}}","negative":"{{negative_prompt}}"}},
         "2":{"class_type":"WanSampler","inputs":{"seed":"{{seed}}","width":"{{width}}","height":"{{height}}"}},
         "3":{"class_type":"LoadImage","inputs":{"image":"{{image}}"}},
         "4":{"class_type":"SaveVideo","inputs":{"format":"mp4"}}}
        """
        var p = ComfyUIGraph.Parameters(prompt: "line1\nline2", negativePrompt: "x", seed: 5, width: 832, height: 480)
        p.imageName = "in.png"
        let graph = try ComfyUIGraph.fill(workflowJSON: workflowJSON, parameters: p)
        XCTAssertEqual(inputs(graph, "1")["prompt"] as? String, "style: line1\nline2")
        XCTAssertEqual(inputs(graph, "1")["negative"] as? String, "x")
        XCTAssertEqual(inputs(graph, "2")["seed"] as? Int, 5)
        XCTAssertEqual(inputs(graph, "2")["width"] as? Int, 832)
        XCTAssertEqual(inputs(graph, "3")["image"] as? String, "in.png")
        XCTAssertTrue(ComfyUIGraph.containsVideoOutput(graph))
    }

    func testFillPutsUploadedPictureIntoLoadImage() throws {
        var workflow = plainWorkflow
        workflow["10"] = ["class_type": "LoadImage", "inputs": ["image": "example.png"]]
        var p = ComfyUIGraph.Parameters(prompt: "a fox", seed: 1)
        p.imageName = "ari-up.png"
        let graph = try ComfyUIGraph.fill(workflowJSON: json(workflow), parameters: p)
        XCTAssertEqual(inputs(graph, "10")["image"] as? String, "ari-up.png")
    }

    func testRejectsUIFormatAndGraphsWithNowhereForThePrompt() {
        let uiFormat = #"{"nodes":[{"id":1}],"links":[]}"#
        XCTAssertThrowsError(try ComfyUIGraph.validateImport(uiFormat)) {
            XCTAssertEqual($0 as? ComfyUIGraph.GraphError, .notAPIFormat)
        }
        XCTAssertThrowsError(try ComfyUIGraph.validateImport("not json")) {
            XCTAssertEqual($0 as? ComfyUIGraph.GraphError, .notJSON)
        }
        let noText = #"{"1":{"class_type":"LoadImage","inputs":{"image":"a.png"}}}"#
        XCTAssertThrowsError(try ComfyUIGraph.validateImport(noText)) {
            XCTAssertEqual($0 as? ComfyUIGraph.GraphError, .noPromptSlot)
        }
        XCTAssertNoThrow(try ComfyUIGraph.validateImport(json(plainWorkflow)))
    }

    func testPositiveFoundThroughConditioningNodes() {
        var workflow = plainWorkflow
        workflow["11"] = ["class_type": "ConditioningCombine", "inputs": ["conditioning_1": ["6", 0], "conditioning_2": ["6", 0]]]
        var sampler = workflow["3"] as! [String: Any]
        var samplerInputs = sampler["inputs"] as! [String: Any]
        samplerInputs["positive"] = ["11", 0]
        sampler["inputs"] = samplerInputs
        workflow["3"] = sampler
        XCTAssertEqual(ComfyUIGraph.positiveTextTargets(in: workflow), [.init(node: "6", key: "text")])
    }

    /// A picture stage that feeds a video stage: each encoder reads its text
    /// from string nodes, and one node passes both conditionings through.
    private func twoStageWorkflow(pictureText: String) -> [String: Any] {
        [
            "112": ["class_type": "WanImageToVideo", "inputs": ["positive": ["136", 0], "negative": ["125", 0]]],
            "116": ["class_type": "PrimitiveStringMultiline", "inputs": ["value": ["181", 0]]],
            "118": ["class_type": "KSamplerAdvanced", "inputs": ["positive": ["112", 0], "negative": ["112", 1], "noise_seed": 1]],
            "125": ["class_type": "CLIPTextEncode", "inputs": ["text": "video negative"]],
            "136": ["class_type": "CLIPTextEncode", "inputs": ["text": ["116", 0]]],
            "181": ["class_type": "SomeTextNode", "inputs": ["text": ""]],
            "219": ["class_type": "CLIPTextEncode", "inputs": ["text": ["232", 0]]],
            "224": ["class_type": "Text Multiline", "inputs": ["text": pictureText]],
            "232": ["class_type": "Text Multiline", "inputs": ["text": "picture negative"]],
            "237": ["class_type": "CLIPTextEncode", "inputs": ["text": ["224", 0]]],
            "241": ["class_type": "KSampler (Efficient)", "inputs": ["positive": ["237", 0], "negative": ["219", 0], "seed": 1]]
        ]
    }

    func testPromptReachesEveryStageAndNeverTheNegativeBox() throws {
        let workflow = json(twoStageWorkflow(pictureText: "old"))
        // The old search picked a node by dictionary order, so ask repeatedly.
        for _ in 0..<50 {
            let graph = try ComfyUIGraph.fill(workflowJSON: workflow, parameters: .init(prompt: "a fox", seed: 9))
            XCTAssertEqual(inputs(graph, "181")["text"] as? String, "a fox")
            XCTAssertEqual(inputs(graph, "224")["text"] as? String, "a fox")
            XCTAssertEqual(inputs(graph, "125")["text"] as? String, "video negative")
            XCTAssertEqual(inputs(graph, "232")["text"] as? String, "picture negative")
        }
        let graph = try ComfyUIGraph.fill(workflowJSON: workflow, parameters: .init(prompt: "a fox", negativePrompt: "blurry", seed: 9))
        XCTAssertEqual(inputs(graph, "125")["text"] as? String, "blurry")
        XCTAssertEqual(inputs(graph, "232")["text"] as? String, "blurry")
        XCTAssertEqual(inputs(graph, "224")["text"] as? String, "a fox")
    }

    /// ComfyUI exports `{{prompt}}` typed in a text box as the word `prompt`.
    func testPlaceholderStrippedByComfyUIStillReceivesThePrompt() throws {
        let workflow = json(twoStageWorkflow(pictureText: "prompt"))
        XCTAssertNoThrow(try ComfyUIGraph.validateImport(workflow))
        let graph = try ComfyUIGraph.fill(workflowJSON: workflow, parameters: .init(prompt: "a \"quoted\" fox", seed: 9))
        XCTAssertEqual(inputs(graph, "224")["text"] as? String, "a \"quoted\" fox")
        // A placeholder says where the prompt goes, so nothing else is touched.
        XCTAssertEqual(inputs(graph, "181")["text"] as? String, "")
        XCTAssertEqual(inputs(graph, "125")["text"] as? String, "video negative")
    }

    func testStrippedPlaceholderMustBeTheWholeTextInATextInput() throws {
        var workflow = plainWorkflow
        workflow["6"] = ["class_type": "CLIPTextEncode", "inputs": ["text": "a prompt on a whiteboard", "clip": ["4", 1]]]
        workflow["12"] = ["class_type": "ModeSwitch", "inputs": ["mode": "prompt"]]
        let original = json(workflow)
        XCTAssertEqual(ComfyUIGraph.restoringStrippedPlaceholders(original), original)
    }
}

final class ComfyUIProtocolTests: XCTestCase {

    func testHistoryPendingThenFinishedPicksSavedVideo() {
        XCTAssertEqual(ComfyUIHistory.state(from: Data("{}".utf8), promptID: "p1"), .pending)
        let body = """
        {"p1":{"status":{"status_str":"success","completed":true,"messages":[]},
         "outputs":{
           "9":{"images":[{"filename":"preview.png","subfolder":"","type":"temp"}]},
           "12":{"images":[{"filename":"Ari_00001_.mp4","subfolder":"video","type":"output"}],"animated":[true]}
         }}}
        """
        guard case .finished(let files) = ComfyUIHistory.state(from: Data(body.utf8), promptID: "p1") else {
            return XCTFail("expected finished")
        }
        XCTAssertEqual(files.count, 2)
        let best = ComfyUIHistory.bestFile(in: files)
        XCTAssertEqual(best?.filename, "Ari_00001_.mp4")
        XCTAssertEqual(best?.subfolder, "video")
        XCTAssertTrue(best?.isPlayableVideo ?? false)
    }

    func testHistoryReportsExecutionError() {
        let body = """
        {"p1":{"status":{"status_str":"error","completed":false,"messages":[
          ["execution_start",{"prompt_id":"p1"}],
          ["execution_error",{"node_type":"KSampler","exception_message":"CUDA out of memory"}]
        ]},"outputs":{}}}
        """
        XCTAssertEqual(ComfyUIHistory.state(from: Data(body.utf8), promptID: "p1"), .failed("KSampler: CUDA out of memory"))
    }

    func testRejectionMessageNamesTheNode() {
        let body = """
        {"error":{"type":"prompt_outputs_failed_validation","message":"Prompt outputs failed validation","details":""},
         "node_errors":{"4":{"errors":[{"message":"Value not in list","details":"ckpt_name: 'x.safetensors' not in []"}],"class_type":"CheckpointLoaderSimple"}}}
        """
        XCTAssertEqual(ComfyUIHistory.rejectionMessage(from: Data(body.utf8)),
                       "CheckpointLoaderSimple: Value not in list — ckpt_name: 'x.safetensors' not in []")
    }

    func testParseCheckpoints() {
        let body = #"{"CheckpointLoaderSimple":{"input":{"required":{"ckpt_name":[["a.safetensors","b.ckpt"],{}]}}}}"#
        XCTAssertEqual(ComfyUIClient.parseCheckpoints(Data(body.utf8)), ["a.safetensors", "b.ckpt"])
        XCTAssertEqual(ComfyUIClient.parseCheckpoints(Data("{}".utf8)), [])
    }

    func testURLs() {
        let root = ComfyUIURL.root(from: "192.168.1.20:8188/")
        XCTAssertEqual(root?.absoluteString, "http://192.168.1.20:8188")
        XCTAssertNil(ComfyUIURL.root(from: "http://example.com:8188"), "plaintext to a public host is refused")
        XCTAssertEqual(ComfyUIURL.webSocket(root: URL(string: "https://gpu.tail1.ts.net")!, clientID: "c")?.absoluteString,
                       "wss://gpu.tail1.ts.net/ws?clientId=c")
        let file = ComfyUIOutputFile(filename: "a b.png", subfolder: "", type: "output")
        XCTAssertEqual(ComfyUIURL.view(root: root!, file: file)?.absoluteString,
                       "http://192.168.1.20:8188/view?filename=a%20b.png&subfolder=&type=output")
    }

    func testProgressTrackerIgnoresOtherPrompts() {
        var tracker = ComfyUIProgressTracker(promptID: "mine", isVideo: true)
        XCTAssertNil(tracker.consume(#"{"type":"progress","data":{"value":1,"max":10,"prompt_id":"theirs"}}"#))
        let start = Date()
        _ = tracker.consume(#"{"type":"progress","data":{"value":1,"max":10,"prompt_id":"mine"}}"#, now: start)
        let update = tracker.consume(#"{"type":"progress","data":{"value":2,"max":10,"prompt_id":"mine"}}"#,
                                     now: start.addingTimeInterval(3))
        XCTAssertEqual(update?.step, 2)
        XCTAssertEqual(update?.totalSteps, 10)
        XCTAssertEqual(update?.isVideo, true)
        XCTAssertEqual(update?.estimatedTimeRemaining ?? 0, 24, accuracy: 0.01)
    }
}

final class LocalAIMediaTests: XCTestCase {

    func testImageBody() {
        var request = LocalAIMedia.ImageRequest(model: "flux", prompt: "a fox", width: 768, height: 512)
        request.negativePrompt = "blurry"
        request.steps = 20
        request.inputImage = Data([1, 2, 3])
        let body = request.body()
        XCTAssertEqual(body["size"] as? String, "768x512")
        XCTAssertEqual(body["negative_prompt"] as? String, "blurry")
        XCTAssertEqual(body["step"] as? Int, 20)
        XCTAssertEqual(body["file"] as? String, Data([1, 2, 3]).base64EncodedString())
    }

    func testVideoBody() {
        var request = LocalAIMedia.VideoRequest(model: "wan", prompt: "waves")
        request.startImage = Data([9])
        let body = request.body()
        XCTAssertEqual(body["num_frames"] as? Int, 49)
        XCTAssertEqual(body["response_format"] as? String, "b64_json")
        XCTAssertEqual(body["start_image"] as? String, Data([9]).base64EncodedString())
        XCTAssertNil(body["negative_prompt"])
    }

    func testPayloadShapes() {
        let root = URL(string: "http://10.0.0.5:8080")!
        let inline = #"{"data":[{"b64_json":"AQID"}]}"#
        XCTAssertEqual(LocalAIMedia.payload(from: Data(inline.utf8), root: root), .inline(Data([1, 2, 3])))
        let relative = #"{"created":1,"data":[{"url":"/generated-videos/abc.mp4"}]}"#
        XCTAssertEqual(LocalAIMedia.payload(from: Data(relative.utf8), root: root),
                       .remote(URL(string: "http://10.0.0.5:8080/generated-videos/abc.mp4")!))
        XCTAssertNil(LocalAIMedia.payload(from: Data(#"{"data":[]}"#.utf8), root: root))
    }

    func testErrorMessage() {
        XCTAssertEqual(LocalAIMedia.errorMessage(from: Data(#"{"error":{"code":500,"message":"model not found"}}"#.utf8)),
                       "model not found")
    }

    func testRootStripsV1() {
        XCTAssertEqual(LocalAIURL.root(from: "http://pc.tail1.ts.net:8080/v1")?.absoluteString,
                       "http://pc.tail1.ts.net:8080")
        XCTAssertTrue(LocalAISettings.nameSuggestsVideo("wan2.2-ti2v-5b"))
        XCTAssertFalse(LocalAISettings.nameSuggestsVideo("flux.1-dev"))
    }

    func testRoutingPrefersSelfHostedServersBeforeCloud() {
        let route = ImageGenerationRouting.fallbackRoute(
            drawThingsServerURL: "", drawThingsModel: "",
            grokKey: { "k" }, grokModel: "grok",
            openAIKey: { nil }, openAIModel: "gpt-image-2",
            comfyUIServerURL: "http://10.0.0.5:8188", comfyUIModel: "ckpt:a.safetensors")
        XCTAssertEqual(route?.provider, .comfyUI)
        XCTAssertEqual(route?.model, "ckpt:a.safetensors")
        let explicit = ImageGenerationRouting.explicitRoute(
            provider: .localAI, model: "flux", onDeviceModelName: nil, drawThingsModel: "",
            grokKey: { nil }, openAIKey: { nil }, geminiKey: { nil })
        XCTAssertEqual(explicit, ImageGenerationRoute(provider: .localAI, model: "flux", apiKey: "local", isExplicit: true))
    }
}

final class SelfHostedMediaCatalogTests: XCTestCase {

    func testCatalogListsConfiguredServersAsImageModels() {
        var source = MockModelCatalogDataSource()
        source.comfyUIConfigured = true
        source.selectedComfyUIModel = "wf:abc"
        source.localAIConfigured = true
        source.selectedLocalAIModel = "flux"
        let entities = ModelCatalog.entities(from: source)
        XCTAssertTrue(entities.contains { $0.id == "ComfyUI::wf:abc" })
        XCTAssertTrue(entities.contains { $0.id == "LocalAI::flux" })
        XCTAssertTrue(ModelCatalog.isImageGenerationModel(provider: .comfyUI, modelID: "wf:abc"))
        XCTAssertTrue(ModelCatalog.supportsImageEditing(provider: .localAI, modelID: "flux"))
    }

}
