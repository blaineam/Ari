//
//  MLXInference.swift
//  Ari
//
//  MLX Swift inference engine for local models
//  Replaces llama.cpp with Apple's MLX framework for native Apple Silicon performance
//

import Foundation
import CoreImage
#if !SCREENSHOT_BUILD
import MLX
import MLXRandom
import MLXLLM
import MLXVLM
import MLXLMCommon
import MLXHuggingFace
#endif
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
    /// A model folder name: not empty, not absolute or `~`, no `.`/`..`/empty component,
    /// no NUL or backslash. May contain a single `/` (org/name style).
    public static func isSafeModelName(_ name: String) -> Bool {
        if name.isEmpty || name.count > 200 || name.hasPrefix("/") || name.hasPrefix("~")
            || name.contains("\0") || name.contains("\\") { return false }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// `owner/name` with only letters, digits, `.`, `_` and `-` (and neither part `.`/`..`).
    public static func isSafeRepoID(_ id: String) -> Bool {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.unicodeScalars.allSatisfy { ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)))) || $0 == "." || $0 == "_" || $0 == "-" }
        }
    }

    /// A file name from a repo listing: relative, no `..`, and its destination stays inside `root`.
    public static func isSafeRepoFilePath(_ filename: String, under root: URL) -> Bool {
        guard !filename.isEmpty, !filename.hasPrefix("/"), !filename.contains("\0"), !filename.contains("\\"),
              !filename.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0 == "." || $0.isEmpty })
        else { return false }
        let dest = root.appendingPathComponent(filename).standardizedFileURL.path
        let base = root.standardizedFileURL.path
        return dest.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }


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
            // OpenAI gpt-oss 20B — MXFP4 quantizations from mlx-community.
            // Text-only; uses the OpenAI Harmony channel-based chat protocol.
            ("gpt-oss-20b-MXFP4-Q4", "mlx-community/gpt-oss-20b-MXFP4-Q4", false),
            ("gpt-oss-20b-MXFP4-Q8", "mlx-community/gpt-oss-20b-MXFP4-Q8", false),
            // Qwen4 35B-A3B — text-only through the native Swift port. The 12.8 GB n-gram
            // table stays memory-mapped on disk (SSD offload), so ~22 GB is resident.
            ("Qwen4-35B-A3B-oQ4e", "mlx-community/Qwen4-35B-A3B-oQ4e-mtp", false),
            // Uncensored Qwen4 (OpenUncensored refusal-removal LoRA fused, 6-bit). 45 GB download,
            // ~30 GB resident with the n-gram table read from disk.
            ("Qwen4-35B-A3B-Uncensored-oQ6e", "vanch007/Qwen4-35B-A3B-Uncensored-oQ6e-mtp", false),
        ]
        return models
    }()

    /// The recommended on-device model. It is NO LONGER bundled with the app —
    /// it is offered for download on first launch (see GemmaOnboardingView) so
    /// installs stay light and each device gets a model that fits its hardware.
    /// This name is the nominal default for the local-model selection.
    public static let recommendedLocalModelName = "gemma-4-e2b-it-4bit"
    public static let recommendedLocalModelRepo = "mlx-community/gemma-4-e2b-it-4bit"

    /// Gemma 4 vision models the first-launch download can offer, ordered by
    /// preference (best general quality first). `estimatedMB` ≈ on-disk weight
    /// size, which is also roughly the GPU memory needed at load.
    public static let gemmaVisionTiers: [(name: String, repoID: String, estimatedMB: Int)] = [
        ("gemma-4-e4b-it-4bit",     "mlx-community/gemma-4-e4b-it-4bit",     5200),
        ("gemma-4-26b-a4b-it-4bit", "mlx-community/gemma-4-26b-a4b-it-4bit", 5000),
        ("gemma-4-e2b-it-4bit",     "mlx-community/gemma-4-e2b-it-4bit",     3600),
    ]

    /// Pick the best Gemma 4 vision model that fits a device with the given
    /// safe memory limit (MB). Applies the same 20% load overhead the model
    /// list uses, and always falls back to the smallest (e2b) tier so every
    /// device gets a valid recommendation.
    public static func recommendedGemmaForDevice(limitMB: Int) -> (name: String, repoID: String, estimatedMB: Int) {
        for tier in gemmaVisionTiers where Int(Double(tier.estimatedMB) * 1.2) <= limitMB {
            return tier
        }
        return gemmaVisionTiers.last!  // e2b baseline — smallest, fits anything modern
    }

    /// The best Gemma 4 vision model for the current device's memory.
    public static var recommendedGemmaForThisDevice: (name: String, repoID: String, estimatedMB: Int) {
        recommendedGemmaForDevice(limitMB: LLM.deviceModelSizeLimitMB)
    }
}

// MARK: - MLX Crash Sentinel
//
// MLX runs the actual numerics in C++. When something goes wrong inside
// the backend (NaN logits, vocab mismatch, tensor shape mismatch, etc.)
// the failure path calls `_assertionFailure` → SIGTRAP, which Swift CANNOT
// catch with do/try/catch. The app simply dies.
//
// Workaround: write a sentinel to UserDefaults BEFORE crossing the C++
// boundary, clear it on successful return. On next launch, if the
// sentinel is still set, we know the previous run trapped inside MLX —
// disable local inference until the user explicitly re-enables it.
enum MLXCrashGuard {
    private static let inProgressKey = "ari.mlx.inferenceInProgress"
    private static let disabledKey = "ari.mlx.disabledAfterCrash"

    /// True if the previous launch trapped inside MLX. Cleared once the
    /// user re-enables inference via MLXCrashGuard.userOverrideEnable().
    static var isDisabledAfterCrash: Bool {
        get { UserDefaults.standard.bool(forKey: disabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: disabledKey) }
    }

    /// Wrap a call that crosses into MLX C++. If the call traps, the
    /// sentinel survives in UserDefaults; next launch picks it up.
    static func guarded<T>(_ body: () async throws -> T) async rethrows -> T {
        UserDefaults.standard.set(true, forKey: inProgressKey)
        UserDefaults.standard.synchronize()
        defer {
            UserDefaults.standard.set(false, forKey: inProgressKey)
        }
        return try await body()
    }

    /// Called once at app startup. If the in-progress flag survived the
    /// last process exit, the previous run trapped inside MLX — flip the
    /// "disabled after crash" sticky flag.
    static func checkOnLaunch() {
        if UserDefaults.standard.bool(forKey: inProgressKey) {
            UserDefaults.standard.set(true, forKey: disabledKey)
            UserDefaults.standard.set(false, forKey: inProgressKey)
            print("⚠️ MLXCrashGuard: previous run trapped inside MLX — local inference disabled until user override")
        }
    }

    /// User clicked "Re-enable local inference" — clear the sticky flag.
    static func userOverrideEnable() {
        UserDefaults.standard.set(false, forKey: disabledKey)
    }
}

// MARK: - MLX Inference Engine

// The full MLX-backed inference engine is excluded from the no-MLX
// `AriScreenshots` target. Nothing outside this file references it, and the
// screenshot build never performs local inference.
#if !SCREENSHOT_BUILD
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

    /// Picks the tokenizer loader for a model directory. Qwen4 ships a tiktoken vocabulary and
    /// Python tokenizer code (needs `trust_remote_code`), so it gets the native Swift tokenizer;
    /// everything else goes through swift-transformers.
    private static func tokenizerLoader(for directory: URL) -> any TokenizerLoader {
        if Qwen4TokenizerLoader.handles(directory: directory) {
            return Qwen4TokenizerLoader()
        }
#if !SCREENSHOT_BUILD
        return #huggingFaceTokenizerLoader()
#else
        return AriScreenshotTokenizerLoader()
#endif
    }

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
        let tokenizerLoader = Self.tokenizerLoader(for: modelURL)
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

        let repoURL = URL(fileURLWithPath: repoID)
        let tokenizerLoader = Self.tokenizerLoader(for: repoURL)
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

                // Refuse to call into MLX if the previous run trapped
                // inside the C++ backend — that's the only way to keep the
                // app from re-trapping on every send. User clears the flag
                // via Settings → Local model → Re-enable local inference.
                if MLXCrashGuard.isDisabledAfterCrash {
                    continuation.yield("Local inference is disabled because the previous run crashed inside MLX. Open Settings → Local model and tap Re-enable local inference, or switch to a cloud model.")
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
                    // without Swift 6 errors. Outer MLXCrashGuard.guarded
                    // sets a UserDefaults sentinel so if MLX traps the next
                    // launch knows to skip local inference automatically.
                    let chatMessagesBox = LLM.SendableBox(value: chatMessages)
                    try await MLXCrashGuard.guarded {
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

                if MLXCrashGuard.isDisabledAfterCrash {
                    continuation.yield("Local inference is disabled because the previous run crashed inside MLX. Open Settings → Local model and tap Re-enable local inference, or switch to a cloud model.")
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
                    // without Swift 6 errors. MLXCrashGuard sets a sentinel
                    // so a trap inside the C++ backend doesn't poison every
                    // subsequent launch — see definition near top of file.
                    let chatMessagesBox = LLM.SendableBox(value: chatMessages)
                    try await MLXCrashGuard.guarded {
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
#endif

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
/// Posted on the main queue when a downloadModel call succeeds. The
/// notification's `object` is the model name (String). Consumers (e.g.
/// the chat header indicator) refresh their on-disk state on this.
public extension Notification.Name {
    static let mlxModelDownloadFinished = Notification.Name("Ari.MLXModelDownloadFinished")
}

public class MLXModelDownloader: ObservableObject {
    public static let shared = MLXModelDownloader()

    /// Fire-and-forget download that's GUARANTEED to outlive whatever view
    /// kicked it off. The actual work runs in a `Task.detached` rooted at
    /// the process — dismissing the Model Management sheet (or any other
    /// caller) doesn't tear it down. Progress stays visible via the
    /// shared instance's @Published `activeDownloads` / `activeDownloadSpeeds`,
    /// which any observer (chat header pill, etc.) can subscribe to.
    public static func startDownload(repoID: String, modelName: String) {
        guard MLXModelRegistry.isSafeModelName(modelName), MLXModelRegistry.isSafeRepoID(repoID) else {
            print("⚠️ [MLX] Refused download with an unsafe model name or repo id: \(modelName) / \(repoID)")
            return
        }
        Task.detached {
            do {
                _ = try await MLXModelDownloader.shared.downloadModel(
                    repoID: repoID,
                    modelName: modelName
                )
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .mlxModelDownloadFinished,
                        object: modelName
                    )
                    TemplateAutoAssignment.assignTemplateIfNeeded(forModel: modelName)
                }
            } catch is CancellationError {
                // User cancelled via the × button — already cleaned up
            } catch {
                print("❌ Model download failed for \(modelName): \(error)")
            }
        }
    }

    @Published public var activeDownloads: [String: Double] = [:]

    /// Per-model download speed in bytes/second. Set by the progress callback
    /// from HubApi's `.throughputKey` user-info entry. Surfaced in the UI so
    /// users see motion even while a single 5GB safetensors file creeps from
    /// 0% to 1% over 30 seconds. Cleared on completion / cancel.
    @Published public var activeDownloadSpeeds: [String: Double] = [:]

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

    /// Public accessor for the most recent repoID associated with a model
    /// name. Used by the Resume button to re-trigger a partial download.
    @MainActor public func lastRepoID(for modelName: String) -> String? {
        lastRepoIDs[modelName]
    }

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

    /// File sizes by name from the Hub's repo listing. Empty when it cannot be read.
    static func remoteFileSizes(repoID: String, token: String?) async -> [String: Int64] {
        guard var components = URLComponents(string: "https://huggingface.co/api/models/\(repoID)") else { return [:] }
        components.queryItems = [URLQueryItem(name: "blobs", value: "true")]
        guard let url = components.url else { return [:] }
        var request = URLRequest(url: url, timeoutInterval: 30)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let siblings = object["siblings"] as? [[String: Any]] else { return [:] }
        var sizes: [String: Int64] = [:]
        for file in siblings {
            guard let name = file["rfilename"] as? String else { continue }
            if let size = (file["size"] as? NSNumber)?.int64Value {
                sizes[name] = size
            } else if let lfs = file["lfs"] as? [String: Any], let size = (lfs["size"] as? NSNumber)?.int64Value {
                sizes[name] = size
            }
        }
        return sizes
    }

    /// A model's config.json always names its `model_type`. One that does not is
    /// some other file under that name (an earlier download put files under the
    /// wrong names), so the directory cannot load whatever its marker says.
    static func hasReadableConfig(_ dir: URL) -> Bool {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["model_type"] != nil
    }

    /// Name of the success marker file the downloader writes when ALL files
    /// for a repo have landed. Absence of this file = partial download, even
    /// if other heuristics (config.json + some safetensors) would suggest
    /// otherwise. Critical for our custom URLSession downloader which writes
    /// atomically per file — interrupted multi-shard downloads leave the
    /// dir with config.json + some-but-not-all shards and no .incomplete
    /// markers (the old heuristic would mark them as complete).
    static let completeMarkerFilename = ".ari-download-complete"

    /// Check if a model directory has both config.json and weight files (safetensors or GGUF)
    /// and no in-progress `.incomplete` markers left by swift-transformers' Hub.
    /// PREFERS the explicit `.ari-download-complete` marker file when present —
    /// our downloader writes it only after every file has successfully landed.
    static func isCompleteModelDirectory(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path),
              hasReadableConfig(dir) else {
            return false
        }
        // Fast path: explicit marker from a successful run.
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(completeMarkerFilename).path) {
            return true
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        // Reject dirs with partial-download markers — swift-transformers Hub
        // leaves these mid-download and renames them on completion.
        if contents.contains(where: { $0.pathExtension == "incomplete" }) {
            return false
        }
        // Multi-shard verification: model.safetensors.index.json names every
        // shard via its weight_map; if any are missing the model is partial.
        let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
        if let data = try? Data(contentsOf: indexURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let weightMap = json["weight_map"] as? [String: String] {
            let shardNames = Set(weightMap.values)
            for shard in shardNames {
                if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(shard).path) {
                    return false
                }
            }
            return true
        }
        // No shard index → single-file model. config.json + a weight file is enough.
        return contents.contains { $0.pathExtension == "safetensors" || $0.pathExtension == "gguf" }
    }

    /// True when a directory looks like a partially-downloaded model — config.json present
    /// but either an `.incomplete` marker is still on disk, or no weight files have landed yet,
    /// or the shard manifest references files that are missing.
    /// Used by the management UI so users can see and delete (or resume) stuck downloads.
    static func isPartialModelDirectory(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        // A config that is not one means mis-named files: show it as partial so it can
        // be resumed (the wrong files are fetched again) or deleted.
        if !hasReadableConfig(dir) { return true }
        // Explicit success marker takes precedence — already complete.
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(completeMarkerFilename).path) {
            return false
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return false
        }
        let hasIncomplete = contents.contains { $0.pathExtension == "incomplete" }
        let hasWeights = contents.contains { $0.pathExtension == "safetensors" || $0.pathExtension == "gguf" }
        if hasIncomplete || !hasWeights { return true }
        // Multi-shard model with a missing shard.
        let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
        if let data = try? Data(contentsOf: indexURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let weightMap = json["weight_map"] as? [String: String] {
            let shardNames = Set(weightMap.values)
            for shard in shardNames {
                if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(shard).path) {
                    return true
                }
            }
        }
        return false
    }

    /// Resolve a model directory, checking mlx-models/ first then the Hub cache
    public static func resolveModelDirectory(_ modelName: String) -> URL? {
        // The name can come from a Shortcut, the local API (`Local::<name>`) or a
        // stored selection: it names a folder under the models/Hub directories and
        // never climbs out of them (`../../some/dir` would load weights from anywhere).
        if modelName.isEmpty || modelName.hasPrefix("/") || modelName.hasPrefix("~")
            || modelName.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            return nil
        }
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
        listDownloadedModelsDetailed().map { ($0.name, $0.size) }
    }

    /// Same data as listDownloadedModels but exposes the partial flag so the
    /// UI can badge interrupted downloads + offer Resume.
    public func listDownloadedModelsDetailed() -> [(name: String, size: String, isPartial: Bool)] {
        // Dedup by the RESOLVED physical directory, not by display name. An
        // mlx-models/ symlink and the Hub-cache directory it points at are the
        // same model on disk; if the symlink name differs from the Hub repo's
        // last path component (custom downloads, renamed entries) a name-keyed
        // Set lets both through and the model shows up twice. Keying on the
        // canonical resolved path collapses every alias to a single entry.
        var seenNames = Set<String>()
        var seenPaths = Set<String>()
        var results: [(name: String, size: String, isPartial: Bool)] = []

        func canonicalPath(_ url: URL) -> String {
            url.resolvingSymlinksInPath().standardizedFileURL.path
        }

        func entry(name: String, dir: URL, partial: Bool) -> (name: String, size: String, isPartial: Bool) {
            let totalSize = Self.directorySize(dir)
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file)
            return (name: name, size: partial ? "\(sizeStr) • Partial" : sizeStr, isPartial: partial)
        }

        // Returns true and records the entry if this directory hasn't been
        // emitted yet (by canonical path OR display name); false to skip.
        func add(name: String, dir: URL, partial: Bool) -> Bool {
            let path = canonicalPath(dir)
            guard !seenPaths.contains(path), !seenNames.contains(name) else { return false }
            seenPaths.insert(path)
            seenNames.insert(name)
            results.append(entry(name: name, dir: dir, partial: partial))
            return true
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
                    _ = add(name: name, dir: resolved, partial: false)
                } else if Self.isPartialModelDirectory(resolved) {
                    _ = add(name: name, dir: resolved, partial: true)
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
                        if Self.isCompleteModelDirectory(modelDir) {
                            _ = add(name: name, dir: modelDir, partial: false)
                        } else if Self.isPartialModelDirectory(modelDir) {
                            _ = add(name: name, dir: modelDir, partial: true)
                        }
                    }
                }
            }
        }

        return results
    }

    /// Names of the fully downloaded models on disk (no partials), de-duplicated by resolved directory the
    /// same way `listDownloadedModelsDetailed` does, without measuring sizes. Used by the free-tier model cap.
    public func completeModelNames() -> [String] {
        var seenPaths = Set<String>()
        var seenNames = Set<String>()
        var names: [String] = []
        func consider(name: String, dir: URL) {
            guard Self.isCompleteModelDirectory(dir) else { return }
            let path = dir.resolvingSymlinksInPath().standardizedFileURL.path
            guard !seenPaths.contains(path), !seenNames.contains(name) else { return }
            seenPaths.insert(path)
            seenNames.insert(name)
            names.append(name)
        }
        let fm = FileManager.default
        if let contents = try? fm.contentsOfDirectory(at: Self.modelsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in contents { consider(name: url.lastPathComponent, dir: url.resolvingSymlinksInPath()) }
        }
        if let orgs = try? fm.contentsOfDirectory(at: Self.hubCacheDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for org in orgs {
                guard let models = try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                for dir in models { consider(name: dir.lastPathComponent, dir: dir) }
            }
        }
        return names
    }

    /// Delete a downloaded model — handles symlink in mlx-models/, the registered
    /// Hub cache path, AND falls back to scanning Hub cache org dirs by name so
    /// partial downloads (which resolveModelDirectory rejects) can still be cleaned up.
    public func deleteModel(_ modelName: String) throws {
        // The name is free text for custom downloads: `..` or `../huggingface` would delete
        // ~/Documents or the whole Hub cache (this runs on cancel, retry and clear too).
        guard MLXModelRegistry.isSafeModelName(modelName) else {
            throw NSError(domain: "MLXModelDownloader", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Unsafe model name."])
        }
        let fm = FileManager.default
        var didDelete = false
        var pathsToPrune: Set<String> = []

        // 1. mlx-models/<name> may be a SYMLINK pointing into the Hub cache.
        // Resolve it FIRST so we can wipe the real target on disk too.
        let symlinkDir = Self.modelsDirectory.appendingPathComponent(modelName)
        if let link = try? fm.destinationOfSymbolicLink(atPath: symlinkDir.path) {
            // Symlink stores a relative path; normalize against the parent.
            let target: URL = {
                let candidate = URL(fileURLWithPath: link)
                if candidate.path.hasPrefix("/") { return candidate }
                return symlinkDir.deletingLastPathComponent()
                    .appendingPathComponent(link)
                    .standardized
            }()
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target)
                pathsToPrune.insert(target.deletingLastPathComponent().path)
                didDelete = true
            }
        }

        // `fileExists` follows symlinks, so a link whose target was just removed
        // above reads as absent and would be left dangling — and a dangling
        // link makes the next download's createSymbolicLink fail with "file
        // exists". Ask for the link itself.
        if fm.fileExists(atPath: symlinkDir.path)
            || (try? fm.destinationOfSymbolicLink(atPath: symlinkDir.path)) != nil {
            try fm.removeItem(at: symlinkDir)
            didDelete = true
        }

        // 2. Remove the registry-known Hub cache path, if any
        if let entry = MLXModelRegistry.availableModels.first(where: { $0.name == modelName }) {
            let hubDir = Self.hubCacheDirectory.appendingPathComponent(entry.repoID)
            if fm.fileExists(atPath: hubDir.path) {
                try fm.removeItem(at: hubDir)
                pathsToPrune.insert(hubDir.deletingLastPathComponent().path)
                didDelete = true
            }
        }

        // 3. Fallback: scan Hub cache org dirs for ANY folder named modelName.
        // Catches custom models, mismatched repoIDs, and partial downloads.
        if let orgs = try? fm.contentsOfDirectory(at: Self.hubCacheDirectory, includingPropertiesForKeys: nil, options: []) {
            for orgDir in orgs {
                let candidate = orgDir.appendingPathComponent(modelName)
                if fm.fileExists(atPath: candidate.path) {
                    try fm.removeItem(at: candidate)
                    pathsToPrune.insert(orgDir.path)
                    didDelete = true
                }
            }
        }

        // 4. NUKE the HubCache content-addressed blobs. The actual file
        // contents live there — Library/Caches/huggingface/hub/models--<owner>--<repo>/
        // for sandboxed apps, ~/.cache/huggingface/hub/ otherwise. Without
        // this, the snapshot dir + symlink disappear but multi-GB blobs
        // remain on disk forever (the leak the user keeps reporting).
        let blobCandidates: [URL] = {
            var out: [URL] = []
            let cacheBase = HubCache.default.cacheDirectory
            // Registry-known repoID first
            if let entry = MLXModelRegistry.availableModels.first(where: { $0.name == modelName }) {
                let dashed = entry.repoID.replacingOccurrences(of: "/", with: "--")
                out.append(cacheBase.appendingPathComponent("models--\(dashed)"))
            }
            // Custom URL downloads — scan cache base for any "models--*--<modelName>"
            if let contents = try? fm.contentsOfDirectory(at: cacheBase, includingPropertiesForKeys: nil, options: []) {
                for entry in contents {
                    let name = entry.lastPathComponent
                    if name.hasPrefix("models--") && name.hasSuffix("--\(modelName)") {
                        out.append(entry)
                    }
                }
            }
            return out
        }()
        for blobDir in blobCandidates {
            if fm.fileExists(atPath: blobDir.path) {
                try? fm.removeItem(at: blobDir)
                didDelete = true
            }
        }

        // 4. Prune now-empty org / cache parent directories so the file
        // tree doesn't accumulate empty huggingface/models/<owner>/ shells.
        for path in pathsToPrune.sorted(by: { $0.count > $1.count }) {
            if let contents = try? fm.contentsOfDirectory(atPath: path), contents.isEmpty {
                try? fm.removeItem(atPath: path)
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
        guard MLXModelRegistry.isSafeModelName(modelName), MLXModelRegistry.isSafeRepoID(repoID) else {
            throw NSError(domain: "MLXModelDownloader", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unsafe model name or repository id."])
        }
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

        // Free tier: at most three on-device models installed at once. Refuses only a NEW install.
        try await AriSuite.shared.authorizeModelInstall(named: modelName)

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

                // Resolve the on-disk snapshot location HubApi would write to,
                // so our custom downloader puts files where MLXLLM expects them.
                let repoDest = hub.localRepoLocation(repo)

                // File list from HubApi; sizes from the repo's own listing, keyed by file
                // NAME. (Pairing `getFileMetadata` results to names by position is not
                // safe: that call returns in its own order, which put one file's
                // contents under another's name and left a model that "downloaded"
                // but could not load.)
                let filenames = try await hub.getFilenames(from: repo, matching: matching)
                let sizes = await Self.remoteFileSizes(repoID: repoID, token: Self.huggingFaceToken)
                let endpoint = URL(string: "https://huggingface.co")!
                let plannedFiles: [HFRepoDownloader.File] = filenames.compactMap { filename in
                    // The listing comes from the network: a name that climbs out of the repo
                    // folder (`../../mlx-models/x`) would be deleted and overwritten.
                    guard MLXModelRegistry.isSafeRepoFilePath(filename, under: repoDest) else { return nil }
                    let remote = endpoint
                        .appendingPathComponent(repoID)
                        .appendingPathComponent("resolve")
                        .appendingPathComponent("main")
                        .appendingPathComponent(filename)
                    let destination = repoDest.appendingPathComponent(filename)
                    return HFRepoDownloader.File(
                        remoteURL: remote,
                        destination: destination,
                        expectedSize: max(sizes[filename] ?? 0, 0)
                    )
                }

                // Skip files that already exist on disk with correct size —
                // resume support after a partial download.
                let filesToDownload = plannedFiles.filter { file in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.destination.path),
                          let onDisk = attrs[.size] as? Int64 else { return true }
                    return onDisk != file.expectedSize
                }

                // Custom URLSession-backed downloader gives us true byte-level
                // progress via URLSessionDownloadDelegate.didWriteData —
                // bypasses HubApi's bridge quantization which made the first
                // ~1% of every shard invisible to the UI.
                let smoothedSpeed = LockedDouble(value: -1.0)
                let downloader = HFRepoDownloader { bytesDone, totalBytes, bps in
                    let fraction = totalBytes > 0
                        ? min(max(Double(bytesDone) / Double(totalBytes), 0), 1)
                        : 0
                    if let bps = bps, bps > 0, bps.isFinite {
                        let clamped = min(bps, 500.0 * 1024.0 * 1024.0)
                        let prev = smoothedSpeed.value
                        smoothedSpeed.value = prev < 0 ? clamped : prev * 0.6 + clamped * 0.4
                    }
                    let publishSpeed = smoothedSpeed.value
                    Task { @MainActor in
                        self.activeDownloads[modelName] = max(self.activeDownloads[modelName] ?? 0, fraction)
                        if publishSpeed > 0 {
                            self.activeDownloadSpeeds[modelName] = publishSpeed
                        }
                    }
                }
                try await downloader.download(
                    files: filesToDownload,
                    hfToken: Self.huggingFaceToken,
                    cancellationCheck: { Task.isCancelled }
                )
                let localURL = repoDest

                try Task.checkCancellation()

                if localURL.path != destDir.path,
                   !FileManager.default.fileExists(atPath: destDir.path) {
                    try FileManager.default.createSymbolicLink(at: destDir, withDestinationURL: localURL)
                }

                Self.ensureChatTemplate(at: destDir.resolvingSymlinksInPath())

                // Write the explicit success marker so future launches can
                // tell a complete download from one interrupted mid-run.
                // Crucially placed AFTER all files landed + chat template
                // patched, so a marker existing implies the model is
                // genuinely ready to load.
                let markerURL = destDir.resolvingSymlinksInPath()
                    .appendingPathComponent(Self.completeMarkerFilename)
                let markerPayload = "completed:\(Date().timeIntervalSince1970):\(repoID)"
                try? markerPayload.data(using: .utf8)?.write(to: markerURL)

                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName); self.activeDownloadSpeeds.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                }
                return destDir.path

            } catch is CancellationError {
                // Cancellation cleanup: wipe partial files so the slot is clean for a retry
                try? self.deleteModel(modelName)
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName); self.activeDownloadSpeeds.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                    // Don't record cancellation as a failure — the user asked for it
                    self.failedDownloads.removeValue(forKey: modelName)
                }
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                try? self.deleteModel(modelName)
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName); self.activeDownloadSpeeds.removeValue(forKey: modelName)
                    self.downloadTasks.removeValue(forKey: modelName)
                    self.failedDownloads.removeValue(forKey: modelName)
                }
                throw CancellationError()
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.activeDownloads.removeValue(forKey: modelName); self.activeDownloadSpeeds.removeValue(forKey: modelName)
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
        activeDownloads.removeValue(forKey: modelName); activeDownloadSpeeds.removeValue(forKey: modelName)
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
        activeDownloads.removeValue(forKey: modelName); activeDownloadSpeeds.removeValue(forKey: modelName)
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
    static func ensureChatTemplate(at modelDir: URL) {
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

        // Common chat templates extracted so the prefix-fallback below can
        // reach them too. Qwen 3.5/3.6 = ChatML with vision; Qwen 2/3 = plain
        // ChatML; Gemma 3/3n/4/4n = <start_of_turn> markers.
        let chatMLWithVision = """
        {%- if messages[0]["role"] == "system" %}{{- "<|im_start|>system\\n" + messages[0]["content"] + "<|im_end|>\\n" }}{%- else %}{{- "<|im_start|>system\\nYou are a helpful assistant.<|im_end|>\\n" }}{%- endif %}{%- for message in messages %}{%- if message["role"] == "user" or (message["role"] == "system" and not loop.first) %}{{- "<|im_start|>" + message["role"] + "\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- elif item["type"] == "image" %}{{- "<|vision_start|><|image_pad|><|vision_end|>" }}{%- elif item["type"] == "video" %}{{- "<|vision_start|><|video_pad|><|vision_end|>" }}{%- endif %}{%- endfor %}{%- endif %}{{- "<|im_end|>\\n" }}{%- elif message["role"] == "assistant" %}{{- "<|im_start|>assistant\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- endif %}{%- endfor %}{%- endif %}{{- "<|im_end|>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<|im_start|>assistant\\n" }}{%- endif %}
        """
        let chatMLPlain = """
        {%- if messages[0]["role"] == "system" %}{{- "<|im_start|>system\\n" + messages[0]["content"] + "<|im_end|>\\n" }}{%- else %}{{- "<|im_start|>system\\nYou are a helpful assistant.<|im_end|>\\n" }}{%- endif %}{%- for message in messages %}{%- if message["role"] != "system" or not loop.first %}{{- "<|im_start|>" + message["role"] + "\\n" + message["content"] + "<|im_end|>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<|im_start|>assistant\\n" }}{%- endif %}
        """
        let gemmaTemplate = """
        {{- bos_token }}{%- for message in messages %}{%- if message["role"] == "system" %}{{- "<start_of_turn>system\\n" + message["content"] + "<end_of_turn>\\n" }}{%- elif message["role"] == "user" %}{{- "<start_of_turn>user\\n" }}{%- if message["content"] is string %}{{- message["content"] }}{%- elif message["content"] is iterable %}{%- for item in message["content"] %}{%- if item["type"] == "text" %}{{- item["text"] }}{%- elif item["type"] == "image" %}{{- "<start_of_image>" }}{%- endif %}{%- endfor %}{%- endif %}{{- "<end_of_turn>\\n" }}{%- elif message["role"] == "assistant" %}{{- "<start_of_turn>model\\n" + message["content"] + "<end_of_turn>\\n" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<start_of_turn>model\\n" }}{%- endif %}
        """

        // OpenAI Harmony — gpt-oss-20b's chat protocol. Uses
        // <|start|>role<|message|>content<|end|> with system/developer/user/
        // assistant roles. The "final" channel marker scopes the assistant's
        // user-facing answer (vs analysis/commentary channels).
        let harmonyTemplate = """
        {%- for message in messages %}{%- if message["role"] == "system" %}{{- "<|start|>system<|message|>" + message["content"] + "<|end|>" }}{%- elif message["role"] == "user" %}{{- "<|start|>user<|message|>" + message["content"] + "<|end|>" }}{%- elif message["role"] == "assistant" %}{{- "<|start|>assistant<|channel|>final<|message|>" + message["content"] + "<|end|>" }}{%- endif %}{%- endfor %}{%- if add_generation_prompt %}{{- "<|start|>assistant" }}{%- endif %}
        """

        let template: String?
        // Prefix match so newer variants get covered automatically without
        // another release. The chat formats stay stable across minor model
        // revisions; the model_type string is what drifts (gemma3 → gemma4,
        // qwen3_6 → qwen3_7, etc.).
        let lowered = modelType.lowercased()
        if lowered.hasPrefix("gemma") {
            // Gemma 3 / 3n / 4 / 4e / PaliGemma — same <start_of_turn> protocol.
            template = gemmaTemplate
        } else if lowered.hasPrefix("paligemma") {
            template = gemmaTemplate
        } else if lowered.hasPrefix("qwen3_5") || lowered.hasPrefix("qwen3_6")
                    || lowered.hasPrefix("qwen3_7") || lowered.hasPrefix("qwen3.5")
                    || lowered.hasPrefix("qwen3.6") {
            // Qwen 3.5+ — ChatML with vision tokens.
            template = chatMLWithVision
        } else if lowered.hasPrefix("qwen4") {
            // Qwen4 renders its own protocol natively (Qwen4Tokenizer); never inject a template.
            template = nil
        } else if lowered.hasPrefix("qwen") {
            // Qwen 2 / 2.5 / 3 — plain ChatML.
            template = chatMLPlain
        } else if lowered.hasPrefix("gpt_oss") || lowered.hasPrefix("gpt-oss") {
            // OpenAI gpt-oss — Harmony channel-based protocol.
            template = harmonyTemplate
        } else {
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

    static func directorySize(_ url: URL) -> UInt64 {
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
// MARK: - Byte-accurate URLSession downloader
//
// We can't get byte-level progress out of HubApi.snapshot — its bridge
// quantizes per-file progress to whole-percent steps, so the first
// 1% of any shard (30+ MB on a 3 GB file) reads as 0 to our progress
// callback. Drive our own URLSession.downloadTask path so we see every
// chunk via URLSessionDownloadDelegate.didWriteData.
final class HFRepoDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct File {
        let remoteURL: URL
        let destination: URL
        let expectedSize: Int64
    }

    typealias ProgressCallback = (_ bytesDone: Int64, _ totalBytes: Int64, _ bps: Double?) -> Void

    private let onProgress: ProgressCallback
    private var session: URLSession!
    private let lock = NSLock()
    private var completedBytesByPriorFiles: Int64 = 0
    private var currentFileBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var lastSampleTime: TimeInterval = 0
    private var lastSampleBytes: Int64 = 0
    private var pending: [Int: CheckedContinuation<URL, Error>] = [:]
    private var destinations: [Int: URL] = [:]
    /// The URLSessionDownloadTask currently in flight. Tracked so a Swift
    /// Task cancellation (from the user tapping Cancel) can propagate down
    /// to the URLSession layer — `withCheckedThrowingContinuation` alone
    /// won't deliver cancellation, the multi-GB shard would keep streaming
    /// until done. Files download serially so a single slot is enough.
    private var currentURLTask: URLSessionDownloadTask?

    /// Test seam: URL protocols that answer in place of the network. Always
    /// nil in the app.
    nonisolated(unsafe) static var testProtocolClasses: [AnyClass]?

    init(onProgress: @escaping ProgressCallback) {
        self.onProgress = onProgress
        super.init()
        let config = URLSessionConfiguration.default
        if let classes = Self.testProtocolClasses { config.protocolClasses = classes }
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 0  // unbounded — big shards
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func download(
        files: [File],
        hfToken: String?,
        cancellationCheck: @escaping () -> Bool
    ) async throws {
        totalBytes = files.reduce(Int64(0)) { $0 + $1.expectedSize }
        completedBytesByPriorFiles = 0
        currentFileBytes = 0
        lastSampleTime = ProcessInfo.processInfo.systemUptime
        lastSampleBytes = 0

        for file in files {
            if cancellationCheck() { throw CancellationError() }
            currentFileBytes = 0
            try await downloadSingle(file: file, hfToken: hfToken)
            // Bank this file's bytes into the prior pool — but ZERO the
            // current-file counter FIRST so the next emitProgress doesn't
            // count the same bytes in both sides of (priorPool + current).
            // That double-count was the source of the visible "jump
            // forward then hang while the bar waited for real progress
            // to catch up" you reported.
            currentFileBytes = 0
            completedBytesByPriorFiles += file.expectedSize
            emitProgress(force: true)
        }
    }

    private func downloadSingle(file: File, hfToken: String?) async throws {
        var request = URLRequest(url: file.remoteURL)
        if let hfToken = hfToken, !hfToken.isEmpty {
            request.setValue("Bearer \(hfToken)", forHTTPHeaderField: "Authorization")
        }
        // withTaskCancellationHandler bridges Swift Task cancellation down to
        // the URLSession layer. Without it, the user tapping Cancel only
        // sets the Swift Task's cancellation bit — the multi-GB shard would
        // keep streaming until done because the awaiting continuation can't
        // know its parent Task was cancelled. The onCancel handler grabs
        // currentURLTask under the lock and calls .cancel() on it, which
        // delivers URLError.cancelled to didCompleteWithError → continuation
        // throw → propagates up as URLError.cancelled (already handled by
        // downloadModel's catch).
        // A dropped connection on a multi-gigabyte file resumes from where it
        // stopped (URLSession hands back resume data) instead of starting
        // over — a few times, then the error stands.
        let firstRequest = request
        var resumeData: Data?
        var attempt = 0
        var tempURL: URL!
        while true {
            do {
                let resumeFrom = resumeData
                tempURL = try await runDownloadTask(file: file) { session in
                    resumeFrom.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: firstRequest)
                }
                break
            } catch {
                clearCurrentURLTask()
                let nsError = error as NSError
                let cancelled = Task.isCancelled || (error as? URLError)?.code == .cancelled
                guard !cancelled, attempt < 4,
                      let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                else { throw error }
                attempt += 1
                resumeData = data
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
        // Clear the in-flight slot now that this file finished or threw.
        // (Sync helper keeps NSLock.lock()/unlock() out of this async
        // context — direct calls here were Swift 6 noasync warnings.)
        clearCurrentURLTask()
        // Move the system temp file into our destination atomically.
        try FileManager.default.createDirectory(at: file.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.destination.path) {
            try? FileManager.default.removeItem(at: file.destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: file.destination)
    }

    /// One URLSession download task, bridged to async with cancellation
    /// carried down to the task.
    private func runDownloadTask(
        file: File, makeTask: @escaping (URLSession) -> URLSessionDownloadTask
    ) async throws -> URL {
        try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    let task = makeTask(session)
                    lock.lock()
                    pending[task.taskIdentifier] = continuation
                    destinations[task.taskIdentifier] = file.destination
                    currentURLTask = task
                    lock.unlock()
                    if Task.isCancelled {
                        task.cancel()
                    } else {
                        task.resume()
                    }
                }
            },
            onCancel: { [self] in
                self.lock.lock()
                let task = self.currentURLTask
                self.lock.unlock()
                task?.cancel()
            }
        )
    }

    /// Synchronous helper so async code never calls NSLock.lock()/unlock()
    /// directly (Swift 6 noasync). The critical section is tiny and never blocks.
    private func clearCurrentURLTask() {
        lock.lock()
        currentURLTask = nil
        lock.unlock()
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        currentFileBytes = totalBytesWritten
        emitProgress(force: false)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskIdentifier
        // An error page is still a "finished download" to URLSession. Without
        // this check a 401/403/5xx body was moved into place as the model's
        // weights and the repo then marked complete.
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            lock.lock()
            let continuation = pending.removeValue(forKey: id)
            destinations.removeValue(forKey: id)
            lock.unlock()
            continuation?.resume(throwing: URLError(
                .badServerResponse,
                userInfo: [NSLocalizedDescriptionKey: "The server answered HTTP \(http.statusCode) for \(downloadTask.originalRequest?.url?.lastPathComponent ?? "a model file")"]
            ))
            return
        }
        // We need to MOVE the system temp file BEFORE the delegate returns —
        // URLSession deletes it as soon as didFinishDownloadingTo unwinds.
        // Move into our own scratch path here; the awaiting downloadSingle()
        // does a final rename to the real destination.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("hf-\(id)-\(UUID().uuidString).part")
        do {
            try FileManager.default.moveItem(at: location, to: scratch)
        } catch {
            lock.lock()
            let continuation = pending.removeValue(forKey: id)
            destinations.removeValue(forKey: id)
            lock.unlock()
            continuation?.resume(throwing: error)
            return
        }
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        destinations.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(returning: scratch)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        let id = task.taskIdentifier
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        destinations.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    private func emitProgress(force: Bool) {
        let bytesDone = completedBytesByPriorFiles + currentFileBytes
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastSampleTime
        var bps: Double? = nil
        if dt >= 0.2 {
            let delta = Double(bytesDone - lastSampleBytes)
            if delta > 0 {
                bps = delta / dt
            }
            lastSampleTime = now
            lastSampleBytes = bytesDone
        }
        onProgress(bytesDone, totalBytes, bps)
    }
}

extension MLXModelDownloader {
    /// Recursive sum of every regular file's size under `root`. Includes
    /// partial `<filename>.<etag>.incomplete` files inside
    /// `repoDestination/.cache/huggingface/download/` — that's where
    /// swift-transformers stages bytes during download. Crucially does
    /// NOT pass `.skipsHiddenFiles` because `.cache` starts with a dot,
    /// and the entire in-progress payload lives under it.
    fileprivate static func bytesOnDisk(in root: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { continue }
            if values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }
}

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
