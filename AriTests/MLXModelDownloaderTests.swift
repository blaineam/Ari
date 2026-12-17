//
//  MLXModelDownloaderTests.swift
//  AriTests
//
//  How Ari decides a downloaded model is whole, finds it, lists it, deletes it
//  and repairs its chat template, all against real directories in the test
//  host's own Documents folder under throwaway names. Nothing touches MLX
//  (it aborts in the Simulator) or the network.
//

import XCTest
import HuggingFace
@testable import Ari

final class MLXModelDownloaderTests: XCTestCase {

    private var scratch: [URL] = []
    private var downloader: MLXModelDownloader { MLXModelDownloader.shared }
    private let fm = FileManager.default

    override func tearDown() {
        for url in scratch { try? fm.removeItem(at: url) }
        scratch = []
        super.tearDown()
    }

    private func uniqueName(_ stem: String = "cov-model") -> String { "\(stem)-\(UUID().uuidString.prefix(8))" }

    /// A directory somewhere private that the test removes afterwards.
    private func makeDir(_ name: String = "dir") throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("mlxdl-\(UUID().uuidString)").appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        scratch.append(dir.deletingLastPathComponent())
        return dir
    }

    @discardableResult
    private func write(_ text: String, _ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func completeModel(in dir: URL, weights: String = "model.safetensors") throws {
        try write(#"{"model_type": "test"}"#, "config.json", in: dir)
        try write("weights", weights, in: dir)
    }

    // MARK: Complete vs partial

    /// A download once put each file's contents under another file's name. Its
    /// marker said "complete", but config.json was really the weight index.
    func testADirectoryWithMisNamedFilesIsNotCompleteAndShowsAsPartial() throws {
        let dir = try makeDir("mixed")
        try write(#"{"metadata": {"total_size": 5}, "weight_map": {"a": "model.safetensors"}}"#, "config.json", in: dir)
        try write("weights", "model.safetensors", in: dir)
        try write("completed:1:repo", MLXModelDownloader.completeMarkerFilename, in: dir)
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(dir), "no model_type: not a config")
        XCTAssertTrue(MLXModelDownloader.isPartialModelDirectory(dir), "so it can be resumed or deleted")
        try write(#"{"model_type": "gemma4"}"#, "config.json", in: dir)
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(dir))
        XCTAssertFalse(MLXModelDownloader.isPartialModelDirectory(dir))
    }

    func testADirectoryNeedsConfigAndWeightsToBeComplete() throws {
        let dir = try makeDir()
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(dir), "empty")
        try write(#"{"model_type": "test"}"#, "config.json", in: dir)
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(dir), "config alone")
        try write("w", "model.safetensors", in: dir)
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(dir))
    }

    func testGGUFWeightsCount() throws {
        let dir = try makeDir()
        try completeModel(in: dir, weights: "model.gguf")
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(dir))
    }

    func testAnIncompleteMarkerMakesItPartial() throws {
        let dir = try makeDir()
        try completeModel(in: dir)
        try write("", "model-00002.safetensors.abc.incomplete", in: dir)
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(dir))
        XCTAssertTrue(MLXModelDownloader.isPartialModelDirectory(dir))
    }

    func testTheCompletionMarkerWinsOverEveryHeuristic() throws {
        let dir = try makeDir()
        try write(#"{"model_type": "test"}"#, "config.json", in: dir)
        try write("completed:1:repo", MLXModelDownloader.completeMarkerFilename, in: dir)
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(dir), "no weights listed, but the downloader vouched for it")
        XCTAssertFalse(MLXModelDownloader.isPartialModelDirectory(dir))
    }

    func testAShardedModelIsCompleteOnlyWithEveryShard() throws {
        let dir = try makeDir()
        try write(#"{"model_type": "test"}"#, "config.json", in: dir)
        try write(#"{"weight_map": {"a": "m-1.safetensors", "b": "m-2.safetensors", "c": "m-2.safetensors"}}"#,
                  "model.safetensors.index.json", in: dir)
        try write("x", "m-1.safetensors", in: dir)
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(dir), "shard 2 is missing")
        XCTAssertTrue(MLXModelDownloader.isPartialModelDirectory(dir))
        try write("x", "m-2.safetensors", in: dir)
        XCTAssertTrue(MLXModelDownloader.isCompleteModelDirectory(dir))
        XCTAssertFalse(MLXModelDownloader.isPartialModelDirectory(dir))
    }

    func testConfigWithoutWeightsIsPartialButNoConfigIsNeither() throws {
        let bare = try makeDir()
        XCTAssertFalse(MLXModelDownloader.isPartialModelDirectory(bare))
        let configOnly = try makeDir()
        try write(#"{"model_type": "test"}"#, "config.json", in: configOnly)
        XCTAssertTrue(MLXModelDownloader.isPartialModelDirectory(configOnly))
        XCTAssertFalse(MLXModelDownloader.isCompleteModelDirectory(configOnly))
        XCTAssertFalse(MLXModelDownloader.isPartialModelDirectory(configOnly.appendingPathComponent("nope")))
    }

    func testDirectorySizeAddsEveryFile() throws {
        let dir = try makeDir()
        try write(String(repeating: "a", count: 100), "a.bin", in: dir)
        try write(String(repeating: "b", count: 250), "sub/b.bin", in: dir)
        XCTAssertEqual(MLXModelDownloader.directorySize(dir), 350)
        XCTAssertEqual(MLXModelDownloader.directorySize(dir.appendingPathComponent("missing")), 0)
    }

    // MARK: Finding and listing

    /// A symlink in mlx-models/ the way a finished download leaves one.
    private func linkInModels(_ name: String, to target: URL) throws -> URL {
        let link = MLXModelDownloader.modelsDirectory.appendingPathComponent(name)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        scratch.append(link)
        return link
    }

    func testAModelLinkedFromTheModelsFolderResolves() throws {
        let name = uniqueName()
        let target = try makeDir(name)
        try completeModel(in: target)
        XCTAssertNil(MLXModelDownloader.resolveModelDirectory(name))
        _ = try linkInModels(name, to: target)
        let resolved = try XCTUnwrap(MLXModelDownloader.resolveModelDirectory(name))
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, target.resolvingSymlinksInPath().path)
        XCTAssertTrue(downloader.isModelDownloaded(name))
        XCTAssertEqual(downloader.modelPath(for: name).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       target.resolvingSymlinksInPath().path)
    }

    func testAnIncompleteModelDoesNotResolve() throws {
        let name = uniqueName()
        let target = try makeDir(name)
        try write(#"{"model_type": "test"}"#, "config.json", in: target)
        _ = try linkInModels(name, to: target)
        XCTAssertNil(MLXModelDownloader.resolveModelDirectory(name))
        XCTAssertFalse(downloader.isModelDownloaded(name))
        XCTAssertNil(downloader.modelPath(for: name))
    }

    func testAModelInTheHubCacheIsFoundByRepoOrByScanning() throws {
        let org = uniqueName("cov-org")
        let name = uniqueName()
        let dir = MLXModelDownloader.hubCacheDirectory.appendingPathComponent(org).appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        scratch.append(MLXModelDownloader.hubCacheDirectory.appendingPathComponent(org))
        try completeModel(in: dir)
        XCTAssertEqual(MLXModelDownloader.resolveModelDirectory(name)?.path, dir.path)
    }

    func testRegisteredModelsAreFoundAtTheirRepoPath() throws {
        let entry = try XCTUnwrap(MLXModelRegistry.availableModels.first { $0.name == "SmolVLM-500M-Instruct-bf16" })
        let dir = MLXModelDownloader.hubCacheDirectory.appendingPathComponent(entry.repoID)
        // Never disturb a real download.
        try XCTSkipIf(fm.fileExists(atPath: dir.path), "a real copy of this model is installed in the test host")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: dir)
            let org = dir.deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: org.path))?.isEmpty == true { try? fm.removeItem(at: org) }
        }
        try completeModel(in: dir)
        XCTAssertEqual(MLXModelDownloader.resolveModelDirectory(entry.name)?.path, dir.path)
    }

    func testListingShowsCompleteAndPartialModelsAndCollapsesAliases() throws {
        let complete = uniqueName("cov-complete")
        let partial = uniqueName("cov-partial")
        let aliasName = uniqueName("cov-alias")
        let completeDir = try makeDir(complete)
        try completeModel(in: completeDir)
        let partialDir = try makeDir(partial)
        try write(#"{"model_type": "test"}"#, "config.json", in: partialDir)
        _ = try linkInModels(complete, to: completeDir)
        _ = try linkInModels(partial, to: partialDir)
        _ = try linkInModels(aliasName, to: completeDir)   // a second name for the same directory

        let all = downloader.listDownloadedModelsDetailed().filter { [complete, partial, aliasName].contains($0.name) }
        let whole = try XCTUnwrap(all.first { $0.name == complete || $0.name == aliasName })
        let half = try XCTUnwrap(all.first { $0.name == partial })
        XCTAssertFalse(whole.isPartial)
        XCTAssertTrue(half.isPartial)
        XCTAssertTrue(half.size.hasSuffix("• Partial"))
        XCTAssertEqual(all.count, 2, "two links to one directory list once")
        XCTAssertTrue(downloader.listDownloadedModels().contains { $0.name == partial })
    }

    // MARK: Deleting

    func testDeletingRemovesTheLinkAndWhatItPointsAt() throws {
        let name = uniqueName()
        let hubDir = MLXModelDownloader.hubCacheDirectory.appendingPathComponent("cov-del-org").appendingPathComponent(name)
        try fm.createDirectory(at: hubDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: MLXModelDownloader.hubCacheDirectory.appendingPathComponent("cov-del-org")) }
        try completeModel(in: hubDir)
        let link = try linkInModels(name, to: hubDir)
        try downloader.deleteModel(name)
        XCTAssertFalse(fm.fileExists(atPath: hubDir.path))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: link.path), "no dangling link is left to block the next download")
        XCTAssertFalse(fm.fileExists(atPath: hubDir.deletingLastPathComponent().path), "the empty org folder is pruned too")
    }

    func testDeletingFindsAPartialDownloadByScanningTheHubCache() throws {
        let name = uniqueName()
        let org = MLXModelDownloader.hubCacheDirectory.appendingPathComponent("cov-part-org")
        let dir = org.appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: org) }
        try write(#"{"model_type": "test"}"#, "config.json", in: dir)
        try downloader.deleteModel(name)
        XCTAssertFalse(fm.fileExists(atPath: dir.path))
        XCTAssertFalse(fm.fileExists(atPath: org.path))
    }

    func testDeletingAlsoWipesTheContentAddressedBlobs() throws {
        let name = uniqueName()
        let blobRoot = HubCache.default.cacheDirectory.appendingPathComponent("models--cov-owner--\(name)")
        try fm.createDirectory(at: blobRoot.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: blobRoot) }
        try write("blob", "blobs/abc", in: blobRoot)
        try downloader.deleteModel(name)
        XCTAssertFalse(fm.fileExists(atPath: blobRoot.path))
    }

    func testDeletingSomethingThatIsNotThereIsAnError() {
        let name = uniqueName()
        XCTAssertThrowsError(try downloader.deleteModel(name)) { error in
            guard case MLXInferenceError.deleteFailed(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains(name))
        }
    }

    // MARK: Chat template repair

    private func modelDir(type: String?, tokenizerConfig: String?) throws -> URL {
        let dir = try makeDir()
        if let type { try write(#"{"model_type": "\#(type)"}"#, "config.json", in: dir) }
        if let tokenizerConfig { try write(tokenizerConfig, "tokenizer_config.json", in: dir) }
        return dir
    }

    private func template(in dir: URL) throws -> String? {
        let data = try Data(contentsOf: dir.appendingPathComponent("tokenizer_config.json"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["chat_template"] as? String
    }

    func testAMissingChatTemplateIsInjectedByModelFamily() throws {
        let cases: [(type: String, marker: String)] = [
            ("gemma3_text", "<start_of_turn>"),
            ("paligemma", "<start_of_turn>"),
            ("qwen3_5", "<|vision_start|>"),
            ("qwen3_6_moe", "<|vision_start|>"),
            ("qwen3", "<|im_start|>"),
            ("qwen2", "<|im_start|>"),
            ("gpt_oss", "<|channel|>final"),
        ]
        for (type, marker) in cases {
            let dir = try modelDir(type: type, tokenizerConfig: #"{"eos_token": "x"}"#)
            MLXModelDownloader.ensureChatTemplate(at: dir)
            let injected = try XCTUnwrap(try template(in: dir), type)
            XCTAssertTrue(injected.contains(marker), type)
            XCTAssertEqual(injected, injected.trimmingCharacters(in: .whitespacesAndNewlines), type)
        }
        let plain = try modelDir(type: "qwen3", tokenizerConfig: #"{}"#)
        MLXModelDownloader.ensureChatTemplate(at: plain)
        XCTAssertFalse(try XCTUnwrap(template(in: plain)).contains("vision_start"), "plain Qwen has no vision tokens")
    }

    func testAnExistingChatTemplateIsLeftAlone() throws {
        let dir = try modelDir(type: "gemma3", tokenizerConfig: #"{"chat_template": "mine"}"#)
        MLXModelDownloader.ensureChatTemplate(at: dir)
        XCTAssertEqual(try template(in: dir), "mine")
    }

    func testUnknownFamiliesAndMissingFilesAreNoOps() throws {
        let unknown = try modelDir(type: "llama", tokenizerConfig: #"{}"#)
        MLXModelDownloader.ensureChatTemplate(at: unknown)
        XCTAssertNil(try template(in: unknown))
        let noModelConfig = try modelDir(type: nil, tokenizerConfig: #"{}"#)
        MLXModelDownloader.ensureChatTemplate(at: noModelConfig)
        XCTAssertNil(try template(in: noModelConfig))
        let noTokenizer = try modelDir(type: "gemma3", tokenizerConfig: nil)
        MLXModelDownloader.ensureChatTemplate(at: noTokenizer)
        XCTAssertFalse(fm.fileExists(atPath: noTokenizer.appendingPathComponent("tokenizer_config.json").path))
        let badJSON = try modelDir(type: "gemma3", tokenizerConfig: "not json")
        MLXModelDownloader.ensureChatTemplate(at: badJSON)
        XCTAssertEqual(try String(contentsOf: badJSON.appendingPathComponent("tokenizer_config.json"), encoding: .utf8), "not json")
    }

    func testPatchingScansEveryInstalledModel() throws {
        let name = uniqueName()
        let dir = try makeDir(name)
        try write(#"{"model_type": "gemma4"}"#, "config.json", in: dir)
        try write("{}", "tokenizer_config.json", in: dir)
        _ = try linkInModels(name, to: dir)
        MLXModelDownloader.patchExistingModels()
        XCTAssertNotNil(try template(in: dir))
    }

    // MARK: Downloader state

    @MainActor
    func testRetryingAnUnknownModelRecordsWhy() {
        let name = uniqueName()
        downloader.retryDownload(name)
        XCTAssertEqual(downloader.failedDownloads[name], "Cannot retry: original repo ID is no longer known")
        downloader.clearFailedDownload(name)
        XCTAssertNil(downloader.failedDownloads[name])
        XCTAssertNil(downloader.lastRepoID(for: name))
    }

    @MainActor
    func testCancellingClearsProgressAndFailure() {
        let name = uniqueName()
        downloader.activeDownloads[name] = 0.4
        downloader.activeDownloadSpeeds[name] = 1000
        downloader.failedDownloads[name] = "boom"
        downloader.cancelDownload(name)
        XCTAssertNil(downloader.activeDownloads[name])
        XCTAssertNil(downloader.activeDownloadSpeeds[name])
        XCTAssertNil(downloader.failedDownloads[name])
    }

    func testDownloadingAnInstalledModelReturnsItsPathWithoutTheNetwork() async throws {
        let name = uniqueName()
        let target = try makeDir(name)
        try completeModel(in: target)
        let link = try linkInModels(name, to: target)
        let path = try await downloader.downloadModel(repoID: "cov/\(name)", modelName: name)
        XCTAssertEqual(path, link.path)
        XCTAssertNil(downloader.activeDownloads[name])
    }

    func testAnEmptyTokenIsRejectedBeforeAnyRequest() async {
        do {
            _ = try await MLXModelDownloader.validateHuggingFaceToken("  \n")
            XCTFail("expected a throw")
        } catch MLXInferenceError.downloadFailed(let reason) {
            XCTAssertEqual(reason, "Token is empty")
        } catch {
            XCTFail("\(error)")
        }
    }

    func testTheStoredTokenIsTrimmedAndEmptyMeansNone() {
        let key = KeychainManager.huggingFaceTokenKey
        let before = KeychainManager.shared.getString(forKey: key)
        defer {
            if let before { _ = KeychainManager.shared.setString(before, forKey: key) }
            else { _ = KeychainManager.shared.delete(forKey: key) }
        }
        _ = KeychainManager.shared.setString("  hf_abc \n", forKey: key)
        XCTAssertEqual(MLXModelDownloader.huggingFaceToken, "hf_abc")
        _ = KeychainManager.shared.setString("   ", forKey: key)
        XCTAssertNil(MLXModelDownloader.huggingFaceToken)
        _ = KeychainManager.shared.delete(forKey: key)
        XCTAssertNil(MLXModelDownloader.huggingFaceToken)
    }

    // MARK: Registry, errors and the crash sentinel

    func testRecommendedGemmaTracksTheDevicesMemory() {
        XCTAssertEqual(MLXModelRegistry.recommendedGemmaForDevice(limitMB: 100_000).name, "gemma-4-e4b-it-4bit")
        XCTAssertEqual(MLXModelRegistry.recommendedGemmaForDevice(limitMB: 6240).name, "gemma-4-e4b-it-4bit")
        XCTAssertEqual(MLXModelRegistry.recommendedGemmaForDevice(limitMB: 6239).name, "gemma-4-26b-a4b-it-4bit")
        XCTAssertEqual(MLXModelRegistry.recommendedGemmaForDevice(limitMB: 4320).name, "gemma-4-e2b-it-4bit")
        XCTAssertEqual(MLXModelRegistry.recommendedGemmaForDevice(limitMB: 1).name, "gemma-4-e2b-it-4bit", "the smallest is the floor")
        XCTAssertFalse(MLXModelRegistry.recommendedGemmaForThisDevice.repoID.isEmpty)
    }

    func testRegistryIsConsistent() {
        let names = MLXModelRegistry.availableModels.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "no duplicate model names")
        for model in MLXModelRegistry.availableModels {
            // A multi-token-prediction build lives in the same repo name with an "-mtp" suffix.
            XCTAssertTrue(model.repoID.hasSuffix("/" + model.name) || model.repoID.hasSuffix("/" + model.name + "-mtp"), model.name)
        }
        XCTAssertTrue(names.contains(MLXModelRegistry.recommendedLocalModelName))
        XCTAssertEqual(MLXModelRegistry.recommendedLocalModelRepo, "mlx-community/" + MLXModelRegistry.recommendedLocalModelName)
    }

    func testErrorsDescribeThemselves() {
        XCTAssertEqual(MLXInferenceError.modelNotLoaded.errorDescription, "No model is currently loaded")
        XCTAssertEqual(MLXInferenceError.notAVisionModel.errorDescription, "Current model does not support vision/images")
        XCTAssertEqual(MLXInferenceError.invalidImage.errorDescription, "Failed to process image data")
        XCTAssertEqual(MLXInferenceError.missingConfig("/x").errorDescription, "Model directory missing config.json: /x")
        XCTAssertEqual(MLXInferenceError.downloadFailed("a").errorDescription, "Model download failed: a")
        XCTAssertEqual(MLXInferenceError.deleteFailed("b").errorDescription, "Model delete failed: b")
    }

    func testTheCrashSentinelDisablesLocalInferenceAfterATrap() async throws {
        let keys = ["ari.mlx.inferenceInProgress", "ari.mlx.disabledAfterCrash"]
        let saved = SavedDefaults(keys)
        defer { saved.restore() }

        // A clean call leaves no trace.
        let value = try await MLXCrashGuard.guarded { () async throws -> Int in
            XCTAssertTrue(UserDefaults.standard.bool(forKey: keys[0]), "the sentinel is up while MLX runs")
            return 7
        }
        XCTAssertEqual(value, 7)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: keys[0]))
        MLXCrashGuard.checkOnLaunch()
        XCTAssertFalse(MLXCrashGuard.isDisabledAfterCrash)

        // A process that died inside MLX leaves the sentinel up.
        UserDefaults.standard.set(true, forKey: keys[0])
        MLXCrashGuard.checkOnLaunch()
        XCTAssertTrue(MLXCrashGuard.isDisabledAfterCrash)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: keys[0]))

        MLXCrashGuard.userOverrideEnable()
        XCTAssertFalse(MLXCrashGuard.isDisabledAfterCrash)
        MLXCrashGuard.isDisabledAfterCrash = true
        XCTAssertTrue(UserDefaults.standard.bool(forKey: keys[1]))
    }

    func testTheCrashSentinelClearsWhenTheBodyThrows() async {
        let saved = SavedDefaults(["ari.mlx.inferenceInProgress"])
        defer { saved.restore() }
        struct Boom: Error {}
        do {
            try await MLXCrashGuard.guarded { () async throws -> Void in throw Boom() }
            XCTFail("expected a throw")
        } catch {
            XCTAssertFalse(UserDefaults.standard.bool(forKey: "ari.mlx.inferenceInProgress"))
        }
    }

    // MARK: Progress maths

    func testByteWeightedProgressWeighsFilesBySize() {
        let mapper = ByteWeightedProgressMapper(fileSizes: [100, 300])
        func fraction(done: Int64, of total: Int64 = 2) -> Double {
            let p = Progress(totalUnitCount: total)
            p.completedUnitCount = done
            return mapper.mapProgress(p)
        }
        XCTAssertEqual(fraction(done: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(fraction(done: 1), 0.25, accuracy: 1e-9, "the small file is a quarter of the bytes")
        XCTAssertEqual(fraction(done: 2), 1, accuracy: 1e-9)

        let half = Progress(totalUnitCount: 4)
        half.completedUnitCount = 3   // 1.5 of 2 files
        XCTAssertEqual(mapper.mapProgress(half), (100 + 150) / 400.0, accuracy: 1e-9, "half-way through the big file")
    }

    func testByteWeightedProgressFallsBackWhenSizesAreUnknown() {
        let p = Progress(totalUnitCount: 10)
        p.completedUnitCount = 4
        XCTAssertEqual(ByteWeightedProgressMapper(fileSizes: [0, 0]).mapProgress(p), 0.4, accuracy: 1e-9)
        XCTAssertEqual(ByteWeightedProgressMapper(fileSizes: []).mapProgress(p), 0.4, accuracy: 1e-9)
        XCTAssertEqual(ByteWeightedProgressMapper(fileSizes: [-5, 50]).mapProgress(p), 0, accuracy: 1e-9,
                       "a negative size counts as zero bytes, so 80% of file one is still no bytes")
    }

    func testLockedDoubleHoldsItsValue() {
        let box = LockedDouble(value: 1.5)
        XCTAssertEqual(box.value, 1.5)
        box.value = -1
        XCTAssertEqual(box.value, -1)
    }
}
