//
//  CheckpointImportTests.swift
//  AriTests
//
//  Single-file Stable Diffusion checkpoints: the header-only classification
//  the importer rests on, the key translation into the MLX network, CLIP's
//  tokenizer and the samplers' arithmetic — everything about the checkpoint
//  path that can run without MLX, which aborts in the Simulator.
//
//  Fixtures are tiny synthetic safetensors files with the real key names and
//  the shapes the classifier reads; the real checkpoints are gigabytes and
//  belong only to the opt-in live test in Packages/MLXDiffusionKit.
//

import XCTest
import CheckpointKit
@testable import Ari

final class CheckpointImportTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("checkpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    typealias Entry = (name: String, dtype: String, shape: [Int])

    private let vae: [Entry] = [
        ("first_stage_model.decoder.conv_in.weight", "F16", [2, 4, 1, 1]),
        ("first_stage_model.encoder.conv_in.weight", "F16", [2, 3, 1, 1]),
    ]

    private func sdxl(inputChannels: Int = 4, labelWidth: Int = 2816, extra: [Entry] = []) -> [Entry] {
        [
            ("model.diffusion_model.input_blocks.0.0.weight", "F16", [2, inputChannels, 1, 1]),
            ("model.diffusion_model.label_emb.0.0.weight", "F16", [2, labelWidth]),
            ("model.diffusion_model.input_blocks.4.1.transformer_blocks.0.attn2.to_k.weight", "F16", [2, 2048]),
            ("conditioner.embedders.0.transformer.text_model.embeddings.token_embedding.weight", "F16", [3, 2]),
            ("conditioner.embedders.0.transformer.text_model.embeddings.position_ids", "I64", [1, 3]),
            ("conditioner.embedders.1.model.token_embedding.weight", "F16", [3, 2]),
            ("conditioner.embedders.1.model.text_projection", "F16", [2, 2]),
        ] + vae + extra
    }

    private func sd(context: Int, extra: [Entry] = []) -> [Entry] {
        var entries: [Entry] = [
            ("model.diffusion_model.input_blocks.0.0.weight", "F16", [2, 4, 1, 1]),
            ("model.diffusion_model.input_blocks.1.1.transformer_blocks.0.attn2.to_k.weight", "F16", [2, context]),
        ]
        if context == 768 {
            entries.append(("cond_stage_model.transformer.text_model.embeddings.token_embedding.weight", "F16", [3, 2]))
        } else {
            entries.append(("cond_stage_model.model.token_embedding.weight", "F16", [3, 2]))
        }
        return entries + vae + extra
    }

    @discardableResult
    private func checkpoint(_ name: String, _ entries: [Entry], metadata: [String: String]? = nil) throws -> URL {
        let url = root.appendingPathComponent(name)
        try SafetensorsHeader.encode(entries, metadata: metadata).write(to: url)
        return url
    }

    private func rejection(_ url: URL) -> CheckpointRejection? {
        do {
            _ = try CheckpointInspector.inspect(fileAt: url)
            return nil
        } catch let rejection as CheckpointRejection {
            return rejection
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    private let anywhere: ModelImporter.CheckpointGate = { _ in nil }

    // MARK: Header

    func testTheHeaderIsReadWithoutTheData() throws {
        let url = try checkpoint("tiny.safetensors", sdxl(), metadata: ["format": "pt"])
        let header = try SafetensorsHeader.read(from: url)
        XCTAssertEqual(header.tensors.count, sdxl().count)
        XCTAssertEqual(header.metadata["format"], "pt")
        XCTAssertEqual(header.tensors["model.diffusion_model.label_emb.0.0.weight"]?.shape, [2, 2816])
        XCTAssertEqual(header.dataOffset % 8, 0, "the header is padded to eight bytes")
    }

    func testATruncatedDownloadIsCaughtFromTheHeader() throws {
        let url = try checkpoint("partial.safetensors", sdxl())
        let data = try Data(contentsOf: url)
        try data.prefix(data.count - 100).write(to: url)
        guard case .truncated = rejection(url) else { return XCTFail("expected truncated") }
    }

    func testAFileThatIsNotSafetensorsIsSaidSo() throws {
        let url = root.appendingPathComponent("junk.safetensors")
        try Data("this is not a model".utf8).write(to: url)
        XCTAssertEqual(rejection(url), .notSafetensors)
        let empty = root.appendingPathComponent("empty.safetensors")
        try Data().write(to: empty)
        XCTAssertEqual(rejection(empty), .notSafetensors)
    }

    // MARK: Architecture

    func testAnSDXLCheckpointIsRecognised() throws {
        let description = try CheckpointInspector.inspect(fileAt: try checkpoint("xl.safetensors", sdxl()))
        XCTAssertEqual(description.family, .sdxl)
        XCTAssertEqual(description.prediction, .epsilon)
        XCTAssertEqual(description.unetDType, "F16")
        XCTAssertEqual(description.family.nativeSize, 1024)
    }

    func testAVPredictionXLModelIsMarked() throws {
        let marked = try checkpoint("noob-vpred.safetensors", sdxl(extra: [("v_pred", "F16", [0])]))
        XCTAssertEqual(try CheckpointInspector.inspect(fileAt: marked).prediction, .velocity)
    }

    func testSD15AndSD2AreRecognised() throws {
        let one = try CheckpointInspector.inspect(fileAt: try checkpoint("v1-5.safetensors", sd(context: 768)))
        XCTAssertEqual(one.family, .sd15)
        XCTAssertEqual(one.prediction, .epsilon)
        let two = try CheckpointInspector.inspect(fileAt: try checkpoint("v2-1_768-ema-pruned.safetensors", sd(context: 1024)))
        XCTAssertEqual(two.family, .sd2)
        XCTAssertEqual(two.prediction, .velocity)
        let base = try CheckpointInspector.inspect(fileAt: try checkpoint("v2-1_512-ema-pruned.safetensors", sd(context: 1024)))
        XCTAssertEqual(base.prediction, .epsilon)
    }

    func testThingsThatAreNotARunnableCheckpointAreNamed() throws {
        XCTAssertEqual(rejection(try checkpoint("lora.safetensors", [
            ("lora_unet_down_blocks_0_attentions_0_proj_in.lora_down.weight", "F16", [4, 2]),
            ("lora_unet_down_blocks_0_attentions_0_proj_in.alpha", "F16", []),
        ])), .lora)
        XCTAssertEqual(rejection(try checkpoint("peft.safetensors", sdxl(extra: [
            ("model.diffusion_model.input_blocks.4.1.proj_in.lora_A.weight", "F16", [2, 2]),
        ]))), .lora)
        XCTAssertEqual(rejection(try checkpoint("inpaint.safetensors", sdxl(inputChannels: 9))), .inpainting)
        XCTAssertEqual(rejection(try checkpoint("pix2pix.safetensors", sdxl(inputChannels: 8))), .instructPix2Pix)
        XCTAssertEqual(rejection(try checkpoint("refiner.safetensors", sdxl(labelWidth: 2560))), .sdxlRefiner)
        XCTAssertEqual(rejection(try checkpoint("flux.safetensors", [
            ("model.diffusion_model.double_blocks.0.img_attn.qkv.weight", "BF16", [2, 2]),
        ])), .flux)
        XCTAssertEqual(rejection(try checkpoint("sd3.safetensors", [
            ("model.diffusion_model.joint_blocks.0.x_block.attn.qkv.weight", "F16", [2, 2]),
        ])), .sd3)
        XCTAssertEqual(rejection(try checkpoint("unet.safetensors", [
            ("down_blocks.0.resnets.0.conv1.weight", "F16", [2, 2, 1, 1]),
        ])), .diffusersComponent)
        XCTAssertEqual(rejection(try checkpoint("vae.safetensors", [
            ("decoder.up.0.block.0.conv1.weight", "F16", [2, 2, 1, 1]),
        ])), .vaeOnly)
        XCTAssertEqual(rejection(try checkpoint("clip.safetensors", [
            ("text_model.encoder.layers.0.mlp.fc1.weight", "F16", [2, 2]),
        ])), .textEncoderOnly)
        let unetOnly = sdxl().filter { !$0.name.hasPrefix("conditioner.") && !$0.name.hasPrefix("first_stage_model.") }
        XCTAssertEqual(rejection(try checkpoint("bare.safetensors", unetOnly)),
                       .missingComponents(["CLIP ViT-L text encoder", "OpenCLIP ViT-bigG text encoder", "VAE"]))
    }

    func testEveryRejectionHasASentence() {
        let all: [CheckpointRejection] = [
            .notSafetensors, .truncated(expected: 2, actual: 1), .lora, .inpainting, .instructPix2Pix,
            .sdxlRefiner, .flux, .sd3, .diffusersComponent, .vaeOnly, .textEncoderOnly,
            .missingComponents(["VAE"]), .unrecognised,
        ]
        for rejection in all {
            let text = ModelImportError.checkpoint(rejection).errorDescription ?? ""
            XCTAssertGreaterThan(text.count, 20, "\(rejection)")
        }
        XCTAssertTrue(ModelImportError.checkpoint(.missingComponents(["VAE"])).errorDescription?.contains("VAE") == true)
    }

    // MARK: Importing

    func testTheImporterPlansACheckpointFromItsHeader() throws {
        let url = try checkpoint("yiffymix_v64Noobxl.safetensors", sdxl())
        let plan = try ModelImporter.plan(for: url, checkpointGate: anywhere)
        XCTAssertEqual(plan.kind, .imageCheckpoint(.sdxl))
        XCTAssertEqual(plan.displayName, "yiffymix_v64Noobxl")
        XCTAssertEqual(plan.files, ["yiffymix_v64Noobxl.safetensors"])
        XCTAssertEqual(plan.totalBytes, Int64(try Data(contentsOf: url).count))
    }

    func testTheImporterPassesOnTheReason() throws {
        let lora = try checkpoint("style.safetensors", [("lora_te_text_model_encoder_layers_0_mlp_fc1.lora_up.weight", "F16", [2, 2])])
        XCTAssertThrowsError(try ModelImporter.plan(for: lora, checkpointGate: anywhere)) { error in
            XCTAssertEqual(error as? ModelImportError, .checkpoint(.lora))
        }
        let xl = try checkpoint("xl.safetensors", sdxl())
        XCTAssertThrowsError(try ModelImporter.plan(for: xl) { _ in "needs a Mac" }) { error in
            XCTAssertEqual(error as? ModelImportError, .checkpointUnsupported("needs a Mac"))
        }
    }

    func testWhereMLXCantRunTheImporterSaysSo() throws {
        #if targetEnvironment(simulator)
        XCTAssertFalse(CheckpointSupport.isAvailable, "the Simulator has no MLX")
        let xl = try checkpoint("xl.safetensors", sdxl())
        XCTAssertThrowsError(try ModelImporter.plan(for: xl)) { error in
            guard case .checkpointUnsupported(let reason) = error as? ModelImportError else {
                return XCTFail("\(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
        #endif
    }

    @MainActor
    func testAnImportedCheckpointIsListedAndSelectable() async throws {
        let name = "Checkpoint Test \(UUID().uuidString.prefix(6))"
        let source = try checkpoint(name + ".safetensors", sdxl())
        let result = try await ModelImporter.importModel(from: source, checkpointGate: anywhere) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }

        XCTAssertEqual(result.plan.kind, .imageCheckpoint(.sdxl))
        let copied = result.location.appendingPathComponent(name + ".safetensors")
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: source))

        let listed = try XCTUnwrap(LocalDiffusion.shared.importedModels().first { $0.id == result.location.lastPathComponent })
        XCTAssertEqual(listed.displayName, name)
        XCTAssertEqual(listed.checkpoint?.family, .sdxl)
        XCTAssertEqual(listed.checkpoint?.isReferenced, false)
        XCTAssertEqual(listed.nativeSize, 1024)
        XCTAssertTrue(LocalDiffusion.shared.isInstalled(listed))

        do {
            _ = try await ModelImporter.importModel(from: source, checkpointGate: anywhere) { _ in }
            XCTFail("a duplicate import went through")
        } catch let error as ModelImportError {
            guard case .alreadyInstalled = error else { return XCTFail("\(error)") }
        }
    }

    @MainActor
    func testACheckpointUsedInPlaceIsNotCopiedAndNoticesWhenItGoes() async throws {
        let name = "In Place \(UUID().uuidString.prefix(6))"
        let source = try checkpoint(name + ".safetensors", sdxl())
        let result = try await ModelImporter.importModel(from: source, mode: .reference, checkpointGate: anywhere) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }

        let contents = try FileManager.default.contentsOfDirectory(atPath: result.location.path)
        XCTAssertEqual(contents, [LocalDiffusion.manifestName], "only the manifest is stored")
        let listed = try XCTUnwrap(LocalDiffusion.shared.importedModels().first { $0.id == result.location.lastPathComponent })
        XCTAssertEqual(listed.checkpoint?.isReferenced, true)
        XCTAssertTrue(LocalDiffusion.shared.isInstalled(listed))

        try FileManager.default.removeItem(at: source)
        XCTAssertFalse(LocalDiffusion.shared.isInstalled(listed), "a deleted original must not read as installed")
    }

    // MARK: Key mapping

    func testUNetKeysMapToDiffusersNames() {
        func xl(_ key: String) -> String? {
            CheckpointKeyMap.map("model.diffusion_model." + key, family: .sdxl).first?.key
        }
        XCTAssertEqual(xl("time_embed.0.weight"), "time_embedding.linear_1.weight")
        XCTAssertEqual(xl("label_emb.0.2.bias"), "add_embedding.linear_2.bias")
        XCTAssertEqual(xl("input_blocks.0.0.weight"), "conv_in.weight")
        XCTAssertEqual(xl("input_blocks.1.0.in_layers.2.weight"), "down_blocks.0.resnets.0.conv1.weight")
        XCTAssertEqual(xl("input_blocks.3.0.op.weight"), "down_blocks.0.downsamplers.0.conv.weight")
        XCTAssertEqual(xl("input_blocks.4.0.skip_connection.weight"), "down_blocks.1.resnets.0.conv_shortcut.weight")
        XCTAssertEqual(xl("input_blocks.8.1.transformer_blocks.9.attn2.to_k.weight"),
                       "down_blocks.2.attentions.1.transformer_blocks.9.attn2.to_k.weight")
        XCTAssertEqual(xl("middle_block.0.emb_layers.1.bias"), "mid_block.resnets.0.time_emb_proj.bias")
        XCTAssertEqual(xl("middle_block.1.proj_in.weight"), "mid_block.attentions.0.proj_in.weight")
        XCTAssertEqual(xl("middle_block.2.out_layers.3.weight"), "mid_block.resnets.1.conv2.weight")
        XCTAssertEqual(xl("output_blocks.0.1.transformer_blocks.0.ff.net.0.proj.weight"),
                       "up_blocks.0.attentions.0.transformer_blocks.0.ff.net.0.proj.weight")
        XCTAssertEqual(xl("output_blocks.2.2.conv.weight"), "up_blocks.0.upsamplers.0.conv.weight")
        XCTAssertEqual(xl("output_blocks.5.2.conv.bias"), "up_blocks.1.upsamplers.0.conv.bias")
        XCTAssertEqual(xl("output_blocks.8.0.out_layers.0.weight"), "up_blocks.2.resnets.2.norm2.weight")
        XCTAssertEqual(xl("out.0.weight"), "conv_norm_out.weight")
        XCTAssertEqual(xl("out.2.bias"), "conv_out.bias")
        XCTAssertNil(xl("output_blocks.9.0.in_layers.0.weight"), "XL has three levels")

        func one(_ key: String) -> String? {
            CheckpointKeyMap.map("model.diffusion_model." + key, family: .sd15).first?.key
        }
        XCTAssertEqual(one("input_blocks.9.0.op.weight"), "down_blocks.2.downsamplers.0.conv.weight")
        XCTAssertEqual(one("input_blocks.11.0.in_layers.0.weight"), "down_blocks.3.resnets.1.norm1.weight")
        XCTAssertEqual(one("output_blocks.2.1.conv.weight"), "up_blocks.0.upsamplers.0.conv.weight",
                       "the deepest 1.x level has no attention, so its upsampler is second")
        XCTAssertEqual(one("output_blocks.5.2.conv.weight"), "up_blocks.1.upsamplers.0.conv.weight")
        XCTAssertEqual(one("output_blocks.11.1.proj_out.weight"), "up_blocks.3.attentions.2.proj_out.weight")
    }

    func testTextEncoderKeysMapIncludingOpenCLIPsFusedProjection() {
        let clipL = CheckpointKeyMap.map("conditioner.embedders.0.transformer.text_model.encoder.layers.3.self_attn.q_proj.weight", family: .sdxl)
        XCTAssertEqual(clipL, [MappedTensor(component: .textEncoder, key: "text_model.encoder.layers.3.self_attn.q_proj.weight", transform: .none)])
        XCTAssertEqual(CheckpointKeyMap.map("conditioner.embedders.0.transformer.text_model.embeddings.position_ids", family: .sdxl), [])

        let fused = CheckpointKeyMap.map("conditioner.embedders.1.model.transformer.resblocks.31.attn.in_proj_weight", family: .sdxl)
        XCTAssertEqual(fused.map(\.key), [
            "text_model.encoder.layers.31.self_attn.q_proj.weight",
            "text_model.encoder.layers.31.self_attn.k_proj.weight",
            "text_model.encoder.layers.31.self_attn.v_proj.weight",
        ])
        XCTAssertEqual(fused.map(\.transform), [.splitQKV(0), .splitQKV(1), .splitQKV(2)])
        XCTAssertTrue(fused.allSatisfy { $0.component == .textEncoder2 })
        XCTAssertEqual(CheckpointKeyMap.map("conditioner.embedders.1.model.text_projection", family: .sdxl),
                       [MappedTensor(component: .textEncoder2, key: "text_projection.weight", transform: .transpose)])
        XCTAssertEqual(CheckpointKeyMap.map("conditioner.embedders.1.model.transformer.resblocks.0.mlp.c_fc.bias", family: .sdxl).first?.key,
                       "text_model.encoder.layers.0.mlp.fc1.bias")
        XCTAssertEqual(CheckpointKeyMap.map("conditioner.embedders.1.model.positional_embedding", family: .sdxl).first?.key,
                       "text_model.embeddings.position_embedding.weight")
        XCTAssertEqual(CheckpointKeyMap.map("conditioner.embedders.1.model.logit_scale", family: .sdxl), [])

        // 2.x uses 23 of ViT-H's 24 layers; 1.x's older files lack `text_model.`.
        XCTAssertEqual(CheckpointKeyMap.map("cond_stage_model.model.transformer.resblocks.23.ln_1.weight", family: .sd2), [])
        XCTAssertEqual(CheckpointKeyMap.map("cond_stage_model.model.transformer.resblocks.22.ln_1.weight", family: .sd2).first?.key,
                       "text_model.encoder.layers.22.layer_norm1.weight")
        XCTAssertEqual(CheckpointKeyMap.map("cond_stage_model.transformer.embeddings.token_embedding.weight", family: .sd15).first?.key,
                       "text_model.embeddings.token_embedding.weight")
    }

    func testVAEKeysMap() {
        func vae(_ key: String) -> MappedTensor? {
            CheckpointKeyMap.map("first_stage_model." + key, family: .sdxl).first
        }
        XCTAssertEqual(vae("decoder.up.0.block.0.nin_shortcut.weight")?.key, "decoder.up_blocks.3.resnets.0.conv_shortcut.weight")
        XCTAssertEqual(vae("decoder.up.3.upsample.conv.weight")?.key, "decoder.up_blocks.0.upsamplers.0.conv.weight")
        XCTAssertEqual(vae("encoder.down.1.downsample.conv.bias")?.key, "encoder.down_blocks.1.downsamplers.0.conv.bias")
        XCTAssertEqual(vae("decoder.norm_out.weight")?.key, "decoder.conv_norm_out.weight")
        XCTAssertEqual(vae("decoder.mid.attn_1.q.weight"), MappedTensor(component: .vae, key: "decoder.mid_block.attentions.0.to_q.weight", transform: .squeeze))
        XCTAssertEqual(vae("decoder.mid.attn_1.proj_out.bias")?.key, "decoder.mid_block.attentions.0.to_out.0.bias")
        XCTAssertEqual(vae("decoder.mid.attn_1.norm.weight"), MappedTensor(component: .vae, key: "decoder.mid_block.attentions.0.group_norm.weight", transform: .none))
        XCTAssertEqual(vae("encoder.mid.block_2.conv1.weight")?.key, "encoder.mid_block.resnets.1.conv1.weight")
        XCTAssertEqual(vae("post_quant_conv.weight")?.key, "post_quant_conv.weight")
        XCTAssertNil(vae("model_ema.decay"))
    }

    // MARK: Tokenizer

    func testTheTokenizerMatchesCLIPsVocabulary() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        XCTAssertEqual(tokenizer.vocabulary.count, 49408)
        XCTAssertEqual(tokenizer.vocabulary["!"], 0)
        XCTAssertEqual(tokenizer.vocabulary["a</w>"], 320)
        XCTAssertEqual(tokenizer.vocabulary["<|startoftext|>"], 49406)
        XCTAssertEqual(tokenizer.vocabulary["<|endoftext|>"], 49407)
        XCTAssertEqual(tokenizer.encode("a lighthouse on a cliff at sunset, oil painting"),
                       [320, 13717, 525, 320, 10625, 536, 3424, 267, 2870, 3086])
        XCTAssertEqual(tokenizer.encode("Hello   World!!"), tokenizer.encode("hello world!!"))
    }

    func testTokensArePaddedTheWayEachEncoderWasTrained() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        let l = tokenizer.tokenize("a cat", padding: .endToken)
        let g = tokenizer.tokenize("a cat", padding: .zero)
        XCTAssertEqual(l.count, 77)
        XCTAssertEqual(Array(l.prefix(4)), [49406, 320, 2368, 49407])
        XCTAssertEqual(l.last, 49407)
        XCTAssertEqual(g.last, 0)
        XCTAssertEqual(CLIPTokenizer.endIndex(of: l), 3)
        XCTAssertEqual(CLIPTokenizer.endIndex(of: g), 3)

        let long = tokenizer.tokenize(String(repeating: "lighthouse ", count: 200), padding: .zero)
        XCTAssertEqual(long.count, 77)
        XCTAssertEqual(long.last, CLIPTokenizer.endToken, "a long prompt is cut but keeps its end token")
    }

    // MARK: Prompts longer than 75 tokens

    /// A prompt used to be cut at 75 tokens, silently dropping the back half of
    /// a paragraph. It is now split into windows, each encoded separately.
    func testAShortPromptIsStillOneUnchangedWindow() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        for padding in [CLIPTokenizer.Padding.endToken, .zero] {
            let windows = tokenizer.tokenizeChunks("a cat", padding: padding)
            XCTAssertEqual(windows, [tokenizer.tokenize("a cat", padding: padding)],
                           "a prompt that fits must encode exactly as before")
        }
        XCTAssertEqual(tokenizer.chunkCount(for: ""), 1)
        XCTAssertEqual(tokenizer.chunkCount(for: String(repeating: "lighthouse ", count: 75)), 1)
    }

    func testALongPromptIsReadInFullAcrossWindows() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        let text = String(repeating: "lighthouse ", count: 200)   // 200 tokens, no punctuation
        let windows = tokenizer.tokenizeChunks(text, padding: .zero)
        XCTAssertEqual(windows.count, 3, "75 + 75 + 50")
        for window in windows {
            XCTAssertEqual(window.count, 77)
            XCTAssertEqual(window.first, CLIPTokenizer.startToken)
            XCTAssertTrue(window.contains(CLIPTokenizer.endToken))
        }
        // Nothing lost: the windows' bodies are the whole prompt, in order.
        let bodies = tokenizer.promptChunks(text)
        XCTAssertEqual(bodies.flatMap { $0 }, tokenizer.encode(text))
        XCTAssertEqual(bodies.map(\.count), [75, 75, 50])
    }

    func testAParagraphKeepsEveryTokenWhenItIsSplit() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        let text = "A weathered lighthouse on a cliff at sunset, waves crashing against the rocks below, "
            + "gulls wheeling in a copper sky. Inside the lantern room a keeper pours tea, steam curling "
            + "past the old brass lens, while a storm gathers far out over the water, dark and slow, "
            + "its lightning lighting the clouds from within. Painted in thick oil, warm light, grain. "
            + "In the foreground a small wooden boat rocks beside a mossy jetty, a lantern swinging from "
            + "its mast, and on the shore a dog waits, ears raised, watching the horizon for a sail."
        let ids = tokenizer.encode(text)
        XCTAssertGreaterThan(ids.count, 75, "the fixture must actually be longer than one window")
        let bodies = tokenizer.promptChunks(text)
        XCTAssertGreaterThan(bodies.count, 1)
        XCTAssertEqual(bodies.flatMap { $0 }, ids, "splitting at punctuation must not drop or reorder tokens")
        XCTAssertTrue(bodies.allSatisfy { $0.count <= CLIPTokenizer.chunkLength })
    }

    func testAWindowEndsAfterPunctuationRatherThanMidPhrase() {
        // Ids 1…100, with 99 standing in for a comma at index 70 — inside the
        // last 20 of the first 75.
        var ids = Array(Int32(1)...Int32(100))
        ids[70] = 99
        let chunks = CLIPTokenizer.split(ids, boundaries: [99])
        XCTAssertEqual(chunks[0].count, 71, "the window ends just after the comma")
        XCTAssertEqual(chunks[0].last, 99)
        XCTAssertEqual(chunks.flatMap { $0 }, ids)
    }

    func testAPunctuationMarkTooFarBackIsIgnored() {
        var ids = Array(Int32(1)...Int32(100))
        ids[10] = 99   // far from the window's end: cutting here would waste most of it
        let chunks = CLIPTokenizer.split(ids, boundaries: [99])
        XCTAssertEqual(chunks[0].count, 75)
        XCTAssertEqual(chunks.flatMap { $0 }, ids)
    }

    func testPunctuationNeverStallsTheSplit() {
        // Every id a boundary: each window must still advance.
        let ids = Array(repeating: Int32(5), count: 400)
        let chunks = CLIPTokenizer.split(ids, boundaries: [5])
        XCTAssertEqual(chunks.flatMap { $0 }.count, ids.count)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty })
    }

    func testThereIsACeilingOnHowManyWindowsOnePromptMakes() {
        let ids = Array(repeating: Int32(5), count: 5_000)
        let chunks = CLIPTokenizer.split(ids, boundaries: [])
        XCTAssertEqual(chunks.count, CLIPTokenizer.maximumChunks)
    }

    func testAShortNegativePromptIsPaddedWithEmptyWindowsToMatch() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        let windows = tokenizer.tokenizeChunks("blurry", padding: .endToken, chunks: 3)
        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows[1], tokenizer.tokenize("", padding: .endToken),
                       "the padding windows are the encoding of an empty prompt")
        XCTAssertEqual(windows[2], windows[1])
        XCTAssertEqual(windows[0], tokenizer.tokenize("blurry", padding: .endToken))
    }

    func testTextOutsideASCIIIsNotDropped() throws {
        let tokenizer = try CLIPTokenizer.bundled()
        XCTAssertFalse(tokenizer.encode("東京").isEmpty)
        XCTAssertNotEqual(tokenizer.encode("café"), tokenizer.encode("caf"))
    }

    // MARK: Schedule and samplers

    func testTheNoiseScheduleIsStableDiffusions() {
        let schedule = NoiseSchedule()
        XCTAssertEqual(schedule.sigmas.count, 1000)
        XCTAssertEqual(schedule.sigmaMin, 0.0292, accuracy: 0.0001)
        XCTAssertEqual(schedule.sigmaMax, 14.6146, accuracy: 0.0001)
        for t in [0.0, 1.5, 250, 500.25, 999] {
            XCTAssertEqual(schedule.timestep(forSigma: schedule.sigma(atTimestep: t)), t, accuracy: 0.05)
        }
    }

    func testSamplerSigmasRunFromMaximumToZero() {
        let schedule = NoiseSchedule()
        for sampler in DiffusionSampler.allCases {
            let sigmas = schedule.sigmas(for: sampler, steps: 25)
            XCTAssertEqual(sigmas.count, 26, "\(sampler)")
            XCTAssertEqual(sigmas.first ?? 0, schedule.sigmaMax, accuracy: 0.001)
            XCTAssertEqual(sigmas.last, 0)
            XCTAssertEqual(sigmas, sigmas.sorted(by: >), "\(sampler) must decrease")
        }
        let karras = schedule.karrasSigmas(steps: 25)
        XCTAssertEqual(karras[24], schedule.sigmaMin, accuracy: 0.0001)
    }

    func testStepCoefficients() {
        // Every update is a weighted average: if the latent, the estimate and
        // the previous estimate agree, the step leaves them where they are.
        let schedule = NoiseSchedule()
        for sampler in DiffusionSampler.allCases {
            let sigmas = schedule.sigmas(for: sampler, steps: 10)
            for index in 0..<10 {
                let step = DiffusionStep.update(
                    sampler: sampler, sigma: sigmas[index], nextSigma: sigmas[index + 1],
                    previousSigma: index > 0 ? sigmas[index - 1] : nil
                )
                XCTAssertEqual(step.a + step.b + step.c, 1, accuracy: 1e-9, "\(sampler) step \(index)")
            }
        }
        // The first DPM++ step has no history and equals Euler's; the last
        // lands on the estimate.
        let first = DiffusionStep.update(sampler: .dpmPlusPlus2MKarras, sigma: 10, nextSigma: 5, previousSigma: nil)
        let euler = DiffusionStep.update(sampler: .euler, sigma: 10, nextSigma: 5, previousSigma: nil)
        XCTAssertEqual(first.a, euler.a, accuracy: 1e-12)
        XCTAssertEqual(first.b, euler.b, accuracy: 1e-12)
        XCTAssertEqual(first.c, 0)
        let last = DiffusionStep.update(sampler: .dpmPlusPlus2MKarras, sigma: 0.03, nextSigma: 0, previousSigma: 0.1)
        XCTAssertEqual(last.a, 0)
        XCTAssertEqual(last.b, 1)
        let second = DiffusionStep.update(sampler: .dpmPlusPlus2MKarras, sigma: 5, nextSigma: 2, previousSigma: 10)
        XCTAssertLessThan(second.c, 0, "the second-order step extrapolates away from the older estimate")

        XCTAssertEqual(DiffusionStep.inputScale(sigma: 0), 1)
        let epsilon = DiffusionStep.denoisingCoefficients(sigma: 2, prediction: .epsilon)
        XCTAssertEqual(epsilon.skip, 1)
        XCTAssertEqual(epsilon.out, -2)
        let velocity = DiffusionStep.denoisingCoefficients(sigma: 1, prediction: .velocity)
        XCTAssertEqual(velocity.skip, 0.5, accuracy: 1e-12)
        XCTAssertEqual(velocity.out, -1 / 2.0.squareRoot(), accuracy: 1e-12)
    }

    // MARK: Settings and memory

    private func info(_ family: CheckpointFamily, _ prediction: CheckpointPrediction = .epsilon) -> CheckpointInfo {
        CheckpointInfo(family: family, prediction: prediction, fileName: "m.safetensors", bookmark: nil,
                       fileSize: 1, parameterCount: 1)
    }

    func testEachModelGetsDefaultsForItsArchitecture() {
        let xl = CheckpointGenerationSettings.defaults(for: info(.sdxl))
        XCTAssertEqual([xl.size, xl.steps], [1024, 25])
        XCTAssertEqual(xl.guidance, 6)
        XCTAssertEqual(xl.sampler, .dpmPlusPlus2MKarras)
        let vpred = CheckpointGenerationSettings.defaults(for: info(.sdxl, .velocity))
        XCTAssertEqual(vpred.sampler, .euler)
        XCTAssertLessThan(vpred.guidance, xl.guidance)
        XCTAssertEqual(CheckpointGenerationSettings.defaults(for: info(.sd15)).size, 512)
        XCTAssertEqual(CheckpointGenerationSettings.defaults(for: info(.sd2, .velocity)).size, 768)
        XCTAssertEqual(CheckpointGenerationSettings.defaults(for: info(.sd2, .epsilon)).size, 512)
    }

    func testSettingsArePerModelAndPersist() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "checkpoint-settings-\(UUID().uuidString)"))
        XCTAssertEqual(CheckpointGenerationSettings.load(modelID: "a", info: info(.sdxl), defaults: defaults),
                       CheckpointGenerationSettings.defaults(for: info(.sdxl)))

        var a = CheckpointGenerationSettings.defaults(for: info(.sdxl))
        a.steps = 12
        a.guidance = 4.5
        a.size = 768
        a.sampler = .euler
        a.negativePrompt = "blurry"
        a.eightBitUNet = true
        a.save(modelID: "a", defaults: defaults)

        XCTAssertEqual(CheckpointGenerationSettings.load(modelID: "a", info: info(.sdxl), defaults: defaults), a)
        XCTAssertEqual(CheckpointGenerationSettings.load(modelID: "b", info: info(.sdxl), defaults: defaults).steps, 25,
                       "another model keeps its own settings")
        XCTAssertEqual(a.unetBits(memoryGigabytes: 64), 8, "an explicit 8-bit choice wins over the memory default")
        a.eightBitUNet = nil
        XCTAssertNil(a.unetBits(memoryGigabytes: 64))
        XCTAssertEqual(a.unetBits(memoryGigabytes: 16), 8)

        var broken = a
        broken.steps = 999
        broken.size = 333
        broken.save(modelID: "a", defaults: defaults)
        let clamped = CheckpointGenerationSettings.load(modelID: "a", info: info(.sdxl), defaults: defaults)
        XCTAssertEqual(clamped.steps, 25)
        XCTAssertEqual(clamped.size, 1024)

        CheckpointGenerationSettings.reset(modelID: "a", defaults: defaults)
        XCTAssertEqual(CheckpointGenerationSettings.load(modelID: "a", info: info(.sdxl), defaults: defaults).steps, 25)
    }

    // MARK: Referenced checkpoints

    @MainActor
    func testABookmarkSurvivesARoundTripThroughTheManifest() async throws {
        let name = "Bookmark \(UUID().uuidString.prefix(6))"
        let source = try checkpoint(name + ".safetensors", sdxl())
        let result = try await ModelImporter.importModel(from: source, mode: .reference, checkpointGate: anywhere) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }

        // What's on disk, read back cold — as after a relaunch.
        let manifestURL = result.location.appendingPathComponent(LocalDiffusion.manifestName)
        let manifest = try JSONDecoder().decode(LocalDiffusion.ImportedManifest.self, from: Data(contentsOf: manifestURL))
        let stored = try XCTUnwrap(manifest.checkpoint)
        XCTAssertNotNil(stored.bookmark)
        XCTAssertEqual(stored.originalPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       source.resolvingSymlinksInPath().path)
        let resolved = try XCTUnwrap(CheckpointFiles.resolve(stored, in: result.location))
        XCTAssertEqual(resolved.url.resolvingSymlinksInPath().path, source.resolvingSymlinksInPath().path)
        XCTAssertTrue(resolved.scoped)

        // A bookmark follows a rename on the same volume.
        let renamed = source.deletingLastPathComponent().appendingPathComponent("renamed \(name).safetensors")
        try FileManager.default.moveItem(at: source, to: renamed)
        let followed = try XCTUnwrap(CheckpointFiles.resolve(stored, in: result.location), "a renamed file was lost")
        XCTAssertEqual(followed.url.lastPathComponent, renamed.lastPathComponent)
    }

    @MainActor
    func testAMissingReferencedFileStaysListedAndCanBeLocated() async throws {
        let name = "Locate \(UUID().uuidString.prefix(6))"
        let source = try checkpoint(name + ".safetensors", sdxl())
        let result = try await ModelImporter.importModel(from: source, mode: .reference, checkpointGate: anywhere) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }
        let copy = try Data(contentsOf: source)
        try FileManager.default.removeItem(at: source)

        let diffusion = LocalDiffusion.shared
        let listed = try XCTUnwrap(diffusion.importedModels().first { $0.id == result.location.lastPathComponent },
                                   "a referenced model whose file is gone must still be listed")
        XCTAssertFalse(diffusion.isInstalled(listed))
        XCTAssertFalse(diffusion.selectableModels(unsupportedReason: { _ in nil }).contains { $0.id == listed.id })

        // A different kind of model is refused.
        let other = try checkpoint("other.safetensors", sd(context: 768))
        do {
            try await diffusion.relocate(listed, to: other)
            XCTFail("relocated onto an SD 1.5 model")
        } catch CheckpointGenerationError.differentModel {}

        // The same model, found somewhere else, brings it back.
        let found = root.appendingPathComponent("moved/\(name).safetensors")
        try FileManager.default.createDirectory(at: found.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copy.write(to: found)
        try await diffusion.relocate(listed, to: found)
        let back = try XCTUnwrap(diffusion.importedModels().first { $0.id == listed.id })
        XCTAssertTrue(diffusion.isInstalled(back))
        XCTAssertEqual(diffusion.checkpointFileURL(back)?.resolvingSymlinksInPath().path, found.resolvingSymlinksInPath().path)
    }

    @MainActor
    func testCopiedAndReferencedCheckpointsAreSelectableAndConfigurable() async throws {
        let tag = UUID().uuidString.prefix(6)
        let copied = try checkpoint("Copied \(tag).safetensors", sdxl())
        let referenced = try checkpoint("Referenced \(tag).safetensors", sdxl())
        let one = try await ModelImporter.importModel(from: copied, mode: .copy, checkpointGate: anywhere) { _ in }
        let two = try await ModelImporter.importModel(from: referenced, mode: .reference, checkpointGate: anywhere) { _ in }
        defer {
            try? FileManager.default.removeItem(at: one.location)
            try? FileManager.default.removeItem(at: two.location)
        }
        let diffusion = LocalDiffusion.shared
        let choices = diffusion.selectableModels(unsupportedReason: { _ in nil }).map(\.id)
        XCTAssertTrue(choices.contains(one.location.lastPathComponent), "a copied checkpoint isn't selectable")
        XCTAssertTrue(choices.contains(two.location.lastPathComponent), "a referenced checkpoint isn't selectable")

        // Removing one forgets its settings and, for a reference, leaves the file.
        let model = try XCTUnwrap(diffusion.importedModels().first { $0.id == two.location.lastPathComponent })
        var settings = CheckpointGenerationSettings.load(modelID: model.id, info: try XCTUnwrap(model.checkpoint))
        settings.steps = 40
        settings.save(modelID: model.id)
        await diffusion.remove(model)
        XCTAssertNil(UserDefaults.standard.data(forKey: CheckpointGenerationSettings.key(for: model.id)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: referenced.path), "removing a reference deleted the original")
    }

    /// Phones hold one network at a time and decode in tiles (the whole
    /// decode with the U-Net resident is what ended Ari at "Finishing the
    /// picture…"); Macs tile below 24 GB and keep everything loaded.
    func testMemoryPlan() {
        XCTAssertEqual(CheckpointSupport.memoryPlan(platformIsMac: false, memoryGigabytes: 12),
                       .init(oneNetworkAtATime: true, tiledDecode: true))
        XCTAssertEqual(CheckpointSupport.memoryPlan(platformIsMac: false, memoryGigabytes: 16),
                       .init(oneNetworkAtATime: true, tiledDecode: true))
        XCTAssertEqual(CheckpointSupport.memoryPlan(platformIsMac: true, memoryGigabytes: 16),
                       .init(oneNetworkAtATime: false, tiledDecode: true))
        XCTAssertEqual(CheckpointSupport.memoryPlan(platformIsMac: true, memoryGigabytes: 48),
                       .init(oneNetworkAtATime: false, tiledDecode: false))
    }

    func testMemoryLineReportsFootprint() {
        XCTAssertGreaterThan(CheckpointSupport.footprintBytes(), 0)
        XCTAssertGreaterThanOrEqual(CheckpointSupport.peakFootprintBytes(), CheckpointSupport.footprintBytes() / 2)
        let line = CheckpointSupport.memoryLine("decode", mlxActive: 3 << 20, mlxCache: 0)
        XCTAssertTrue(line.contains("memory at decode: footprint "), line)
        XCTAssertTrue(line.contains("MLX active 3 MB"), line)
    }

    func testMemoryGates() {
        XCTAssertNil(CheckpointSupport.unetBits(memoryGigabytes: 48))
        XCTAssertEqual(CheckpointSupport.unetBits(memoryGigabytes: 16), 8)
        let info = CheckpointInfo(family: .sdxl, prediction: .epsilon, fileName: "x.safetensors", bookmark: nil,
                                  fileSize: 6_938_041_144, parameterCount: 3_468_837_945)
        let full = CheckpointSupport.requiredBytes(info, size: 1024, unetBits: nil)
        let quantized = CheckpointSupport.requiredBytes(info, size: 1024, unetBits: 8)
        XCTAssertGreaterThan(full, 9_000_000_000)
        XCTAssertLessThan(quantized, full - 2_000_000_000)
        XCTAssertLessThan(CheckpointSupport.requiredBytes(info, size: 512, unetBits: nil), full)
        // A 4-bit on-device copy at 768, one network at a time with a tiled
        // decode: its 3.7 GB plus about 1.3 GB (measured peak: weights + 0.5).
        let compact = CheckpointSupport.requiredBytes(info, size: 768, unetBits: 4, compactBytes: 3_700_000_000)
        XCTAssertLessThan(compact, 5_500_000_000)
        XCTAssertGreaterThan(compact, 4_300_000_000)
        XCTAssertLessThan(CheckpointSupport.requiredBytes(info, size: 512, unetBits: 4, compactBytes: 3_700_000_000), compact)

        // The Mac runs originals from 16 GB.
        XCTAssertNil(CheckpointSupport.unsupportedReason(.sdxl, memoryGigabytes: 16, platformIsMac: true, hasRuntime: true))
        XCTAssertNotNil(CheckpointSupport.unsupportedReason(.sdxl, memoryGigabytes: 8, platformIsMac: true, hasRuntime: true))
        // iPhone and iPad: on-device copies from 12 GB.
        XCTAssertNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: 12, platformIsMac: false, hasRuntime: true))
        XCTAssertNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: 11.6, platformIsMac: false, hasRuntime: true),
                     "a 12 GB device reports a little under 12")
        XCTAssertNotNil(CheckpointSupport.unsupportedReason(.sdxl, compact: true, memoryGigabytes: 8, platformIsMac: false, hasRuntime: true))
        // No MLX (Simulator, screenshot build): never.
        XCTAssertNotNil(CheckpointSupport.unsupportedReason(.sdxl, memoryGigabytes: 64, platformIsMac: true, hasRuntime: false))
    }

    // MARK: On-device copies

    func testAnOnDeviceCopyDefaultsToPhoneSizes() {
        var compact = info(.sdxl)
        compact.compactCache = "ari-compact.safetensors"
        compact.compactBits = 4
        let settings = CheckpointGenerationSettings.defaults(for: compact)
        XCTAssertEqual(settings.size, 768)
        XCTAssertEqual(settings.steps, 20)
        XCTAssertEqual(CheckpointGenerationSettings.defaults(for: info(.sdxl)).size, 1024, "the Mac keeps 1024")
    }

    func testTheCompactCacheIsRecognisedFromItsHeader() throws {
        let meta = CompactCacheInfo(family: .sdxl, prediction: .velocity, unetBits: 4)
        XCTAssertEqual(CompactCacheInfo(metadata: meta.metadata), meta)
        let url = root.appendingPathComponent("ari-compact.safetensors")
        try SafetensorsHeader.encode([("unet.conv_in.weight", "F16", [2, 3, 3, 4])], metadata: meta.metadata).write(to: url)
        XCTAssertEqual(CompactCacheInfo.read(fileAt: url), meta)

        var wrong = meta.metadata
        wrong["ari.version"] = "99"
        XCTAssertNil(CompactCacheInfo(metadata: wrong), "a future format isn't misread")
        XCTAssertNil(CompactCacheInfo.read(fileAt: try checkpoint("plain.safetensors", sdxl())), "a checkpoint isn't a cache")

        // Measured 3.5 GB for a 3.47 B-parameter XL checkpoint at 4 bits.
        let estimate = CompactCacheInfo.estimatedBytes(parameterCount: 3_468_837_945, family: .sdxl, bits: 4)
        XCTAssertEqual(Double(estimate), 3.55e9, accuracy: 0.4e9)
    }

    func testAnOnDeviceCopyIsFoundInItsFolder() throws {
        var compact = info(.sdxl)
        compact.compactCache = "ari-compact.safetensors"
        let folder = root.appendingPathComponent("imported-x", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(CheckpointFiles.resolve(compact, in: folder))
        try Data([0]).write(to: folder.appendingPathComponent("ari-compact.safetensors"))
        XCTAssertEqual(CheckpointFiles.resolve(compact, in: folder)?.url.lastPathComponent, "ari-compact.safetensors")
    }

    // MARK: Pictures on another device

    private func device(_ id: String, _ name: String, online: Bool, models: [String]?) -> DeviceInfo {
        var capabilities = DeviceInfo.DeviceCapabilities()
        capabilities.availablePictureModels = models
        return DeviceInfo(id: id, name: name, platform: .macOS,
                          lastHeartbeat: online ? Date() : Date(timeIntervalSinceNow: -3600),
                          capabilities: capabilities)
    }

    func testRemotePictureModelsComeFromOnlineDevicesOnly() throws {
        let model = LocalDiffusionModel(
            id: "imported-ym", displayName: "ym", summary: "", architecture: .stableDiffusionXL,
            repository: nil, resourcePath: "", resources: [], prefersNeuralEngine: false,
            approximateGigabytes: 0, nativeSize: 1024, licence: ""
        )
        let advertised = RemotePictureModel.advertised([model])
        let devices = [
            device("mac", "Studio", online: true, models: advertised),
            device("old", "Old Mac", online: false, models: advertised),
            device("me", "This iPhone", online: true, models: advertised),
        ]
        let remote = RemotePictureModel.available(on: devices, excluding: "me")
        XCTAssertEqual(remote.map(\.deviceName), ["Studio"])
        let chosen = try XCTUnwrap(remote.first)
        XCTAssertEqual(chosen.modelID, "imported-ym")
        XCTAssertEqual(chosen.name, "ym")
        let parsed = try XCTUnwrap(RemotePictureModel.parse(tag: chosen.id))
        XCTAssertEqual(parsed.deviceID, "mac")
        XCTAssertEqual(parsed.modelID, "imported-ym")
        XCTAssertNil(RemotePictureModel.parse(tag: "imported-ym"), "a local model id isn't a remote tag")
    }

    func testAQueuedPromptCarriesThePictureModelAndOldOnesStillDecode() throws {
        var prompt = QueuedPrompt(prompt: "a lighthouse")
        prompt.pictureModelID = "imported-ym"
        let decoded = try JSONDecoder().decode(QueuedPrompt.self, from: JSONEncoder().encode(prompt))
        XCTAssertEqual(decoded.pictureModelID, "imported-ym")

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prompt)) as? [String: Any])
        json.removeValue(forKey: "pictureModelID")
        let old = try JSONDecoder().decode(QueuedPrompt.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.pictureModelID)
    }
}
