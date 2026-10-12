//
//  LLMEngineSeamTests.swift
//  AriTests
//
//  The parts of the local engine that decide things before and after the model
//  runs: which template and sampling a model name gets, how a reply is cleaned
//  and recorded, how history is sanitised. MLX aborts in the Simulator, so
//  nothing here loads a model. A path with no config.json makes the loader
//  return before it touches MLX, and an empty path (the cloud case) never
//  starts one.
//

import XCTest
@testable import Ari

final class LLMEngineSeamTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var defaultsKeys: [String] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        for key in defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        tempDirs = []
        defaultsKeys = []
        super.tearDown()
    }

    /// An engine for a model that is not on disk: the load finishes at once,
    /// without MLX, and leaves only what `init` decided.
    private func engine(named name: String) async -> LLM {
        let llm = LLM(from: "/nonexistent/cov/\(name)")
        await llm.awaitModelLoad()
        return llm
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("llm-seam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: Template selection from the model name

    func testGemmaModelsGetTheGemmaTemplateAndAreVision() async {
        for name in ["gemma-4-e2b-it-4bit", "gemma-3-4b-it", "gemma-2-9b", "gemma4-x"] {
            let llm = await engine(named: name)
            XCTAssertEqual(llm.template?.prefix, "<bos>", name)
            XCTAssertEqual(llm.stopSequence, "<end_of_turn>", name)
            XCTAssertTrue(llm.isVLM == (name != "gemma-2-9b"), name)
        }
    }

    func testGemma3nIsTextOnly() async {
        let llm = await engine(named: "gemma-3n-E2B-it-lm-4bit")
        XCTAssertFalse(llm.isVLM)
        XCTAssertEqual(llm.template?.prefix, "<bos>")
    }

    func testVisionModelNamesAreDetected() async {
        for name in ["Qwen2.5-VL-3B-Instruct-4bit", "SmolVLM-500M-Instruct-bf16", "paligemma-3b", "foo-vlm-bar"] {
            let llm = await engine(named: name)
            XCTAssertTrue(llm.isVLM, name)
        }
        let text = await engine(named: "Qwen3-4B-4bit")
        XCTAssertFalse(text.isVLM)
    }

    func testQwen35UsesTheSamplingForItsThinkingMode() async {
        let fast = await engine(named: "Qwen3.5-4B-4bit")
        XCTAssertEqual(fast.topK, 20)
        XCTAssertEqual(fast.topP, 0.8)
        XCTAssertEqual(fast.temp, 0.7)
        XCTAssertTrue(fast.isVLM)
        XCTAssertTrue(fast.template?.bot.prefix.contains("<think>") == true, "thinking is pre-closed")

        let thinking = await engine(named: "Qwen3.5-thinking-4B")
        XCTAssertEqual(thinking.topK, 20)
        XCTAssertEqual(thinking.topP, 0.95)
        XCTAssertEqual(thinking.temp, 1.0)
        XCTAssertEqual(thinking.template?.bot.prefix, "<|im_start|>assistant\n")
    }

    func testQwen3ThinkingSwitchesTheUserSuffix() async {
        let plain = await engine(named: "Qwen3-8B-4bit")
        XCTAssertTrue(plain.template?.user.suffix.contains("/no_think") == true)
        let thinking = await engine(named: "Qwen3-4B-2507")
        XCTAssertTrue(thinking.template?.user.suffix.contains("/think") == true)
        XCTAssertFalse(thinking.template?.user.suffix.contains("/no_think") == true)
    }

    func testOtherFamiliesMapToTheirTemplates() async {
        let r1 = await engine(named: "DeepSeek-R1-Distill-Qwen-1.5B-4bit")
        XCTAssertTrue(r1.template?.bot.prefix.contains("thinking") == true)
        let ds = await engine(named: "deepseek-coder")
        XCTAssertEqual(ds.template?.user.prefix, "User: ")
        let llama = await engine(named: "Llama-3-8B")
        XCTAssertEqual(llama.template?.prefix, "[INST] ")
        let mistral = await engine(named: "Mistral-7B")
        XCTAssertEqual(mistral.template?.user.prefix, "[INST] ")
        let alpaca = await engine(named: "alpaca-7b")
        XCTAssertEqual(alpaca.stopSequence, "###")
        let phi = await engine(named: "Phi-4-mini-reasoning-4bit")
        XCTAssertEqual(phi.template?.stopSequence, "<|im_end|>")
        let unknown = await engine(named: "mystery-model")
        XCTAssertEqual(unknown.template?.stopSequence, "<|im_end|>", "unrecognised names fall back to ChatML")
    }

    func testTemplateChangesKeepStopSequenceAndPreprocessInStep() async {
        let llm = await engine(named: "mystery-model")
        llm.template = .alpaca("Be brief")
        XCTAssertEqual(llm.stopSequence, "###")
        XCTAssertEqual(llm.preprocess("hi", []), "Be brief\n\n### Instruction:\nhi\n\n### Response:\n")
        llm.template = nil
        XCTAssertNil(llm.stopSequence)
        XCTAssertEqual(llm.preprocess("raw", []), "raw")
    }

    // MARK: Overrides

    /// Saved the way Settings saves it: under the model's lowercased name, while
    /// the engine is handed the model's directory path.
    func testATemplateSavedInSettingsUnderTheModelNameApplies() async throws {
        let name = "Cov-Named-\(UUID().uuidString.prefix(6))"
        let key = "CustomTemplate_\(name.lowercased())"
        defaultsKeys.append(key)
        let custom = CustomTemplate(prefix: "N:", userPrefix: "U[", userSuffix: "]", botPrefix: "B[", stopSequence: "NSTOP")
        UserDefaults.standard.set(try JSONEncoder().encode(custom), forKey: key)
        let llm = await engine(named: name)
        XCTAssertEqual(llm.template?.prefix, "N:")
        XCTAssertEqual(llm.stopSequence, "NSTOP")
    }

    func testACustomTemplateOverridesTheDefaultForUserModels() async throws {
        let name = "cov-custom-\(UUID().uuidString.prefix(6))"
        let key = "CustomTemplate_/nonexistent/cov/\(name.lowercased())"
        defaultsKeys.append(key)
        let custom = CustomTemplate(prefix: "P:", systemPrefix: "S[", systemSuffix: "]", userPrefix: "U[", userSuffix: "]",
                                    botPrefix: "B[", botSuffix: "]", stopSequence: "STOP", systemPrompt: "sys")
        UserDefaults.standard.set(try JSONEncoder().encode(custom), forKey: key)
        let llm = await engine(named: name)
        XCTAssertEqual(llm.template?.prefix, "P:")
        XCTAssertEqual(llm.template?.systemPrompt, "sys")
        XCTAssertEqual(llm.stopSequence, "STOP", "the override's stop sequence is the one generation watches for")
        XCTAssertEqual(llm.preprocess("q", []), "P:S[sys]U[q]B[", "and its format is the one prompts are built in")
    }

    func testTheBundledModelIgnoresACustomTemplate() async throws {
        let key = "CustomTemplate_/nonexistent/cov/gemma-4-e2b-it-4bit"
        defaultsKeys.append(key)
        let custom = CustomTemplate(prefix: "SHOULD-NOT-APPLY", stopSequence: "X", systemPrompt: nil)
        UserDefaults.standard.set(try JSONEncoder().encode(custom), forKey: key)
        let llm = await engine(named: "gemma-4-e2b-it-4bit")
        XCTAssertEqual(llm.template?.prefix, "<bos>")
    }

    func testSavedSamplingOverridesApplyForUserModels() async throws {
        let name = "cov-sampling-\(UUID().uuidString.prefix(6))"
        defaultsKeys.append("ModelParams_\(name)")
        ModelSamplingParams(temperature: 0.11, topK: 7, topP: 0.5, repeatPenalty: 1.3).save(for: name)
        let llm = await engine(named: name)
        XCTAssertEqual(llm.temp, 0.11, accuracy: 0.0001)
        XCTAssertEqual(llm.topK, 7)
        XCTAssertEqual(llm.topP, 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(llm.repeatPenalty), 1.3, accuracy: 0.0001)
    }

    func testSamplingParamsRoundTripAndRemove() {
        let name = "cov-roundtrip-\(UUID().uuidString.prefix(6))"
        defaultsKeys.append("ModelParams_\(name)")
        XCTAssertNil(ModelSamplingParams.load(for: name))
        ModelSamplingParams(temperature: 0.3).save(for: name)
        let loaded = ModelSamplingParams.load(for: name)
        XCTAssertEqual(loaded?.temperature, 0.3)
        XCTAssertNil(loaded?.topK)
        ModelSamplingParams.remove(for: name)
        XCTAssertNil(ModelSamplingParams.load(for: name))
    }

    func testCustomTemplateRoundTripsThroughJSON() throws {
        let original = CustomTemplate(prefix: "a", systemPrefix: "b", systemSuffix: "c", userPrefix: "d", userSuffix: "e",
                                      botPrefix: "f", botSuffix: "g", stopSequence: "h", systemPrompt: "i", imageMarker: "<img>")
        let decoded = try JSONDecoder().decode(CustomTemplate.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded.prefix, "a")
        XCTAssertEqual(decoded.botSuffix, "g")
        XCTAssertEqual(decoded.stopSequence, "h")
        XCTAssertEqual(decoded.imageMarker, "<img>")
        XCTAssertEqual(CustomTemplate().userPrefix, "")
    }

    func testTheURLInitialisersCarryTheTemplate() async {
        let url = URL(fileURLWithPath: "/nonexistent/cov/anything")
        let llm = LLM(from: url, template: .chatML("S"))
        await llm.awaitModelLoad()
        XCTAssertEqual(llm.template?.systemPrompt, "S")
        XCTAssertEqual(llm.stopSequence, "<|im_end|>")
        XCTAssertEqual(llm.modelPath, url.path)
        let plain = LLM(from: url, stopSequence: "END")
        await plain.awaitModelLoad()
        XCTAssertEqual(plain.modelPath, url.path)
    }

    func testPathBridgesToTheLegacyCString() {
        let llm = LLM(from: "")
        XCTAssertEqual(llm.modelPath, "")
        llm.path = Array("/some/where".utf8CString)
        XCTAssertEqual(llm.modelPath, "/some/where")
        XCTAssertEqual(llm.path, Array("/some/where".utf8CString))
        XCTAssertFalse(llm.isModelLoaded)
    }

    // MARK: Model size

    func testModelSizeLimitIsThreeQuartersOfMemory() {
        let physicalMB = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
        XCTAssertEqual(LLM.deviceModelSizeLimitMB, Int(Double(physicalMB) * 0.75))
        XCTAssertFalse(LLM.isModelTooLargeForDevice(weightsMB: 1))
        XCTAssertTrue(LLM.isModelTooLargeForDevice(weightsMB: Int64(physicalMB)))
        let limit = Int64(LLM.deviceModelSizeLimitMB)
        XCTAssertFalse(LLM.isModelTooLargeForDevice(weightsMB: limit * 10 / 12), "20% overhead is allowed for")
        XCTAssertTrue(LLM.isModelTooLargeForDevice(weightsMB: limit * 10 / 12 + 10))
    }

    func testWeightSizeCountsOnlyWeightFiles() throws {
        let dir = try tempDir()
        let mb = Data(count: 1024 * 1024)
        try mb.write(to: dir.appendingPathComponent("a.safetensors"))
        try mb.write(to: dir.appendingPathComponent("b.safetensors"))
        try mb.write(to: dir.appendingPathComponent("c.gguf"))
        try mb.write(to: dir.appendingPathComponent("notes.txt"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        XCTAssertEqual(LLM.estimateModelWeightsMB(at: dir.path), 3)
        XCTAssertEqual(LLM.estimateModelWeightsMB(at: dir.appendingPathComponent("missing").path), 0)
    }

    func testAModelTooLargeForTheDeviceIsRefusedBeforeLoading() async throws {
        let dir = try tempDir().appendingPathComponent("huge-model-4bit")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let weights = dir.appendingPathComponent("model.safetensors")
        XCTAssertTrue(FileManager.default.createFile(atPath: weights.path, contents: nil))
        let handle = try FileHandle(forWritingTo: weights)
        // Sparse: reports a size far beyond any machine's memory, uses no disk.
        try handle.truncate(atOffset: UInt64(ProcessInfo.processInfo.physicalMemory) * 4)
        try handle.close()
        let llm = LLM(from: dir.path)
        await llm.awaitModelLoad()
        let message = try XCTUnwrap(llm.modelLoadError)
        XCTAssertTrue(message.contains("too large for this device"))
        XCTAssertTrue(message.contains("huge-model-4bit"))
        XCTAssertFalse(llm.isModelLoaded)
    }

    // MARK: Thinking text

    func testClosedThinkBlocksAreRemoved() {
        let llm = LLM(from: "")
        XCTAssertEqual(llm.removeThinkText(from: "<think>hmm</think>Answer"), "Answer")
        XCTAssertEqual(llm.removeThinkText(from: "A<think>x</think>B<think>y</think>C"), "ABC")
    }

    func testAnOpenThinkBlockShowsAnIndicatorWhileStreamingAndNothingWhenFinal() {
        let llm = LLM(from: "")
        XCTAssertEqual(llm.removeThinkText(from: "<think>still going"), "Thinking...")
        XCTAssertEqual(llm.removeThinkText(from: "<think>still going", isFinal: true), "")
        XCTAssertEqual(llm.removeThinkText(from: "Before <think>still going"), "Before")
    }

    func testAPartialThinkTagIsHeldBack() {
        let llm = LLM(from: "")
        XCTAssertEqual(llm.removeThinkText(from: "<thi"), "Thinking...")
        XCTAssertEqual(llm.removeThinkText(from: "<"), "Thinking...")
        XCTAssertEqual(llm.removeThinkText(from: "  "), "  ")
        XCTAssertEqual(llm.removeThinkText(from: "<b>"), "<b>", "other tags are content")
    }

    func testUntaggedThinkingProcessIsCutAtTheAnswer() {
        let llm = LLM(from: "")
        let raw = "Thinking Process:\n1. Look at it.\n2. Decide.\n\nHere is the answer."
        XCTAssertEqual(llm.removeThinkText(from: raw), "Here is the answer.")
        XCTAssertEqual(llm.removeThinkText(from: "Thinking Process:\n1. Still going"), "Thinking...")
        XCTAssertEqual(llm.removeThinkText(from: "**Thinking Process**\n\n## Result\nDone"), "## Result\nDone")
    }

    @MainActor
    func testSetOutputStripsControlTokensAndThePrompt() {
        let llm = LLM(from: "")
        llm.setOutput(to: "<|im_start|>user\nhello<|im_end|>\n<|im_start|>assistant\nHi there<|im_end|>")
        XCTAssertEqual(llm.output, "Hi there")
        llm.setOutput(to: "<think>x</think>Result<|endoftext|>")
        XCTAssertEqual(llm.output, "Result")
        llm.setOutput(to: "<｜Assistant｜>Done<｜end▁of▁sentence｜>")
        XCTAssertEqual(llm.output, "Done")
        llm.setOutput(to: "a<|im_start|>assistantb")
        XCTAssertEqual(llm.output, "b", "assistant marker without a newline still cuts the echoed prompt")
    }

    // MARK: History sanitising

    func testSanitiseStripsControlTokensAndTrims() {
        XCTAssertEqual(LLM.sanitizeHistoryContent("  <start_of_turn>user\nHi<end_of_turn> \n"), "user\nHi")
        XCTAssertEqual(LLM.sanitizeHistoryContent("<bos>Hello</s>"), "Hello")
        XCTAssertEqual(LLM.sanitizeHistoryContent("<|im_start|><|im_end|>"), "")
    }

    func testSanitiseDropsTheMarkeredCodeSessionPrompt() {
        let wrapped = "\(LLM.codeSessionToolsBeginMarker)\nbig tool prompt\n\(LLM.codeSessionToolsEndMarker)\n\nfix the bug"
        XCTAssertEqual(LLM.sanitizeHistoryContent(wrapped), "fix the bug")
    }

    func testSanitiseDropsALegacyUnmarkeredToolPrompt() {
        let legacy = """
        You are an AI coding assistant with access to the user's workspace(s): /tmp/x

        ## Tool Usage Format
        use json

        ## Available Tools
        - read_file

        what does main do?
        """
        XCTAssertEqual(LLM.sanitizeHistoryContent(legacy), "what does main do?")
        let partial = "## Tool Usage Format\n\n## Available Tools\n\nnot all signatures"
        XCTAssertEqual(LLM.sanitizeHistoryContent(partial), partial.trimmingCharacters(in: .whitespacesAndNewlines),
                       "all three signatures are needed to treat it as the injected prompt")
    }

    // MARK: Replies

    func testUnhelpfulOutputIsRecognised() {
        let llm = LLM(from: "")
        for bad in ["", "   ", "...", "..", ".", "Thinking...", "… …", "x", "?!",
                    "[Generation stopped: Repetitive output detected]"] {
            XCTAssertTrue(llm.isUnhelpfulOutput(bad), "'\(bad)'")
        }
        for good in ["Yes", "No", "OK", "Hi", "42", "```", "#", "👍", "A real answer."] {
            XCTAssertFalse(llm.isUnhelpfulOutput(good), "'\(good)'")
        }
    }

    func testThePromptGuideQuotesTheCleanedInput() {
        let llm = LLM(from: "")
        let guide = llm.getPromptGuide(for: " <start_of_turn>fix it<end_of_turn> ")
        XCTAssertTrue(guide.contains("Instead of \"fix it\""))
        XCTAssertFalse(guide.contains("<start_of_turn>"))
        XCTAssertTrue(guide.hasPrefix("I need more context"))
    }

    func testGenerationWithoutALoadedModelSaysSo() async {
        let llm = LLM(from: "")
        var pieces: [String] = []
        for await piece in llm.getResponse(from: "hello") { pieces.append(piece) }
        XCTAssertEqual(pieces, ["Error: Model not loaded. Please ensure model files are present."])
    }

    @InferenceActor
    func testRespondRecordsAnAcceptableReplyAndNotifies() async {
        let llm = LLM(from: "")
        var posted: [String] = []
        var deltas: [String?] = []
        llm.postprocess = { posted.append($0) }
        llm.update = { deltas.append($0) }
        await llm.respond(to: "What is 2+2?")
        let expected = "Error: Model not loaded. Please ensure model files are present."
        XCTAssertEqual(posted, [expected])
        XCTAssertEqual(deltas.count, 2)
        XCTAssertEqual(deltas[0], expected)
        XCTAssertNil(deltas[1], "the stream is closed with nil")
        XCTAssertEqual(llm.history.map(\.content), ["What is 2+2?", expected])
        XCTAssertEqual(llm.history.map(\.role), [.user, .bot])
        XCTAssertTrue(llm.isAvailable)
        XCTAssertEqual(llm.output, expected)
    }

    @InferenceActor
    func testRespondReplacesAnUnhelpfulReplyWithAGuideAndDoesNotRecordIt() async {
        let llm = LLM(from: "")
        var posted: [String] = []
        llm.postprocess = { posted.append($0) }
        await llm.respond(to: "huh") { _ in "..." }
        XCTAssertEqual(posted.count, 1)
        XCTAssertTrue(posted[0].contains("Instead of \"huh\""))
        XCTAssertTrue(llm.history.isEmpty, "a refusal to answer is not conversation history")
    }

    @InferenceActor
    func testRespondStripsThinkingAndTemplateMarkersBeforeRecording() async {
        let llm = LLM(from: "")
        llm.template = .gemma()
        await llm.respond(to: "q") { _ in "<think>plan</think><start_of_turn>model\nThe answer<end_of_turn>" }
        XCTAssertEqual(llm.history.last?.content, "The answer")
    }

    @InferenceActor
    func testRespondSanitisesTheStoredUserTurnAndTrimsHistory() async {
        let llm = LLM(from: "", history: [Ari.Chat(role: .user, content: "old q"), Ari.Chat(role: .bot, content: "old a")])
        llm.historyLimit = 2
        await llm.respond(to: "<|im_start|>new q") { _ in "new a" }
        XCTAssertEqual(llm.history.map(\.content), ["new q", "new a"], "oldest pair dropped, control tokens never stored")
    }

    @InferenceActor
    func testRespondIsSkippedWhileAnotherIsInFlight() async {
        let llm = LLM(from: "")
        var calls = 0
        await llm.respond(to: "outer") { [llm] _ in
            calls += 1
            // Re-entrancy: the engine is busy, so this must return at once.
            await llm.respond(to: "inner") { _ in calls += 100; return "x" }
            return "outer reply"
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(llm.history.map(\.content), ["outer", "outer reply"])
    }

    @InferenceActor
    func testCompletionStreamsTheWholeReply() async {
        let llm = LLM(from: "")
        let text = await llm.getCompletion(from: "hello")
        XCTAssertTrue(text.hasPrefix("Error: Model not loaded"))
        XCTAssertTrue(llm.isAvailable)
    }

    func testStopAndCleanupResetState() {
        let llm = LLM(from: "", history: [Ari.Chat(role: .user, content: "x")])
        llm.stop()
        llm.cleanup()
        XCTAssertTrue(llm.history.isEmpty)
        XCTAssertFalse(llm.isModelLoaded)
        llm.releaseModelContainer()
        XCTAssertNil(llm.modelLoadError)
    }

    func testRecoverFromLengthyYieldsTheShortReply() async {
        let llm = LLM(from: "")
        let (stream, continuation) = AsyncStream<String>.makeStream()
        llm.recoverFromLengthy("long", to: continuation)
        continuation.finish()
        var out: [String] = []
        for await piece in stream { out.append(piece) }
        XCTAssertEqual(out, ["tl;dr"])
    }

    func testVisionTargetSizeFollowsTheModelFamily() async {
        let gemma = await engine(named: "gemma-4-e2b-it-4bit")
        XCTAssertEqual(gemma.getVisionTargetSize(), CGSize(width: 896, height: 896))
        let qwen = await engine(named: "Qwen2.5-VL-3B-Instruct-4bit")
        XCTAssertEqual(qwen.getVisionTargetSize(), CGSize(width: 448, height: 448))
        let smol = await engine(named: "SmolVLM-500M")
        XCTAssertEqual(smol.getVisionTargetSize(), CGSize(width: 384, height: 384))
        let other = await engine(named: "mystery-vl-model")
        XCTAssertEqual(other.getVisionTargetSize(), CGSize(width: 512, height: 512))
    }

    // MARK: Template text

    func testPreprocessWrapsHistoryAndInput() {
        let history = [Ari.Chat(role: .user, content: "Hi"), Ari.Chat(role: .bot, content: "Hello")]
        XCTAssertEqual(
            Template.chatML("Be nice").preprocess("Next?", history),
            "<|im_start|>system\nBe nice<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\nHello<|im_end|>\n<|im_start|>user\nNext?<|im_end|>\n<|im_start|>assistant\n"
        )
        XCTAssertEqual(Template.chatML().preprocess("x", []),
                       "<|im_start|>user\nx<|im_end|>\n<|im_start|>assistant\n", "no system prompt, no system block")
    }

    func testGemmaTemplateCarriesBosAndADefaultPersona() {
        let text = Template.gemma().preprocess("hey", [])
        XCTAssertTrue(text.hasPrefix("<bos><start_of_turn>system\nYou are a helpful"))
        XCTAssertTrue(text.hasSuffix("<start_of_turn>user\nhey<end_of_turn>\n<start_of_turn>model\n"))
        XCTAssertTrue(Template.gemma("Mine").preprocess("x", []).contains("system\nMine<end_of_turn>"))
    }

    func testLlamaDropsTheTrailingSpaceOfTheBotPrefix() {
        XCTAssertEqual(Template.llama().preprocess("hi", []), "[INST] hi [/INST]")
        XCTAssertEqual(Template.llama("sys").preprocess("hi", [Ari.Chat(role: .bot, content: "yo")]),
                       "[INST] <<SYS>>\nsys\n<</SYS>>\n\n yo</s><s>[INST] hi [/INST]")
    }

    func testMistralHasNoSystemSlot() {
        XCTAssertEqual(Template.mistral.preprocess("go", [Ari.Chat(role: .user, content: "a"), Ari.Chat(role: .bot, content: "b")]),
                       "[INST] a [/INST]b</s> [INST] go [/INST]")
    }

    func testRemainingTemplatesAreWellFormed() {
        let deepseek = Template.deepseek("S").preprocess("q", [])
        XCTAssertTrue(deepseek.hasPrefix(Template.deepseek().system.prefix + "S\n\nUser: q"))
        XCTAssertTrue(deepseek.hasSuffix("Assistant:"))
        XCTAssertTrue(Template.deepseekR1().preprocess("q", []).hasSuffix("<｜Assistant｜><｜thinking｜>\n"))
        XCTAssertTrue(Template.qwen3(nil, true).preprocess("q", []).contains("q /think<|im_end|>"))
        XCTAssertTrue(Template.qwen35(nil, false).preprocess("q", []).hasSuffix("<think>\n</think>\n\n"))
        XCTAssertTrue(Template.qwen35("Mine", true).preprocess("q", []).contains("Mine"))
        XCTAssertEqual(Template.alpaca().stopSequence, "###")
    }

    func testAMissingModelFileLoadsNothingAndLeavesNoError() async {
        for name in ["model-Q4_K_M.gguf", "some-folder-4bit"] {
            let llm = await engine(named: name)
            XCTAssertFalse(llm.isModelLoaded, name)
            XCTAssertNil(llm.modelLoadError, "a model that isn't downloaded is not a load error")
        }
    }

    func testPlatformSizedArraysScoopOutAChunk() {
        var values = ["a", "b", "c", "d", "e", "f"]
        values.scoup(2)
        XCTAssertEqual(values, ["a", "b", "e", "f"])
        values.scoup(0)
        XCTAssertEqual(values, ["a", "b", "e", "f"])
    }

    func testHuggingFaceModelBuildsItsFilter() {
        let model = HuggingFaceModel.tinyLLaMA(.Q8_0, "S")
        XCTAssertEqual(model.name, "TheBloke/TinyLlama-1.1B-Chat-v1.0-GGUF")
        XCTAssertEqual(model.filterRegexPattern, "(?i)Q8_0")
        XCTAssertEqual(model.template.systemPrompt, "S")
        XCTAssertEqual(Quantization.mlx_4bit.rawValue, "mlx_4bit")
    }
}
