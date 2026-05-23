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

    public var errorDescription: String? {
        switch self {
        case .missingConfig(let path): return "Model directory missing config.json: \(path)"
        case .modelNotLoaded: return "No model is currently loaded"
        case .notAVisionModel: return "Current model does not support vision/images"
        case .invalidImage: return "Failed to process image data"
        case .downloadFailed(let reason): return "Model download failed: \(reason)"
        }
    }
}

// MARK: - Model Download Manager

/// Handles downloading MLX models from HuggingFace Hub
public class MLXModelDownloader: ObservableObject {
    public static let shared = MLXModelDownloader()

    @Published public var activeDownloads: [String: Double] = [:]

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
    private static func isCompleteModelDirectory(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        // Must have at least one weight file
        if let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            return contents.contains { url in
                url.pathExtension == "safetensors" || url.pathExtension == "gguf"
            }
        }
        return false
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

    /// List all downloaded model directories
    public func listDownloadedModels() -> [(name: String, size: String)] {
        var seen = Set<String>()
        var results: [(name: String, size: String)] = []

        // Scan mlx-models/ (symlinks)
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: Self.modelsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                let resolved = url.resolvingSymlinksInPath()
                guard Self.isCompleteModelDirectory(resolved) else { continue }
                let name = url.lastPathComponent
                seen.insert(name)
                let totalSize = Self.directorySize(resolved)
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file)
                results.append((name: name, size: sizeStr))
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
                        guard Self.isCompleteModelDirectory(modelDir) else { continue }
                        seen.insert(name)
                        let totalSize = Self.directorySize(modelDir)
                        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file)
                        results.append((name: name, size: sizeStr))
                    }
                }
            }
        }

        return results
    }

    /// Delete a downloaded model
    public func deleteModel(_ modelName: String) throws {
        // Remove symlink in mlx-models/ if it exists
        let symlinkDir = Self.modelsDirectory.appendingPathComponent(modelName)
        if FileManager.default.fileExists(atPath: symlinkDir.path) {
            try FileManager.default.removeItem(at: symlinkDir)
        }
        // Remove the actual model from Hub cache
        if let resolved = Self.resolveModelDirectory(modelName) {
            try FileManager.default.removeItem(at: resolved)
        }
    }

    /// Download a model from HuggingFace Hub
    public func downloadModel(repoID: String, modelName: String) async throws -> String {
        let destDir = Self.modelsDirectory.appendingPathComponent(modelName)

        // If already downloaded, return the path
        if FileManager.default.fileExists(atPath: destDir.appendingPathComponent("config.json").path) {
            return destDir.path
        }

        await MainActor.run {
            activeDownloads[modelName] = 0.0
        }

        do {
            // Use Hub library to snapshot-download the repo. This direct
            // HubApi.snapshot() path streams continuous per-byte progress
            // updates which is essential for multi-GB models like gemma-4-26b.
            // We tried the `#hubDownloader()` macro briefly but it only
            // reported progress per-file (Progress.fractionCompleted reset
            // every shard), so multi-shard downloads looked stuck.
            let hub = HubApi()
            let repo = Hub.Repo(id: repoID)
            let localURL = try await hub.snapshot(from: repo, matching: [
                "*.safetensors", "*.json", "tokenizer.*", "*.txt", "*.model"
            ]) { progress in
                Task { @MainActor in
                    self.activeDownloads[modelName] = progress.fractionCompleted
                }
            }

            // Move/link to our models directory if needed
            if localURL.path != destDir.path {
                // The Hub library downloads to its own cache location
                // We'll just track where it put things
                // Create a symlink or copy the config for reference
                if !FileManager.default.fileExists(atPath: destDir.path) {
                    try FileManager.default.createSymbolicLink(at: destDir, withDestinationURL: localURL)
                }
            }

            // Ensure the downloaded model has a chat template (some mlx-community models strip it)
            Self.ensureChatTemplate(at: destDir.resolvingSymlinksInPath())

            _ = await MainActor.run {
                activeDownloads.removeValue(forKey: modelName)
            }

            return destDir.path

        } catch {
            _ = await MainActor.run {
                activeDownloads.removeValue(forKey: modelName)
            }
            throw MLXInferenceError.downloadFailed(error.localizedDescription)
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
        case "qwen3_5", "qwen3_5_moe":
            // Qwen 3.5 VLM ChatML template with vision token support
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
