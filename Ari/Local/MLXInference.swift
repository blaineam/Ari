//
//  MLXInference.swift
//  Ari
//
//  MLX Swift inference engine for local models
//  Replaces llama.cpp with Apple's MLX framework for native Apple Silicon performance
//

import Foundation
import CoreImage
import MLX
import MLXRandom
import MLXLLM
import MLXVLM
import MLXLMCommon
import MLXHuggingFace
// `Hub` (from swift-transformers) is used directly by `downloadModel` below.
// The `#hubDownloader()` macro from MLXHuggingFace looked clean but only
// reported `Progress.fractionCompleted` per-file, which made multi-shard
// downloads (e.g. gemma-4-26b-a4b) look stuck at 0% until the very large
// first shard finished — and seemed to actually stall on big files. Use
// HubApi.snapshot() directly which streams continuous progress and is
// what worked reliably in the previous build.
import Hub
// `Tokenizers` and `HuggingFace` are referenced at macro-expansion time by
// `#huggingFaceTokenizerLoader()` and `#hubDownloader()`. We don't touch them
// directly — Apple's pattern is to consume those types via the macros only.
import Tokenizers
import HuggingFace

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - MLX Model Registry

/// Maps model directory names to MLX model configurations
/// MLX models are stored as directories containing safetensors + config.json
public struct MLXModelRegistry {

    /// Known MLX model configurations from mlx-community on HuggingFace
    /// These are pre-quantized models optimized for Apple Silicon
    public static let availableModels: [(name: String, repoID: String, isVLM: Bool)] = {
        var models: [(name: String, repoID: String, isVLM: Bool)] = [
            // Bundled VLM model (ships with the app, supports text + vision)
            ("gemma-4-e2b-it-4bit", "mlx-community/gemma-4-e2b-it-4bit", true),
            // Text-only models
            ("Qwen3-4B-4bit", "mlx-community/Qwen3-4B-4bit", false),
            ("Qwen3.5-4B-4bit", "mlx-community/Qwen3.5-4B-4bit", true),
            ("DeepSeek-R1-Distill-Qwen-1.5B-4bit", "mlx-community/DeepSeek-R1-Distill-Qwen-1.5B-4bit", false),
            ("gemma-3n-E2B-it-lm-4bit", "mlx-community/gemma-3n-E2B-it-lm-4bit", false),
            ("gemma-3n-E4B-it-lm-4bit", "mlx-community/gemma-3n-E4B-it-lm-4bit", false),
            ("Phi-4-mini-reasoning-4bit", "mlx-community/Phi-4-mini-reasoning-4bit", false),
            ("Qwen3-8B-4bit", "mlx-community/Qwen3-8B-4bit", false),
            ("Qwen3.5-9B-4bit", "mlx-community/Qwen3.5-9B-4bit", true),
            ("Qwen3.6-35B-A3B-4bit", "mlx-community/Qwen3.6-35B-A3B-4bit", false),
            ("Qwen3.6-35B-A3B-8bit", "mlx-community/Qwen3.6-35B-A3B-8bit", false),
            ("Qwen3.6-27B-4bit", "mlx-community/Qwen3.6-27B-4bit", false),
            ("Qwen2.5-7B-Instruct-4bit", "mlx-community/Qwen2.5-7B-Instruct-4bit", false),
            // Vision Language Models (VLM) — Gemma 4 family
            ("gemma-4-e4b-it-4bit", "mlx-community/gemma-4-e4b-it-4bit", true),
            ("gemma-4-26b-a4b-it-4bit", "mlx-community/gemma-4-26b-a4b-it-4bit", true),
            // Other VLMs
            ("Qwen2.5-VL-3B-Instruct-4bit", "mlx-community/Qwen2.5-VL-3B-Instruct-4bit", true),
            ("SmolVLM-500M-Instruct-bf16", "mlx-community/SmolVLM-500M-Instruct-bf16", true),
            // Higher quality variants (need more RAM)
            ("gemma-4-e4b-it-8bit", "mlx-community/gemma-4-e4b-it-8bit", true),
            ("gemma-4-26b-a4b-it-8bit", "mlx-community/gemma-4-26b-a4b-it-8bit", true),
            ("gemma-4-31b-it-4bit", "mlx-community/gemma-4-31b-it-4bit", true),
            ("Qwen3.5-27B-4bit", "mlx-community/Qwen3.5-27B-4bit", true),
            ("Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit", "mlx-community/Qwen3.5-27B-Claude-4.6-Opus-Distilled-MLX-4bit", true),
        ]
        return models
    }()

    /// Default bundled model (ships with the app)
    public static let bundledModelName = "gemma-4-e2b-it-4bit"
    public static let bundledModelRepo = "mlx-community/gemma-4-e2b-it-4bit"
}

// MARK: - MLX Inference Engine

/// Core inference engine wrapping MLX Swift's MLXLLM/MLXVLM libraries
/// Provides streaming text generation with support for both text and vision models
@MainActor
public class MLXInferenceEngine: ObservableObject {

    /// The loaded MLX LLM container (text-only models)
    private var llmModel: ModelContainer?

    /// The loaded MLX VLM container (vision-language models)
    private var vlmModel: ModelContainer?

    /// Whether this engine has a model loaded
    public var isLoaded: Bool { llmModel != nil || vlmModel != nil }

    /// Whether the loaded model supports vision
    public var isVisionModel: Bool { vlmModel != nil }

    /// Path to the loaded model directory
    public private(set) var modelPath: String?

    /// Model configuration loaded from config.json
    public private(set) var modelConfig: ModelConfiguration?

    /// Current generation task (for cancellation)
    private var generationTask: Task<Void, Never>?

    /// Flag to stop generation
    nonisolated(unsafe) private var shouldStop = false

    // MARK: - Model Loading

    /// Load an MLX model from a local directory path
    /// MLX models are directories containing: config.json, tokenizer.json, *.safetensors
    public func loadModel(from path: String, isVLM: Bool = false) async throws {
        // Unload any existing model first
        unloadModel()

        let modelURL = URL(fileURLWithPath: path)

        // Verify the directory contains required files
        let configPath = modelURL.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            throw MLXInferenceError.missingConfig(path)
        }

        print("🔄 [MLX] Loading model from: \(path), isVLM: \(isVLM)")

        // mlx-swift-lm 3.x: loadContainer takes (from: URL, using: TokenizerLoader).
        // We hand it the model directory directly; the macro produces a
        // TokenizerLoader backed by swift-transformers' AutoTokenizer.
        let tokenizerLoader = #huggingFaceTokenizerLoader()
        let configuration = ModelConfiguration(directory: modelURL)

        if isVLM {
            let container = try await VLMModelFactory.shared.loadContainer(from: modelURL, using: tokenizerLoader)
            self.vlmModel = container
            print("✅ [MLX] VLM model loaded successfully")
        } else {
            let container = try await LLMModelFactory.shared.loadContainer(from: modelURL, using: tokenizerLoader)
            self.llmModel = container
            print("✅ [MLX] LLM model loaded successfully")
        }

        self.modelPath = path
        self.modelConfig = configuration
    }

    /// Load an MLX model from a HuggingFace repo ID (downloads if needed)
    public func loadModel(repoID: String, isVLM: Bool = false) async throws {
        unloadModel()

        print("🔄 [MLX] Loading model from repo: \(repoID), isVLM: \(isVLM)")

        let tokenizerLoader = #huggingFaceTokenizerLoader()
        let repoURL = URL(fileURLWithPath: repoID)
        let configuration = ModelConfiguration(directory: repoURL)

        if isVLM {
            let container = try await VLMModelFactory.shared.loadContainer(from: repoURL, using: tokenizerLoader)
            self.vlmModel = container
        } else {
            let container = try await LLMModelFactory.shared.loadContainer(from: repoURL, using: tokenizerLoader)
            self.llmModel = container
        }

        self.modelConfig = configuration
        print("✅ [MLX] Model loaded from repo: \(repoID)")
    }

    /// Unload the current model and free memory
    public func unloadModel() {
        stop()
        llmModel = nil
        vlmModel = nil
        modelPath = nil
        modelConfig = nil
        // Force MLX to release GPU memory
        Memory.clearCache()
        print("🧹 [MLX] Model unloaded, GPU cache cleared")
    }

    // MARK: - Text Generation

    /// Generate a streaming response for a text prompt
    /// Returns an AsyncStream of token strings as they're generated
    public func generate(
        prompt: String,
        systemPrompt: String? = nil,
        history: [(role: String, content: String)] = [],
        temperature: Float = 0.6,
        topP: Float = 0.95,
        maxTokens: Int = 2048,
        repetitionPenalty: Float? = nil
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            self.generationTask = Task {
                self.shouldStop = false

                guard let container = self.llmModel ?? self.vlmModel else {
                    continuation.yield("Error: No model loaded")
                    continuation.finish()
                    return
                }

                do {
                    // Build chat messages
                    var chatMessages: [MLXLMCommon.Chat.Message] = []

                    if let systemPrompt = systemPrompt {
                        chatMessages.append(.system(systemPrompt))
                    }

                    for msg in history {
                        let role = msg.role == "assistant" ? MLXLMCommon.Chat.Message.Role.assistant : .user
                        chatMessages.append(MLXLMCommon.Chat.Message(role: role, content: msg.content))
                    }

                    chatMessages.append(.user(prompt))

                    let generateConfig = GenerateParameters(
                        temperature: temperature,
                        topP: topP,
                        repetitionPenalty: repetitionPenalty
                    )

                    // Prepare and generate inside container.perform. Wrap
                    // the non-Sendable `[Chat.Message]` in a SendableBox so
                    // the @Sendable container.perform closure can capture it
                    // without Swift 6 errors.
                    let chatMessagesBox = LLM.SendableBox(value: chatMessages)
                    let _ = try await container.perform { context in
                        let userInput = UserInput(chat: chatMessagesBox.value)
                        let mlxInput = try await context.processor.prepare(input: userInput)

                        var tokenCount = 0
                        let stream = try MLXLMCommon.generate(
                            input: mlxInput,
                            cache: nil,
                            parameters: generateConfig,
                            context: context
                        )
                        for await generation in stream {
                            if self.shouldStop || Task.isCancelled {
                                break
                            }
                            if let text = generation.chunk, !text.isEmpty {
                                continuation.yield(text)
                            }
                            tokenCount += 1
                            if tokenCount >= maxTokens {
                                break
                            }
                        }
                    }

                } catch {
                    if !Task.isCancelled {
                        continuation.yield("Error: \(error.localizedDescription)")
                    }
                }

                continuation.finish()
            }
        }
    }

    // MARK: - Vision Generation

    /// Generate a streaming response for a text + image prompt (VLM only)
    #if os(iOS)
    public func generateWithVision(
        prompt: String,
        image: UIImage,
        systemPrompt: String? = nil,
        temperature: Float = 0.6,
        topP: Float = 0.95,
        maxTokens: Int = 2048
    ) -> AsyncStream<String> {
        generateWithVisionData(
            prompt: prompt,
            imageData: image.jpegData(compressionQuality: 0.9),
            systemPrompt: systemPrompt,
            temperature: temperature,
            topP: topP,
            maxTokens: maxTokens
        )
    }
    #endif

    #if os(macOS)
    public func generateWithVision(
        prompt: String,
        image: NSImage,
        systemPrompt: String? = nil,
        temperature: Float = 0.6,
        topP: Float = 0.95,
        maxTokens: Int = 2048
    ) -> AsyncStream<String> {
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let jpegData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
            return AsyncStream { $0.yield("Error: Failed to convert image"); $0.finish() }
        }
        return generateWithVisionData(
            prompt: prompt,
            imageData: jpegData,
            systemPrompt: systemPrompt,
            temperature: temperature,
            topP: topP,
            maxTokens: maxTokens
        )
    }
    #endif

    /// Internal vision generation using raw image data
    private func generateWithVisionData(
        prompt: String,
        imageData: Data?,
        systemPrompt: String? = nil,
        temperature: Float = 0.6,
        topP: Float = 0.95,
        maxTokens: Int = 2048
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            self.generationTask = Task {
                self.shouldStop = false

                guard let container = self.vlmModel else {
                    continuation.yield("Error: No vision model loaded. Use a VLM model for image understanding.")
                    continuation.finish()
                    return
                }

                guard let imageData = imageData else {
                    continuation.yield("Error: Invalid image data")
                    continuation.finish()
                    return
                }

                do {
                    // Build chat messages with image for VLM
                    guard let ciImage = CIImage(data: imageData) else {
                        continuation.yield("Error: Could not create image from data")
                        continuation.finish()
                        return
                    }

                    var chatMessages: [MLXLMCommon.Chat.Message] = []

                    if let systemPrompt = systemPrompt {
                        chatMessages.append(.system(systemPrompt))
                    }

                    chatMessages.append(.user(prompt, images: [.ciImage(ciImage)]))

                    let generateConfig = GenerateParameters(
                        temperature: temperature,
                        topP: topP
                    )

                    // Prepare and generate inside container.perform. Wrap
                    // the non-Sendable `[Chat.Message]` in a SendableBox so
                    // the @Sendable container.perform closure can capture it
                    // without Swift 6 errors.
                    let chatMessagesBox = LLM.SendableBox(value: chatMessages)
                    let _ = try await container.perform { context in
                        let userInput = UserInput(chat: chatMessagesBox.value)
                        let mlxInput = try await context.processor.prepare(input: userInput)

                        var tokenCount = 0
                        let stream = try MLXLMCommon.generate(
                            input: mlxInput,
                            cache: nil,
                            parameters: generateConfig,
                            context: context
                        )
                        for await generation in stream {
                            if self.shouldStop || Task.isCancelled {
                                break
                            }
                            if let text = generation.chunk, !text.isEmpty {
                                continuation.yield(text)
                            }
                            tokenCount += 1
                            if tokenCount >= maxTokens {
                                break
                            }
                        }
                    }

                } catch {
                    if !Task.isCancelled {
                        continuation.yield("Error: \(error.localizedDescription)")
                    }
                }

                continuation.finish()
            }
        }
    }

    // MARK: - Control

    /// Stop the current generation
    public func stop() {
        shouldStop = true
        generationTask?.cancel()
        generationTask = nil
    }
}

// MARK: - Errors

public enum MLXInferenceError: LocalizedError {
    case missingConfig(String)
    case modelNotLoaded
    case notAVisionModel
    case invalidImage
    case downloadFailed(String)
    case deleteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingConfig(let path): return "Model directory missing config.json: \(path)"
        case .modelNotLoaded: return "No model is currently loaded"
        case .notAVisionModel: return "Current model does not support vision/images"
        case .invalidImage: return "Failed to process image data"
        case .downloadFailed(let reason): return "Model download failed: \(reason)"
        case .deleteFailed(let reason): return "Model delete failed: \(reason)"
        }
    }
}

// MARK: - Model Download Manager

/// Handles downloading MLX models from HuggingFace Hub
public class MLXModelDownloader: ObservableObject {
    public static let shared = MLXModelDownloader()

    @Published public var activeDownloads: [String: Double] = [:]

    /// Models whose last download attempt failed. Key = model name, value = human-readable reason.
    /// Cleared when the user retries or cancels, or when a fresh download starts.
    @Published public var failedDownloads: [String: String] = [:]

    /// Live download tasks keyed by model name — held so we can cancel them.
    /// Mutated only from MainActor.
    @MainActor private var downloadTasks: [String: Task<String, Error>] = [:]

    /// Remembers the repo ID used for the most recent download attempt per model name.
    /// Lets retryDownload() restart custom-URL downloads without the UI needing to re-pass the URL.
    /// Mutated only from MainActor.
    @MainActor private var lastRepoIDs: [String: String] = [:]

    /// User-supplied Hugging Face access token (for gated models like Gemma).
    /// Read from the iCloud Keychain at download time so updates take effect immediately for new downloads.
    /// Returns nil when no token is configured, in which case `HubApi` falls back to its environment provider.
    public static var huggingFaceToken: String? {
        guard let raw = KeychainManager.shared.getString(forKey: KeychainManager.huggingFaceTokenKey) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Get the local models directory (symlink target for downloads)
    public static var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let modelsDir = docs.appendingPathComponent("mlx-models")
        try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        return modelsDir
    }

    /// Get the Hub library cache directory where models are actually downloaded
    public static var hubCacheDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("huggingface").appendingPathComponent("models")
    }

    /// Check if a model directory has both config.json and weight files (safetensors or GGUF)
    /// and no in-progress `.incomplete` markers left by swift-transformers' Hub.
    private static func isCompleteModelDirectory(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        // Reject dirs with partial-download markers — Hub leaves these mid-download
        // and renames them on completion. A dir with one shard done + others still
        // `.incomplete` would otherwise pass the weight-file check below.
        if contents.contains(where: { $0.pathExtension == "incomplete" }) {
            return false
        }
        return contents.contains { $0.pathExtension == "safetensors" || $0.pathExtension == "gguf" }
    }

    /// True when a directory looks like a partially-downloaded model — config.json present
    /// but either an `.incomplete` marker is still on disk, or no weight files have landed yet.
    /// Used by the management UI so users can see and delete stuck downloads.
    private static func isPartialModelDirectory(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        let hasIncomplete = contents.contains { $0.pathExtension == "incomplete" }
        let hasWeights = contents.contains { $0.pathExtension == "safetensors" || $0.pathExtension == "gguf" }
        return hasIncomplete || !hasWeights
    }

    /// Resolve a model directory, checking mlx-models/ first then the Hub cache
    public static func resolveModelDirectory(_ modelName: String) -> URL? {
        // 1. Check mlx-models/ (may be symlink to Hub cache)
        let mlxDir = modelsDirectory.appendingPathComponent(modelName)
        let mlxResolved = mlxDir.resolvingSymlinksInPath()
        if isCompleteModelDirectory(mlxResolved) {
            return mlxResolved
        }

        // 2. Check Hub cache using the model's repo ID from registry
        if let entry = MLXModelRegistry.availableModels.first(where: { $0.name == modelName }) {
            let hubDir = hubCacheDirectory.appendingPathComponent(entry.repoID)
            if isCompleteModelDirectory(hubDir) {
                return hubDir
            }
        }

        // 3. Fallback: scan Hub cache for matching directory name
        let hubBase = hubCacheDirectory
        if let orgs = try? FileManager.default.contentsOfDirectory(at: hubBase, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for orgDir in orgs {
                let candidate = orgDir.appendingPathComponent(modelName)
                if isCompleteModelDirectory(candidate) {
                    return candidate
                }
            }
        }

        return nil
    }

    /// Check if a model is already downloaded
    public func isModelDownloaded(_ modelName: String) -> Bool {
        return Self.resolveModelDirectory(modelName) != nil
    }

    /// Get the local path for a downloaded model
    public func modelPath(for modelName: String) -> String? {
        return Self.resolveModelDirectory(modelName)?.path
    }

    /// List all downloaded model directories. Partial downloads are included with
    /// " • Partial" in the size string so the UI can show them and let the user
    /// delete + retry. Loaders (resolveModelDirectory / isModelDownloaded) still
    /// reject partials.
    public func listDownloadedModels() -> [(name: String, size: String)] {
        var seen = Set<String>()
        var results: [(name: String, size: String)] = []

        func entry(name: String, dir: URL, partial: Bool) -> (name: String, size: String) {
            let totalSize = Self.directorySize(dir)
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file)
            return (name: name, size: partial ? "\(sizeStr) • Partial" : sizeStr)
        }

        // Scan mlx-models/ (symlinks)
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: Self.modelsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                let resolved = url.resolvingSymlinksInPath()
                let name = url.lastPathComponent
                if Self.isCompleteModelDirectory(resolved) {
                    seen.insert(name)
                    results.append(entry(name: name, dir: resolved, partial: false))
                } else if Self.isPartialModelDirectory(resolved) {
                    seen.insert(name)
                    results.append(entry(name: name, dir: resolved, partial: true))
                }
            }
        }

        // Scan Hub cache for models not already found via symlinks
        let hubBase = Self.hubCacheDirectory
        if let orgs = try? FileManager.default.contentsOfDirectory(at: hubBase, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for orgDir in orgs {
                if let models = try? FileManager.default.contentsOfDirectory(at: orgDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for modelDir in models {
                        let name = modelDir.lastPathComponent
                        guard !seen.contains(name) else { continue }
                        if Self.isCompleteModelDirectory(modelDir) {
                            seen.insert(name)
                            results.append(entry(name: name, dir: modelDir, partial: false))
                        } else if Self.isPartialModelDirectory(modelDir) {
                            seen.insert(name)
                            results.append(entry(name: name, dir: modelDir, partial: true))
                        }
                    }
                }
            }
        }

        return results
    }

    /// Delete a downloaded model — handles symlink in mlx-models/, the registered
    /// Hub cache path, AND falls back to scanning Hub cache org dirs by name so
    /// partial downloads (which resolveModelDirectory rejects) can still be cleaned up.
    public func deleteModel(_ modelName: String) throws {
        let fm = FileManager.default
        var didDelete = false

        // 1. Remove the symlink (or real dir) in mlx-models/
        let symlinkDir = Self.modelsDirectory.appendingPathComponent(modelName)
        if fm.fileExists(atPath: symlinkDir.path) {
            try fm.removeItem(at: symlinkDir)
            didDelete = true
        }

        // 2. Remove the registry-known Hub cache path, if any
        if let entry = MLXModelRegistry.availableModels.first(where: { $0.name == modelName }) {
            let hubDir = Self.hubCacheDirectory.appendingPathComponent(entry.repoID)
            if fm.fileExists(atPath: hubDir.path) {
                try fm.removeItem(at: hubDir)
                didDelete = true
            }
        }

        // 3. Fallback: scan Hub cache org dirs for any folder with this name.
        // Catches custom models and partial downloads (rejected by resolveModelDirectory).
        if let orgs = try? fm.contentsOfDirectory(at: Self.hubCacheDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for orgDir in orgs {
                let candidate = orgDir.appendingPathComponent(modelName)
                if fm.fileExists(atPath: candidate.path) {
                    try fm.removeItem(at: candidate)
                    didDelete = true
                }
            }
        }

        if !didDelete {
            throw MLXInferenceError.deleteFailed("No files found on disk for '\(modelName)'")
        }
    }

    /// Download a model from HuggingFace Hub.
    ///
    /// Concurrent calls for the same `modelName` are deduplicated — the second caller awaits the
    /// in-flight task instead of starting a new one. The launched task is held in `downloadTasks`
    /// so `cancelDownload(_:)` can cooperatively interrupt it (HubApi's URLSession-backed snapshot
    /// honors Task cancellation). On failure, the error is recorded in `failedDownloads` so the
    /// UI can offer a retry.
    public func downloadModel(repoID: String, modelName: String) async throws -> String {
        let destDir = Self.modelsDirectory.appendingPathComponent(modelName)

        // Short-circuit if already fully downloaded
        let resolved = destDir.resolvingSymlinksInPath()
        if Self.isCompleteModelDirectory(resolved) {
            return destDir.path
        }

        // Dedup: if a download is already running for this model, await it
        if let existing = await MainActor.run(body: { downloadTasks[modelName] }) {
            return try await existing.value
        }

        await MainActor.run {
            activeDownloads[modelName] = 0.0
            failedDownloads.removeValue(forKey: modelName)
            lastRepoIDs[modelName] = repoID
        }

        let task = Task<String, Error> { [weak self] in
            guard let self = self else { throw CancellationError() }
            do {
                // Use Hub library to snapshot-download the repo. The direct
                // HubApi.snapshot() path streams continuous per-byte progress
                // *within* a single file, but its parent `Progress` weights every
                // file equally regardless of size — so multi-GB shards in a repo
                // with small JSON sidecars look like a staircase (parks at 50%
                // while the huge safetensors downloads, then snaps).
                //
                // Fix: pre-fetch every file's Content-Length via HEAD requests,
                // sum them, and reweight HubApi's Progress callback by byte size
                // for a smooth byte-accurate 0–100%. Falls back to the raw
                // fractionCompleted if metadata lookup fails (so we never break
                // the download path over a flaky HEAD).
                // Passing the user's stored HF token (if any) lets gated repos download.
                let hub = HubApi(hfToken: Self.huggingFaceToken)
                let repo = Hub.Repo(id: repoID)
                let matching: [String] = [
                    "*.safetensors", "*.json", "tokenizer.*", "*.txt", "*.model"
                ]

                let byteMapper: ByteWeightedProgressMapper?
                do {
                    let metadata = try await hub.getFileMetadata(from: repo, matching: matching)
                    let sizes = metadata.map { $0.size ?? 0 }
                    byteMapper = ByteWeightedProgressMapper(fileSizes: sizes)
                } catch {
                    // Metadata fetch failed (network blip / gated head-only restriction).
                    // Fall through to raw file-count weighting — still works, just steppier.
                    byteMapper = nil
                }

                // Throttle MainActor publishes so we don't flood the runloop —
                // URLSession can fire progress callbacks many times per second,
                // and each Task { @MainActor in ... } is a context switch. We
                // only publish when the byte-weighted fraction has moved by at
                // least 0.1% (one tick at three-decimal precision). The mapper
                // already produces a smooth value; this just rate-limits noise.
                let publishThreshold = 0.001
                let lastPublished = LockedDouble(value: -1.0)
                let localURL = try await hub.snapshot(from: repo, matching: matching) { progress in
                    let fraction = byteMapper?.mapProgress(progress) ?? progress.fractionCompleted
                    let prev = lastPublished.value
                    if prev < 0 || abs(fraction - prev) >= publishThreshold || fraction >= 1.0 {
                        lastPublished.value = fraction
                        Task { @MainActor in
                            self.activeDownloads[modelName] = fraction
                        }
                    }
                }

                try Task.checkCancellation()

                if localURL.path != destDir.path,
                   !FileManager.default.fileExists(atPath: destDir.path) {
                    try FileManager.default.createSymbolicLink(at: destDir, withDestinationURL: localURL)
                }

                Self.ensureChatTemplate(at: destDir.resolvingSymlinksInPath())

                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                }
                return destDir.path

            } catch is CancellationError {
                // Cancellation cleanup: wipe partial files so the slot is clean for a retry
                try? self.deleteModel(modelName)
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                    // Don't record cancellation as a failure — the user asked for it
                    self.failedDownloads.removeValue(forKey: modelName)
                }
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                try? self.deleteModel(modelName)
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                    self.failedDownloads.removeValue(forKey: modelName)
                }
                throw CancellationError()
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                    self.failedDownloads[modelName] = message
                }
                throw MLXInferenceError.downloadFailed(message)
            }
        }

        await MainActor.run { downloadTasks[modelName] = task }
        return try await task.value
    }

    /// Cancel an in-flight download. Cleans up any partial files left in mlx-models/ or the Hub
    /// cache so the next attempt starts from a clean slate. Safe to call when no download is active.
    @MainActor
    public func cancelDownload(_ modelName: String) {
        downloadTasks[modelName]?.cancel()
        downloadTasks.removeValue(forKey: modelName)
        activeDownloads.removeValue(forKey: modelName)
        failedDownloads.removeValue(forKey: modelName)
        // Cleanup partial files off the main thread — directory walks can be slow
        Task.detached { [weak self] in
            try? self?.deleteModel(modelName)
        }
    }

    /// Discard the recorded failure for `modelName` and remove any partial files. Use when the
    /// user dismisses a failed download without retrying.
    @MainActor
    public func clearFailedDownload(_ modelName: String) {
        failedDownloads.removeValue(forKey: modelName)
        activeDownloads.removeValue(forKey: modelName)
        Task.detached { [weak self] in
            try? self?.deleteModel(modelName)
        }
    }

    /// Validate a Hugging Face access token by calling /api/whoami-v2. Returns the username
    /// on success; throws with an HF-side error message on failure (bad token, network, etc).
    /// Used by the settings UI's "Validate" button.
    public static func validateHuggingFaceToken(_ token: String) async throws -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MLXInferenceError.downloadFailed("Token is empty")
        }
        let hub = HubApi(hfToken: trimmed)
        let info = try await hub.whoami()
        // whoami returns a Config with the HF user info. `name` is the canonical field.
        if let name = info.name?.string() { return name }
        return "Authenticated"
    }

    /// Retry a previously-failed download. Uses the repo ID from the last attempt if known,
    /// otherwise looks up the registry. Cleans any partial files first, then restarts.
    @MainActor
    public func retryDownload(_ modelName: String) {
        let repoID = lastRepoIDs[modelName]
            ?? MLXModelRegistry.availableModels.first(where: { $0.name == modelName })?.repoID
        guard let repoID = repoID else {
            failedDownloads[modelName] = "Cannot retry: original repo ID is no longer known"
            return
        }
        failedDownloads.removeValue(forKey: modelName)
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            try? self.deleteModel(modelName)
            _ = try? await self.downloadModel(repoID: repoID, modelName: modelName)
        }
    }

    /// Patch all existing downloaded models that are missing chat templates
    public static func patchExistingModels() {
        let modelsDir = modelsDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: modelsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in contents {
            let resolved = url.resolvingSymlinksInPath()
            ensureChatTemplate(at: resolved)
        }
    }

    // MARK: - Chat Template Injection

    /// Some mlx-community model conversions strip the chat_template from tokenizer_config.json.
    /// This method checks and injects the appropriate template based on model type.
    private static func ensureChatTemplate(at modelDir: URL) {
        let tokenizerConfigURL = modelDir.appendingPathComponent("tokenizer_config.json")
        guard let data = try? Data(contentsOf: tokenizerConfigURL),
              var config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        // Already has a chat template — nothing to do
        if config["chat_template"] != nil { return }

        // Determine model type from config.json
        let modelConfigURL = modelDir.appendingPathComponent("config.json")
        guard let modelData = try? Data(contentsOf: modelConfigURL),
              let modelConfig = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any],
              let modelType = modelConfig["model_type"] as? String else {
            return
        }

        let template: String?
        switch modelType {
        case "qwen3_5", "qwen3_5_moe", "qwen3_6", "qwen3_6_moe":
            // Qwen 3.5 / 3.6 ChatML template with vision token support.
            // Qwen 3.6 reuses the same special tokens and add_generation_prompt
            // semantics — same template covers both family members.
            template = """
            {%- if messages[0]["role"] == "system" %}{{- "<|im_start|>system\\n" + messages[0]["content"] + "<|im_end|>\\n" }}{%- else %}{{- "<|im_start|>system\\nYou are a helpful assistant.<|im_end|>\\n" }}{%- endif %}{%- for message in messages %}{%- if message["role"] == "user" or (message["role"] == "system" and not loop.first) %}{{- "<|im_start|>" + message["role"] + "\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- elif item["type"] == "image" %}{{- "<|vision_start|><|image_pad|><|vision_end|>" }}{%- elif item["type"] == "video" %}{{- "<|vision_start|><|video_pad|><|vision_end|>" }}{%- endif %}{%- endfor %}{%- endif %}{{- "<|im_end|>\\n" }}{%- elif message["role"] == "assistant" %}{{- "<|im_start|>assistant\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- endif %}{%- endfor %}{%- endif %}{{- "<|im_end|>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<|im_start|>assistant\\n" }}{%- endif %}
            """
        case "qwen3", "qwen2", "qwen2_5":
            // Standard ChatML template
            template = """
            {%- if messages[0]["role"] == "system" %}{{- "<|im_start|>system\\n" + messages[0]["content"] + "<|im_end|>\\n" }}{%- else %}{{- "<|im_start|>system\\nYou are a helpful assistant.<|im_end|>\\n" }}{%- endif %}{%- for message in messages %}{%- if message["role"] != "system" or not loop.first %}{{- "<|im_start|>" + message["role"] + "\\n" + message["content"] + "<|im_end|>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<|im_start|>assistant\\n" }}{%- endif %}
            """
        case "gemma3", "gemma3n":
            // Gemma chat template (used by Gemma 3, 3n, and 4)
            template = """
            {{- bos_token }}{%- for message in messages %}{%- if message["role"] == "system" %}{{- "<start_of_turn>system\\n" + message["content"] + "<end_of_turn>\\n" }}{%- elif message["role"] == "user" %}{{- "<start_of_turn>user\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- elif item["type"] == "image" %}{{- "<start_of_image>" }}{%- endif %}{%- endfor %}{%- endif %}{{- "<end_of_turn>\\n" }}{%- elif message["role"] == "assistant" %}{{- "<start_of_turn>model\\n" + message["content"] + "<end_of_turn>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<start_of_turn>model\\n" }}{%- endif %}
            """
        default:
            template = nil
        }

        guard let chatTemplate = template?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }

        config["chat_template"] = chatTemplate
        if let updatedData = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) {
            try? updatedData.write(to: tokenizerConfigURL)
            print("✅ [MLX] Injected chat_template for model type '\(modelType)' into \(tokenizerConfigURL.lastPathComponent)")
        }
    }

    // MARK: - Helpers

    private static func directorySize(_ url: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var totalSize: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                  let fileSize = resourceValues.fileSize else { continue }
            totalSize += UInt64(fileSize)
        }
        return totalSize
    }
}

// MARK: - Byte-weighted progress mapping
//
// swift-transformers' `HubApi.snapshot(...)` reports a Progress whose
// totalUnitCount is the *number of files* in the repo, with each file's
// pendingUnitCount = 1. For multi-shard models where one file is multiple
// GB and the others are KB, the bar parks during the giant shard then
// snaps to the next file boundary. This mapper translates that signal
// into a byte-accurate 0–1 fraction by exploiting the structure of the
// parent's fractionCompleted:
//
//   fractionCompleted = (sum of (childCompleted / 100) * 1 for each file)
//                       / totalFiles
//
// So `fractionCompleted * totalFiles` recovers a continuous "files-with-
// fractional-current-file" measure: floor of that = files fully complete,
// remainder = how far into the current file we are. From there we can
// substitute byte weights instead of file-equal weights.
//
// Assumption: snapshot() iterates files in the same order that
// getFileMetadata() returns them. As of swift-transformers 1.3.3 both
// honor the API's deterministic file listing, so the orderings align.
/// Tiny lock around a Double for throttled progress publishes. The download
/// callback can fire on arbitrary threads; we use this to track the last
/// published fraction without crossing the actor boundary on every tick.
final class LockedDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Double
    init(value: Double) { self._value = value }
    var value: Double {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

final class ByteWeightedProgressMapper: @unchecked Sendable {
    private let fileSizes: [Int]
    private let totalBytes: Int

    init(fileSizes: [Int]) {
        // Any unknown sizes degrade us back to file-count weighting for
        // those slots; clamp to 0 so totals stay sane.
        self.fileSizes = fileSizes.map { max($0, 0) }
        self.totalBytes = self.fileSizes.reduce(0, +)
    }

    /// Map a file-count-weighted parent Progress to a byte-weighted fraction.
    /// Returns 0...1.
    func mapProgress(_ progress: Progress) -> Double {
        guard totalBytes > 0, !fileSizes.isEmpty else {
            return min(max(progress.fractionCompleted, 0), 1)
        }
        let totalFiles = Double(fileSizes.count)
        let filesWeighted = min(max(progress.fractionCompleted, 0), 1) * totalFiles
        let completedFileCount = Int(filesWeighted)        // integer part = files fully done
        let currentFileFraction = filesWeighted - Double(completedFileCount)

        var bytesDownloaded = 0
        let safeCompleted = min(completedFileCount, fileSizes.count)
        for i in 0..<safeCompleted { bytesDownloaded += fileSizes[i] }
        if safeCompleted < fileSizes.count {
            bytesDownloaded += Int(currentFileFraction * Double(fileSizes[safeCompleted]))
        }
        return min(max(Double(bytesDownloaded) / Double(totalBytes), 0), 1)
    }
}
