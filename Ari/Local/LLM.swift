import Foundation
import CoreImage
#if !SCREENSHOT_BUILD
import MLX
import MLXRandom
import MLXLLM
import MLXVLM
import MLXLMCommon
import MLXHuggingFace
// `import Tokenizers` is required even though we don't directly reference its
// types — `#huggingFaceTokenizerLoader()` expands at the call site into code
// that calls `Tokenizers.AutoTokenizer`, so the module must be in scope here.
import Tokenizers
#endif

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Token type alias (was llama_token, now just Int32 for compatibility)
public typealias Token = Int32

// MARK: - Chat Model
public struct Chat: Identifiable, Hashable, Codable, Sendable {
    public static func == (lhs: Chat, rhs: Chat) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    public var id: UUID = UUID()
    public var role: Role
    public var content: String
    /// Optional image bytes attached to this history turn. When the provider
    /// rebuilds the messages array, a chat with non-nil imageDataArray gets
    /// emitted as a multi-part content message (text + image blocks) so the
    /// model continues to "see" images from earlier turns — not just the
    /// current one. Excluded from Codable persistence so syncing JSON stays
    /// small; images are re-loaded from disk on each respond() call.
    public var imageDataArray: [Data]?

    enum CodingKeys: String, CodingKey {
        case id, role, content
    }

    public init(id: UUID = UUID(), role: Role, content: String, imageDataArray: [Data]? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.imageDataArray = imageDataArray
    }
}

@globalActor public actor InferenceActor {
    static public let shared = InferenceActor()
}

// MARK: - LLM (MLX-backed)

open class LLM: ObservableObject {
    /// Shared model cache — avoids reloading the same model on iPhone (OOM crash).
    /// MUST be accessed inside `modelCacheLock` to keep cache lookup and load-task
    /// registration atomic — otherwise two concurrent `loadMLXModel()` calls (e.g.
    /// from ContentView's global `bot` AND ChatView's `conversationBots[id]` at
    /// launch) both miss the cache and both end up loading their own container,
    /// blowing past the iOS memory highwater. See the load path below.
    private static var sharedModelCache: [String: ModelContainer] = [:]
    private static var sharedModelLoadTasks: [String: Task<ModelContainer?, Never>] = [:]
    private static var sharedModelIsVLM: [String: Bool] = [:]
    private static let modelCacheLock = NSLock()

    /// Run `body` while holding `modelCacheLock`. The closure is fully
    /// synchronous, so even when this helper is invoked from an `async`
    /// function the lock never spans an `await` — which silences the Swift 6
    /// "lock is unavailable from asynchronous contexts" warning without
    /// adopting `OSAllocatedUnfairLock` or refactoring to an actor.
    @inline(__always)
    @discardableResult
    static func withModelCacheLock<T>(_ body: () -> T) -> T {
        modelCacheLock.lock()
        defer { modelCacheLock.unlock() }
        return body()
    }

    /// Sendable wrapper for value types we know are safe to pass into an
    /// `@Sendable` closure but whose declared types haven't been marked
    /// Sendable upstream (e.g. `MLXLMCommon.Chat.Message`). The contents
    /// are immutable and never mutated by the receiver, so the
    /// `@unchecked Sendable` escape hatch is correct here.
    /// Module-internal so MLXInference.swift can use it too.
    struct SendableBox<T>: @unchecked Sendable {
        let value: T
    }

    /// Tracks whether any LLM instance is actively generating — unsafe to clear GPU cache during this
    static var isGenerating: Bool = false

    /// Known chat-template control tokens. When messages are synced across
    /// devices (or pasted from a different model's output) they sometimes
    /// carry these as literal text. Feeding them back into the model's chat
    /// template re-encodes them as control sequences and can crash the
    /// processor.
    private static let templateControlTokens: [String] = [
        "<start_of_turn>", "<end_of_turn>",
        "<|im_start|>", "<|im_end|>",
        "<bos>", "</s>", "<s>",
        "<|begin_of_text|>", "<|end_of_text|>",
        "<|start_header_id|>", "<|end_header_id|>", "<|eot_id|>",
        "<|user|>", "<|assistant|>", "<|system|>"
    ]

    /// Marker tags wrapping the Code Session tool-definitions prompt. New
    /// conversations include these so any device can reliably strip the
    /// macOS-injected prompt out of the synced history.
    static let codeSessionToolsBeginMarker = "<<<ARI_CODE_SESSION_TOOLS_BEGIN>>>"
    static let codeSessionToolsEndMarker = "<<<ARI_CODE_SESSION_TOOLS_END>>>"

    /// Phrases that uniquely identify a legacy (pre-marker) tool prompt baked
    /// into a synced conversation. All three appear in the prompt template at
    /// CodeSessionManager.getSystemPromptAddition() — having ALL of them in a
    /// single user-role message is a near-zero false-positive signal.
    private static let legacyToolPromptSignatures: [String] = [
        "You are an AI coding assistant with access to the user's workspace(s):",
        "## Tool Usage Format",
        "## Available Tools"
    ]

    /// Strip noise that can crash the MLX chat processor when feeding history
    /// to the local model:
    ///   - Literal template control tokens (cross-device paste / migration).
    ///   - The Code Session tool-definitions prompt baked into Mac-side user
    ///     messages (the actual cause of the iCloud-resume crash — macOS
    ///     prepends 4–10 KB of tool definitions to the user's input before
    ///     sending to the model, and that whole blob gets persisted into
    ///     `Conversation.history` and synced to iPhone).
    /// Returns an empty string for content that contains nothing meaningful
    /// after stripping — caller should skip those messages.
    static func sanitizeHistoryContent(_ content: String) -> String {
        var s = content

        // 1. Markered tool prompt (new format, future-proof).
        if let begin = s.range(of: codeSessionToolsBeginMarker),
           let end = s.range(of: codeSessionToolsEndMarker),
           begin.lowerBound < end.upperBound {
            s.removeSubrange(begin.lowerBound..<end.upperBound)
        }

        // 2. Legacy (unmarkered) tool prompt — detect by all-three-signatures
        //    being present in the message, then strip from the start up to the
        //    boundary `\n\n` that separates the tool block from the user's
        //    actual input.
        if legacyToolPromptSignatures.allSatisfy({ s.contains($0) }),
           let firstSig = s.range(of: legacyToolPromptSignatures[0]) {
            // The user's real input is whatever follows the LAST `\n\n` in the
            // first 90% of the content — the tool prompt ends with a blank
            // line before the user's prompt is appended. Use the suffix
            // starting after the boundary.
            let scanRange = firstSig.lowerBound..<s.endIndex
            if let boundary = s.range(of: "\n\n", options: .backwards, range: scanRange) {
                s = String(s[boundary.upperBound...])
            }
        }

        // 3. Template control tokens.
        for token in templateControlTokens {
            if s.contains(token) {
                s = s.replacingOccurrences(of: token, with: "")
            }
        }

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Releases MLX's GPU buffer cache.
    ///
    /// Not in the Simulator: MLX can't create a Metal device there, and any MLX
    /// call — even clearing an empty cache — constructs one and aborts the
    /// process (reference_mlx_simulator_abort). Switching a conversation to a
    /// cloud model, or just releasing a Bot, ran `cleanup()` and took the whole
    /// app down; nothing is ever loaded there, so there is nothing to clear.
    static func clearGPUCache() {
        #if !targetEnvironment(simulator)
        Memory.clearCache()
        #endif
    }

    /// Register for memory pressure notifications once at class load time
    private static let memoryPressureObserver: AnyObject = {
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            if isGenerating {
                // Never clear GPU cache mid-generation — can corrupt active computation buffers
                print("⚠️ [MLX] Memory warning during generation — skipping GPU cache clear to avoid corruption")
            } else {
                print("⚠️ [MLX] Memory warning received — clearing GPU cache")
                LLM.clearGPUCache()
            }
        }
        // Cap MLX's GPU allocator cache to 256MB on iOS — tighter limit for more headroom
        #if !targetEnvironment(simulator)
        Memory.cacheLimit = 256 * 1024 * 1024
        print("🔧 [MLX] GPU cache limit set to 256MB")
        #endif
        #endif
        return NSObject()
    }()

    /// The MLX model container (text or vision)
    private var modelContainer: ModelContainer?
    /// Task that loads the model — await this before using modelContainer
    private var modelLoadTask: Task<Void, Never>?
    /// Set when pre-load size check determines the model is too large to load safely
    public var modelLoadError: String? = nil
    /// Whether the loaded model is a VLM
    private(set) var isVLM: Bool = false

    public var history: [Chat]
    public var preprocess: (_ input: String, _ history: [Chat]) -> String = { input, _ in return input }
    public var postprocess: (_ output: String) -> Void                    = { print($0) }
    public var update: (_ outputDelta: String?) -> Void                   = { _ in }
    public var template: Template? = nil {
        didSet {
            print("🔍 [TEMPLATE didSet] Template changed!")
            guard let template else {
                print("⚠️ [TEMPLATE didSet] Template is nil, using default preprocess")
                preprocess = { input, _ in return input }
                stopSequence = nil
                return
            }
            print("✅ [TEMPLATE didSet] Setting preprocess from template")
            print("✅ [TEMPLATE didSet] Template has systemPrompt: \(template.systemPrompt != nil)")
            preprocess = template.preprocess
            self.stopSequence = template.stopSequence
            if let stopSeq = template.stopSequence {
                print("✅ [TEMPLATE didSet] Set stop sequence: '\(stopSeq)'")
            } else {
                print("⚠️ [TEMPLATE didSet] No stop sequence in template")
            }
        }
    }

    public var seed: UInt32
    public var topK: Int32
    public var topP: Float
    public var temp: Float
    public var repeatPenalty: Float?   // Custom repeat penalty override
    public var historyLimit: Int
    /// Model path - now a directory path for MLX models (was C string path for GGUF)
    public var modelPath: String

    // Legacy compatibility: path as [CChar] for Bot.swift which reads this
    public var path: [CChar] {
        get { modelPath.cString(using: .utf8) ?? [0] }
        set { modelPath = String(cString: newValue) }
    }

    /// Whether this model has been loaded successfully
    public var isModelLoaded: Bool { modelContainer != nil }

    /// Wait for the model to finish loading (if a load is in progress)
    public func awaitModelLoad() async {
        if let task = modelLoadTask {
            await task.value
        }
    }

    /// Device-specific safe model size limit in MB.
    /// Uses 75% of physical RAM as the ceiling — leaves room for OS, app, and KV-cache overhead.
    /// e.g. iPhone 17 Pro Max (8GB) → 6144MB, older 6GB iPhone → 4608MB, 16GB Mac → 12288MB
    public static var deviceModelSizeLimitMB: Int {
        let physicalMB = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
        return Int(Double(physicalMB) * 0.75)
    }

    /// Returns true if a model with the given on-disk weight size (MB) is too large for this device.
    /// Adds 20% overhead for tokenizer, config, and load-time buffers.
    public static func isModelTooLargeForDevice(weightsMB: Int64) -> Bool {
        let estimatedMB = Int(Double(weightsMB) * 1.2)
        let limit = deviceModelSizeLimitMB
        return estimatedMB > limit
    }

    /// Estimate weight file size (MB) for a downloaded model directory.
    public static func estimateModelWeightsMB(at path: String) -> Int64 {
        let url = URL(fileURLWithPath: path)
        var total: Int64 = 0
        if let files = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) {
            for file in files where file.pathExtension == "safetensors" || file.pathExtension == "gguf" {
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
                total += size
            }
        }
        return total / 1024 / 1024
    }

    /// Returns true if GPU memory is too tight to safely start a generation.
    /// Generation needs headroom beyond loaded weights for KV cache and activations.
    public func isMemoryTooTightForGeneration() async -> Bool {
        let snap = Memory.snapshot()
        let activeMB = snap.activeMemory / 1024 / 1024
        let limit = LLM.deviceModelSizeLimitMB
        let tooTight = activeMB > limit
        if tooTight {
            print("⚠️ [MLX] Memory too tight: active=\(activeMB)MB > \(limit)MB threshold")
        }
        return tooTight
    }

    /// Whether vision is available (MLX VLM models bundle their vision encoder)
    @MainActor
    public var isVisionAvailable: Bool {
        isVLM && modelContainer != nil
    }

    /// Strips thinking blocks from model output for display.
    /// When `isFinal` is true (called for history storage), returns empty string instead of indicator.
    /// When `isFinal` is false (called during streaming), returns "Thinking..." indicator so user knows model is working.
    public func removeThinkText(from string: String, isFinal: Bool = false) -> String {
        var result = string
        let thinkingIndicator = isFinal ? "" : "Thinking..."

        // Handle standard <think>...</think> blocks (Qwen 3/3.5, DeepSeek)
        while let startRange = result.range(of: "<think>") {
            let startIndex = startRange.upperBound
            if let endRange = result.range(of: "</think>", range: startIndex..<result.endIndex) {
                result = result.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: "")
            } else {
                // No closing tag yet — strip from <think> to end (still streaming thinking)
                let before = String(result[..<startRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                return before.isEmpty ? thinkingIndicator : before
            }
        }

        // Handle partial <think tag that hasn't completed yet during streaming
        let trimmedForPartial = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedForPartial.isEmpty {
            return result
        }

        // Check for incomplete <think> tag at the very start of output (streaming)
        let thinkTag = "<think>"
        if trimmedForPartial.count < thinkTag.count && thinkTag.hasPrefix(trimmedForPartial) {
            return thinkingIndicator
        }

        // Handle Qwen 3.5 "Thinking Process:" pattern (untagged thinking output)
        if trimmedForPartial.hasPrefix("Thinking Process:") ||
           trimmedForPartial.hasPrefix("< Thinking Process:") ||
           trimmedForPartial.hasPrefix("<\nThinking Process:") ||
           trimmedForPartial.hasPrefix("**Thinking Process") {
            let responsePatterns = ["\n\n## ", "\n\n### ", "\n\n# ",
                                    "\n\n**Answer", "\n\n**Response", "\n\n**Summary",
                                    "\n\nHere", "\n\nChanging", "\n\nTo ", "\n\nSure",
                                    "\n\nI ", "\n\nThe ", "\n\nYes", "\n\nNo ", "\n\nOkay",
                                    "\n\nBased on", "\n\nIn ", "\n\nIt ", "\n\nThis ",
                                    "\n\nA ", "\n\nFor ", "\n\nLet ", "\n\nSo ",
                                    "\n\nThat", "\n\nWhen ", "\n\nIf ", "\n\nOne ",
                                    "\n\nYou ", "\n\nWe ", "\n\nThey ", "\n\nThere ",
                                    "\n\n1.", "\n\n- ", "\n\n* "]
            for pattern in responsePatterns {
                if let responseStart = result.range(of: pattern) {
                    result = String(result[responseStart.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return result
                }
            }
            return thinkingIndicator
        }

        return result
    }

    @Published public private(set) var output = ""
    @MainActor public func setOutput(to newOutput: consuming String) {
        var out = removeThinkText(from: newOutput)

        // CRITICAL FIX: Remove the user prompt that's being included in the response
        if let assistantStart = out.range(of: "<|im_start|>assistant\n") {
            out = String(out[assistantStart.upperBound...])
        } else if let assistantStart = out.range(of: "<|im_start|>assistant") {
            out = String(out[assistantStart.upperBound...])
        }

        for search in [
            "</think>",
            "<think>",
            "<</think>",
            "<<think>",
            "<</response>",
            "<?</＞>",
            "<</＞",
            "<｜end▁of▁sentence｜>",
            "<｜begin▁of▁sentence｜>",
            "<｜Assistant｜>",
            "<｜User｜>",
            "<|im__start|>assistant",
            "<|im__start|>system",
            "<|im__start|>user",
            "<|im__start|>",
            "<|im_end|>",
            "<|im_start|>system",
            "<|im_start|>user",
            "<|im_start|>assistant",
            "<|im_start|>",
            "<|endoftext|>",
        ] {
            out = out.replacingOccurrences(of: search, with: "")
        }

        output = out
    }

    private let maxTokenCount: Int
    private(set) var stopSequence: String?
    private var isFull = false
    private var updateProgress: (Double) -> Void = { _ in }

    // MARK: - Initialization

    public init(
        from path: String,
        stopSequence: String? = nil,
        history: [Chat] = [],
        seed: UInt32 = .random(in: .min ... .max),
        topK: Int32 = 64,
        topP: Float = 0.95,
        temp: Float = 0.6,
        historyLimit: Int = 12,
        maxTokenCount: Int32 = 2048
    ) {
        // Initialize all stored properties
        self.seed = seed
        self.topK = topK
        self.topP = topP
        self.temp = temp
        self.history = history
        self.stopSequence = stopSequence
        #if os(iOS)
        // On iPhone, cap tokens and history tighter to avoid OOM on large models
        self.historyLimit = min(historyLimit, 8)
        self.maxTokenCount = min(Int(maxTokenCount), 1024)
        #else
        self.historyLimit = historyLimit
        self.maxTokenCount = Int(maxTokenCount)
        #endif

        // Handle empty path (cloud model case)
        let loadLog = NSHomeDirectory() + "/ari_model_load.log"
        try? "\n[LLM.init] path='\(path)'\n".append(toFile: loadLog)
        guard !path.isEmpty else {
            self.modelPath = ""
            try? "[LLM.init] EMPTY path - cloud model\n".append(toFile: loadLog)
            return
        }

        self.modelPath = path

        // Determine model type from path name
        let modelName = path.lowercased()

        // The bundled gemma family identifier — used below for custom-template
        // and sampling overrides so user-installed model preferences don't
        // accidentally clobber the shipped bundle. Names match the current
        // bundle ("gemma-4-e2b-it-4bit") plus two legacy bundled names that
        // users on older versions still have on disk before migration runs.
        let isBundledModel = (
            modelName.contains("gemma-4-e2b-it-4bit") ||
            modelName.contains("gemma-3-4b-it-qat-4bit") ||
            modelName.contains("gemma-3-4b-it-4bit")
        ) && !modelName.contains("vlm")

        // Detect if this is a VLM model directory
        // Note: Gemma 3/4 models are multimodal (vision+text) in MLX and must use VLMModelFactory
        // Gemma 3n is text-only in mlx-swift-lm (no VLM support yet) — must NOT match as VLM
        let isGemma3n = modelName.contains("gemma-3n") || modelName.contains("gemma3n")
        self.isVLM = modelName.contains("-vlm") || modelName.contains("vlm-") ||
                     modelName.contains("vl-") || modelName.contains("-vl-") ||
                     modelName.contains("smolvlm") || modelName.contains("qwen2.5-vl") ||
                     modelName.contains("qwen2-vl") ||
                     modelName.contains("qwen3.5") || modelName.contains("qwen3_5") ||
                     (!isGemma3n && (modelName.contains("gemma-3") || modelName.contains("gemma3"))) ||
                     modelName.contains("gemma-4") || modelName.contains("gemma4") ||
                     modelName.contains("paligemma")

        // Auto-select template based on model name
        if modelName.contains("gemma-4") || modelName.contains("gemma4") || modelName.contains("gemma-3") || modelName.contains("gemma3") || modelName.contains("gemma-2") || modelName.contains("gemma2") {
            print("🔍 [INIT] Detected Gemma model: \(modelName)")
            let t = Template.gemma()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("deepseek-r1") || modelName.contains("deepseek_r1") {
            let t = Template.deepseekR1()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("deepseek") {
            let t = Template.deepseek()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") || modelName.contains("qwen3_5") {
            print("🔍 [INIT] Detected Qwen 3.5 model: \(modelName)")
            let hasThinking = modelName.contains("thinking")
            let t = Template.qwen35(nil, hasThinking)
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
            if hasThinking {
                self.topK = 20
                self.topP = 0.95
                self.temp = 1.0
            } else {
                self.topK = 20
                self.topP = 0.8
                self.temp = 0.7
            }
            print("✅ [INIT] Qwen 3.5 sampling: topK=\(self.topK), topP=\(self.topP), temp=\(self.temp)")
        } else if modelName.contains("qwen3") || modelName.contains("qwen-3") {
            let hasThinking = modelName.contains("thinking") || modelName.contains("2507")
            let t = Template.qwen3(nil, hasThinking)
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("llama") {
            let t = Template.llama()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("mistral") {
            let t = Template.mistral
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("alpaca") {
            let t = Template.alpaca()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else if modelName.contains("phi") {
            let t = Template.chatML()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        } else {
            // Default to ChatML template
            let t = Template.chatML()
            self.template = t
            self.preprocess = t.preprocess
            self.stopSequence = t.stopSequence
        }

        // Check for custom template override (isBundledModel computed earlier)
        // The editor (TemplateCustomizationView) and the auto-assignment save
        // under the model's lowercased NAME; the engine is handed the model's
        // directory PATH. Looking only under the path meant a template saved
        // in Settings never applied. The path key stays as a fallback for
        // anything saved under it.
        let templateName = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if !isBundledModel,
           let customTemplateData = UserDefaults.standard.data(forKey: "CustomTemplate_\(templateName)")
                ?? UserDefaults.standard.data(forKey: "CustomTemplate_\(modelName)"),
           let customTemplate = try? JSONDecoder().decode(CustomTemplate.self, from: customTemplateData) {
            print("⚠️ [INIT] Custom template found for \(modelName) - overriding default template")
            let override = Template(
                prefix: customTemplate.prefix,
                system: (customTemplate.systemPrefix, customTemplate.systemSuffix),
                user: (customTemplate.userPrefix, customTemplate.userSuffix),
                bot: (customTemplate.botPrefix, customTemplate.botSuffix),
                stopSequence: customTemplate.stopSequence,
                systemPrompt: customTemplate.systemPrompt
            )
            // A property observer does not run for an assignment made inside
            // the class's own initialiser, so `template`'s didSet never
            // carried the override's prompt builder or stop sequence across.
            // The model kept being prompted in the default template's format.
            self.template = override
            self.preprocess = override.preprocess
            self.stopSequence = override.stopSequence
        }

        // Apply custom sampling parameter overrides
        let modelFileName = URL(fileURLWithPath: path).lastPathComponent
        if !isBundledModel,
           let customParams = ModelSamplingParams.load(for: modelFileName) {
            if let t = customParams.temperature { self.temp = t; print("🎛️ [INIT] Custom temp: \(t)") }
            if let k = customParams.topK { self.topK = k; print("🎛️ [INIT] Custom topK: \(k)") }
            if let p = customParams.topP { self.topP = p; print("🎛️ [INIT] Custom topP: \(p)") }
            if let rp = customParams.repeatPenalty { self.repeatPenalty = rp; print("🎛️ [INIT] Custom repeatPenalty: \(rp)") }
        }

        // Load the MLX model asynchronously — store the task so callers can await it
        modelLoadTask = Task {
            await self.loadMLXModel()
        }
    }

    /// Load the MLX model from the model directory (or GGUF file)
    /// MLX Swift supports both native safetensors directories AND GGUF files (Q4_0, Q4_1, Q8_0)
    /// Uses a shared cache so the same model isn't loaded twice (critical on iPhone to avoid OOM)
    private func loadMLXModel() async {
        let loadLog = NSHomeDirectory() + "/ari_model_load.log"
        let ts = ISO8601DateFormatter().string(from: Date())
        try? "\n[\(ts)] loadMLXModel() called, modelPath=\(modelPath)\n".append(toFile: loadLog)
        guard !modelPath.isEmpty else {
            try? "❌ modelPath is EMPTY\n".append(toFile: loadLog)
            print("❌ [MLX] modelPath is empty, skipping load")
            return
        }

        // Ensure memory pressure observer and GPU cache limit are active
        _ = LLM.memoryPressureObserver

        // Pre-load memory check: estimate model size from weight files on disk.
        // safetensors/gguf file sizes ≈ GPU memory needed (4-bit models map nearly 1:1).
        // Add 20% overhead for tokenizer, config, activations during load itself.
        // If estimated size exceeds the device-specific safe limit, abort with a clear
        // error instead of letting the OS kill us mid-load with no message.
        var weightsMB = LLM.estimateModelWeightsMB(at: modelPath)
        // Qwen4 keeps its 12.8 GB+ n-gram embedding table memory-mapped on disk and reads only the
        // rows it needs, so resident memory is about two thirds of the file size (21 of 33 GB
        // measured for the 4-bit build, 30 of 45 GB for the 6-bit one).
        if Qwen4TokenizerLoader.handles(directory: URL(fileURLWithPath: modelPath)) {
            weightsMB = Int64(Double(weightsMB) * 0.65)
        }
        if weightsMB > 0 {
            let estimatedWithOverheadMB = Int64(Double(weightsMB) * 1.2)
            let limitMB = Int64(LLM.deviceModelSizeLimitMB)
            print("📏 [MLX] Pre-load estimate: \(weightsMB)MB on disk, ~\(estimatedWithOverheadMB)MB needed (device limit \(limitMB)MB)")
            if estimatedWithOverheadMB > limitMB {
                print("🚫 [MLX] Model too large to load safely on this device — aborting")
                self.modelLoadError = "⚠️ **\(URL(fileURLWithPath: modelPath).lastPathComponent) is too large for this device.**\n\nEstimated memory needed: **\(estimatedWithOverheadMB) MB** (device limit ~\(limitMB) MB).\n\nTry a smaller model (e.g. gemma-4-e2b-it-4bit or deepseek-r1-1.5b)."
                return
            }
        }

        // Atomic check-or-claim. The critical fix vs. the previous code is
        // that BEFORE leaving the lock, we either (a) return the cached
        // container, (b) capture another instance's already-running load task
        // to await, or (c) claim the loader slot with a real Task. The
        // previous code read both dicts without writing the load-task slot,
        // so two concurrent `loadMLXModel()` calls both miss the cache and
        // both proceed to load — the actual root cause of the iPhone OOM.
        // Canonical cache key: resolve symlinks to the real path on disk.
        // `standardizedFileURL` alone normalizes `.`/`..` but does NOT follow
        // symlinks, so two callers asking for the same model via different
        // routes (e.g. ContentView's `getModelPath` returning a Hub cache
        // symlink vs ChatView's returning the resolved snapshot path) end
        // up registering two different keys for the same on-disk model,
        // causing `sharedModelCache` to load two containers — the 6.2 GB
        // jetsam fingerprint reported on iPhone 17 Pro Max in 5.3.0.
        let cacheKey = URL(fileURLWithPath: modelPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path

        // Capture values needed by the loader closure (avoid `self` capture so
        // the task can outlive a transient LLM instance).
        let isVLMForLoad = self.isVLM
        let modelPathLocal = self.modelPath

        let loadTask: Task<ModelContainer?, Never> = LLM.withModelCacheLock {
            if let cached = LLM.sharedModelCache[cacheKey] {
                // Already loaded — return a Task that resolves immediately.
                return Task { cached }
            }
            if let existing = LLM.sharedModelLoadTasks[cacheKey] {
                return existing
            }
            // We're the first — create the real loader and register it BEFORE
            // releasing the lock so any concurrent caller will await us.
            let newTask = Task<ModelContainer?, Never>(priority: .userInitiated) {
                return await LLM.performHeavyLoad(
                    modelPath: modelPathLocal,
                    isVLMHint: isVLMForLoad,
                    cacheKey: cacheKey
                )
            }
            LLM.sharedModelLoadTasks[cacheKey] = newTask
            return newTask
        }

        // Await the load (ours or someone else's). Both leader and waiters
        // resolve through the same Task.
        let container = await loadTask.value
        if let container = container {
            self.modelContainer = container
            let cachedVLM = LLM.withModelCacheLock {
                LLM.sharedModelIsVLM[cacheKey] ?? self.isVLM
            }
            self.isVLM = cachedVLM
            ActiveBotTracker.shared.markLocalModelLoaded()
            return
        }
        // Load returned nil — drop the slot so the next attempt can try again.
        LLM.withModelCacheLock {
            LLM.sharedModelLoadTasks.removeValue(forKey: cacheKey)
        }
        return
    }

    /// Static heavy-load implementation. Extracted from `loadMLXModel` so a
    /// single Task can run it once, with concurrent `LLM.init` calls awaiting
    /// the same Task via `sharedModelLoadTasks` (no double-load → no doubled
    /// memory footprint, which was the primary iPhone OOM cause). Writes the
    /// result into `sharedModelCache` + `sharedModelIsVLM` under the cache lock.
    private static func performHeavyLoad(
        modelPath: String,
        isVLMHint: Bool,
        cacheKey: String
    ) async -> ModelContainer? {
        #if SCREENSHOT_BUILD
        return nil
        #else
        let actualPath = modelPath
        let isGGUF = actualPath.hasSuffix(".gguf")
        let loadLog = NSHomeDirectory() + "/ari_model_load.log"

        // Path validation + bundle fallback for the shipped model.
        if isGGUF {
            guard FileManager.default.fileExists(atPath: actualPath) else {
                print("❌ [MLX] GGUF file not found: \(actualPath)")
                return nil
            }
            print("🔄 [MLX] Loading GGUF file directly: \(actualPath)")
        } else {
            let configPath = URL(fileURLWithPath: actualPath).appendingPathComponent("config.json")
            if !FileManager.default.fileExists(atPath: configPath.path) {
                try? "❌ config.json NOT found at: \(configPath.path)\n".append(toFile: loadLog)
                // No bundled model to fall back to — the local model simply
                // isn't downloaded. Callers surface this as a no-local-model
                // state and route to Apple Intelligence / cloud.
                print("❌ [MLX] Failed to find model at: \(actualPath) (not downloaded)")
                return nil
            }
        }

        let resolvedURL = URL(fileURLWithPath: actualPath)
        // Upstream ml-explore/mlx-swift-lm 3.x dropped the
        // `loadContainer(configuration:)` overload in favor of an explicit
        // `loadContainer(from: URL, using: TokenizerLoader)` API. For local
        // model directories we just hand it the directory directly; the
        // `#huggingFaceTokenizerLoader()` macro produces a TokenizerLoader
        // backed by swift-transformers' AutoTokenizer.
        let loadDirectory = isGGUF ? resolvedURL.deletingLastPathComponent() : resolvedURL
        #if !SCREENSHOT_BUILD
        // Qwen4 ships a tiktoken vocabulary and Python tokenizer code the Hub loader can't run;
        // it has its own native tokenizer and chat protocol.
        let tokenizerLoader: any TokenizerLoader = Qwen4TokenizerLoader.handles(directory: loadDirectory)
            ? Qwen4TokenizerLoader()
            : #huggingFaceTokenizerLoader()
        #else
        let tokenizerLoader = AriScreenshotTokenizerLoader()
        #endif

        try? "Loading model: isVLMHint=\(isVLMHint), path=\(actualPath)\n".write(toFile: loadLog, atomically: true, encoding: .utf8)
        print("🔄 [MLX] Loading model: \(actualPath), isVLM hint: \(isVLMHint)")

        var container: ModelContainer?
        var resolvedIsVLM = isVLMHint

        if isVLMHint {
            do {
                try? "Attempting VLM load...\n".append(toFile: loadLog)
                container = try await VLMModelFactory.shared.loadContainer(from: loadDirectory, using: tokenizerLoader)
                resolvedIsVLM = true
                try? "✅ VLM load succeeded\n".append(toFile: loadLog)
                print("✅ [MLX] VLM model loaded: \(actualPath)")
            } catch {
                try? "⚠️ VLM failed: \(error)\nTrying LLM fallback...\n".append(toFile: loadLog)
                print("⚠️ [MLX] VLM load failed, trying LLM fallback: \(error)")
                do {
                    container = try await LLMModelFactory.shared.loadContainer(from: loadDirectory, using: tokenizerLoader)
                    resolvedIsVLM = false
                    try? "✅ LLM fallback succeeded\n".append(toFile: loadLog)
                    print("✅ [MLX] LLM model loaded (VLM fallback): \(actualPath)")
                } catch {
                    try? "❌ Both VLM and LLM factories failed: \(error)\n".append(toFile: loadLog)
                    print("❌ [MLX] Failed to load model with both factories: \(error)")
                    return nil
                }
            }
        } else {
            do {
                try? "Attempting LLM load...\n".append(toFile: loadLog)
                container = try await LLMModelFactory.shared.loadContainer(from: loadDirectory, using: tokenizerLoader)
                resolvedIsVLM = false
                try? "✅ LLM load succeeded\n".append(toFile: loadLog)
                print("✅ [MLX] LLM model loaded: \(actualPath)")
            } catch {
                try? "⚠️ LLM failed: \(error)\nTrying VLM fallback...\n".append(toFile: loadLog)
                print("⚠️ [MLX] LLM load failed, trying VLM fallback: \(error)")
                do {
                    container = try await VLMModelFactory.shared.loadContainer(from: loadDirectory, using: tokenizerLoader)
                    resolvedIsVLM = true
                    try? "✅ VLM fallback succeeded\n".append(toFile: loadLog)
                    print("✅ [MLX] VLM model loaded (LLM fallback): \(actualPath)")
                } catch {
                    try? "❌ Both LLM and VLM factories failed: \(error)\n".append(toFile: loadLog)
                    print("❌ [MLX] Failed to load model with both factories: \(error)")
                    return nil
                }
            }
        }

        // Publish to shared cache under the lock. Compute the cache key from
        // the FINAL resolved on-disk path (after the bundle-fallback rewrite
        // and after resolving symlinks). Without this, a load that fell back
        // to the bundled model still got registered under the *caller's*
        // original missing path — a subsequent caller asking for the bundle
        // path directly would miss the cache and load a second container.
        // Also store under the original `cacheKey` so the slot we claimed at
        // `sharedModelLoadTasks[cacheKey]` resolves correctly (matters when
        // two callers race on the same caller-side path).
        if let loaded = container {
            let canonicalKey = URL(fileURLWithPath: actualPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            LLM.withModelCacheLock {
                LLM.sharedModelCache[cacheKey] = loaded
                LLM.sharedModelIsVLM[cacheKey] = resolvedIsVLM
                if canonicalKey != cacheKey {
                    LLM.sharedModelCache[canonicalKey] = loaded
                    LLM.sharedModelIsVLM[canonicalKey] = resolvedIsVLM
                }
            }
        }

        // Cleanup temporaries + memory snapshot.
        Memory.clearCache()
        let snap = Memory.snapshot()
        print("📊 [MLX mem] post-load active=\(snap.activeMemory / 1024 / 1024)MB peak=\(snap.peakMemory / 1024 / 1024)MB cache=\(snap.cacheMemory / 1024 / 1024)MB")

        return container
        #endif
    }


    deinit {
        cleanup()
    }

    // Explicit cleanup method for more control
    public func cleanup() {
        shouldContinuePredicting = false
        currentGenerationTask?.cancel()
        currentGenerationTask = nil

        // Release instance reference but keep shared cache intact
        // Other Bot instances may still be using the same model container
        modelContainer = nil

        // Only clear GPU cache if no other instance is using any model
        if LLM.sharedModelCache.isEmpty {
            LLM.clearGPUCache()
        }

        self.output = ""
        self.history.removeAll()

        // DON'T clear template or preprocess!
        // These are needed for stop sequence detection even after cleanup
        print("🧹 Cleanup complete - template and preprocess preserved")
    }

    /// Clear the shared model cache and release GPU memory (call when switching models).
    /// Also nils the modelContainer on this instance so ARC releases the weights immediately.
    public static func clearSharedModelCache() {
        sharedModelCache.removeAll()
        sharedModelLoadTasks.removeAll()
        sharedModelIsVLM.removeAll()
        clearGPUCache()
        print("🧹 Shared model cache cleared, GPU cache cleared")
    }

    /// Release this instance's model container immediately (without full cleanup).
    /// Call before loading a different model to ensure the old weights are freed from GPU memory.
    public func releaseModelContainer() {
        modelContainer = nil
        modelLoadTask = nil
        modelLoadError = nil
        LLM.clearGPUCache()
        print("🧹 Model container released from LLM instance")
    }

    public convenience init(
        from url: URL,
        stopSequence: String? = nil,
        history: [Chat] = [],
        seed: UInt32 = .random(in: .min ... .max),
        topK: Int32 = 40,
        topP: Float = 0.95,
        temp: Float = 0.8,
        historyLimit: Int = 8,
        maxTokenCount: Int32 = 2048
    ) {
        self.init(
            from: url.path,
            stopSequence: stopSequence,
            history: history,
            seed: seed,
            topK: topK,
            topP: topP,
            temp: temp,
            historyLimit: historyLimit,
            maxTokenCount: maxTokenCount
        )
    }

    public convenience init(
        from huggingFaceModel: HuggingFaceModel,
        to url: URL = .documentsDirectory,
        as name: String? = nil,
        history: [Chat] = [],
        seed: UInt32 = .random(in: .min ... .max),
        topK: Int32 = 40,
        topP: Float = 0.95,
        temp: Float = 0.8,
        historyLimit: Int = 8,
        maxTokenCount: Int32 = 2048,
        updateProgress: @escaping (Double) -> Void = { print(String(format: "downloaded(%.2f%%)", $0 * 100)) }
    ) async throws {
        let url = try await huggingFaceModel.download(to: url, as: name) { progress in
            Task { await MainActor.run { updateProgress(progress) } }
        }
        self.init(
            from: url,
            template: huggingFaceModel.template,
            history: history,
            seed: seed,
            topK: topK,
            topP: topP,
            temp: temp,
            historyLimit: historyLimit,
            maxTokenCount: maxTokenCount
        )
        self.updateProgress = updateProgress
    }

    public convenience init(
        from url: URL,
        template: Template,
        history: [Chat] = [],
        seed: UInt32 = .random(in: .min ... .max),
        topK: Int32 = 40,
        topP: Float = 0.95,
        temp: Float = 0.8,
        historyLimit: Int = 8,
        maxTokenCount: Int32 = 2048
    ) {
        self.init(
            from: url.path,
            stopSequence: template.stopSequence,
            history: history,
            seed: seed,
            topK: topK,
            topP: topP,
            temp: temp,
            historyLimit: historyLimit,
            maxTokenCount: maxTokenCount
        )
        self.preprocess = template.preprocess
        self.template = template
    }

    // MARK: - Generation Control

    private let stopLock = NSLock()
    private var _shouldContinuePredicting = false
    private var shouldContinuePredicting: Bool {
        get {
            stopLock.lock()
            defer { stopLock.unlock() }
            return _shouldContinuePredicting
        }
        set {
            stopLock.lock()
            defer { stopLock.unlock() }
            _shouldContinuePredicting = newValue
        }
    }

    private var currentGenerationTask: Task<Void, Never>?

    public func stop() {
        shouldContinuePredicting = false
        currentGenerationTask?.cancel()
        currentGenerationTask = nil
    }

    // MARK: - Repetition Detection

    private(set) var recentTokens: [String] = []
    private(set) var recentPhrases: [String] = []
    private(set) var recentOutput: String = ""
    private let maxRecentTokens = 200
    private let maxRecentPhrases = 50
    private let maxRecentOutput = 5000
    private let repetitionThreshold = 4
    private let phraseLength = 6
    private(set) var isGeneratingToolCall = false
    private(set) var totalTokensGenerated = 0
    private(set) var shebangCount = 0

    open func recoverFromLengthy(_ input: borrowing String, to output: borrowing AsyncStream<String>.Continuation) {
        output.yield("tl;dr")
    }

    /// Returns true if a string consists of only a single character repeated (separator/divider lines).
    func isSeparatorLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstChar = trimmed.first!
        return trimmed.allSatisfy { $0 == firstChar }
    }

    func detectRepetition() -> Bool {
        guard recentTokens.count >= 30 else { return false }
        guard recentTokens.count >= phraseLength else { return false }

        // === CRITICAL CHECK: Repeated tool call blocks ===
        if recentOutput.count >= 100 {
            let toolMarker = "{\"tool\""
            var markerCount = 0
            var searchPos = recentOutput.startIndex
            while let range = recentOutput.range(of: toolMarker, range: searchPos..<recentOutput.endIndex) {
                markerCount += 1
                searchPos = range.upperBound
            }
            if markerCount >= 2 {
                print("🔴 [REPETITION] Repeated tool call blocks detected (\(markerCount) instances of '{\"tool\"')")
                return true
            }
        }

        // === CRITICAL CHECK: Multiple shebang lines ===
        if shebangCount >= 3 {
            print("🔴 [REPETITION] Multiple shebang lines detected (\(shebangCount) instances of '#!/')")
            return true
        }

        // === CRITICAL CHECK: Tool call JSON + code fences ===
        if isGeneratingToolCall && recentOutput.count >= 500 {
            var fenceCount = 0
            var searchPos = recentOutput.startIndex
            while let range = recentOutput.range(of: "```", range: searchPos..<recentOutput.endIndex) {
                fenceCount += 1
                searchPos = range.upperBound
            }
            if fenceCount >= 2 {
                print("🔴 [REPETITION] Tool call JSON + \(fenceCount) code fences — model is format-thrashing in a loop")
                return true
            }
        }

        // === CRITICAL CHECK: Large-block repetition ===
        if recentOutput.count >= 600 {
            for substringLength in [200, 400] {
                if recentOutput.count >= substringLength * 3 {
                    let lastChunk = String(recentOutput.suffix(substringLength))
                    if isSeparatorLine(lastChunk) { continue }
                    let searchRange = String(recentOutput.suffix(substringLength * 3).prefix(substringLength * 2))
                    if searchRange.contains(lastChunk) {
                        print("🔴 [REPETITION] Large-block repetition detected: \(substringLength)-char block repeated")
                        return true
                    }
                }
            }
        }

        let isLongGeneration = totalTokensGenerated >= 400
        let useRelaxedThresholds = isGeneratingToolCall && !isLongGeneration

        if isLongGeneration && isGeneratingToolCall {
            if totalTokensGenerated == 400 {
                print("🔧 [REPETITION] 400+ tokens in tool call generation — reverting to strict thresholds")
            }
        }

        let lastPhrase = recentTokens.suffix(phraseLength).joined()
        let trimmedPhrase = lastPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmptyPhrase = trimmedPhrase.isEmpty

        if isSeparatorLine(trimmedPhrase) { return false }

        let thresholdForThisPhrase: Int
        if useRelaxedThresholds {
            thresholdForThisPhrase = isEmptyPhrase ? 25 : 15
        } else {
            thresholdForThisPhrase = isEmptyPhrase ? 15 : 8
        }

        var repetitionCount = 0
        for phrase in recentPhrases {
            if phrase == lastPhrase {
                repetitionCount += 1
                if repetitionCount >= thresholdForThisPhrase {
                    if isEmptyPhrase {
                        print("Whitespace/empty repetition detected: repeated \(repetitionCount + 1) times")
                    } else {
                        print("Repetition detected: '\(lastPhrase)' repeated \(repetitionCount + 1) times")
                    }
                    return true
                }
            }
        }

        // Check for immediate repetition pattern
        let immediateRepeatCount = useRelaxedThresholds ? 5 : 4
        if recentTokens.count >= phraseLength * immediateRepeatCount {
            let recentWords = Array(recentTokens.suffix(phraseLength * immediateRepeatCount))
            var allMatch = true
            let firstPattern = recentWords.prefix(phraseLength).joined()
            for i in 1..<immediateRepeatCount {
                let start = phraseLength * i
                let pattern = Array(recentWords[start..<(start + phraseLength)]).joined()
                if pattern != firstPattern {
                    allMatch = false
                    break
                }
            }
            if allMatch {
                if !isSeparatorLine(firstPattern) {
                    print("Immediate repetition detected: '\(firstPattern)' repeated \(immediateRepeatCount) times")
                    return true
                }
            }
        }

        // Check for single token repetition
        if recentTokens.count >= 20 {
            let lastToken = recentTokens.last!
            if lastToken.count > 1 && !isSeparatorLine(lastToken) {
                let lastTwentyTokens = recentTokens.suffix(20)
                let sameTokenCount = lastTwentyTokens.filter { $0 == lastToken }.count
                if sameTokenCount >= 18 {
                    print("Single token repetition detected: '\(lastToken)' repeated \(sameTokenCount) times in last 20 tokens")
                    return true
                }
            }
        }

        // Check for longer pattern repetition (15-25 tokens)
        let longPatternRepeatCount = useRelaxedThresholds ? 5 : 4
        if recentTokens.count >= 75 {
            for patternLength in [15, 20, 25] {
                if recentTokens.count >= patternLength * longPatternRepeatCount {
                    var allMatch = true
                    let basePattern = Array(recentTokens.suffix(patternLength))
                    for i in 1..<longPatternRepeatCount {
                        let offset = patternLength * (i + 1)
                        let comparePattern = Array(recentTokens.suffix(offset).prefix(patternLength))
                        if basePattern != comparePattern {
                            allMatch = false
                            break
                        }
                    }
                    if allMatch {
                        let joined = basePattern.joined()
                        if !isSeparatorLine(joined) {
                            print("Long pattern repetition detected: \(patternLength) tokens repeating \(longPatternRepeatCount) times")
                            return true
                        }
                    }
                }
            }
        }

        // Check for character-level repetition
        if recentOutput.count >= 200 {
            let substringLengths: [Int] = useRelaxedThresholds ? [60] : [20, 40, 60]
            let charRepeatThreshold = useRelaxedThresholds ? 5 : 3

            for substringLength in substringLengths {
                if recentOutput.count >= substringLength * (charRepeatThreshold + 1) {
                    let lastChunk = String(recentOutput.suffix(substringLength))
                    if isSeparatorLine(lastChunk) { continue }
                    let searchRange = String(recentOutput.suffix(substringLength * (charRepeatThreshold + 1)).prefix(substringLength * charRepeatThreshold))
                    var count = 0
                    var searchStart = searchRange.startIndex
                    while let range = searchRange.range(of: lastChunk, range: searchStart..<searchRange.endIndex) {
                        count += 1
                        searchStart = range.upperBound
                        if count >= charRepeatThreshold {
                            print("Character-level repetition detected: '\(lastChunk.prefix(30))...' repeated \(count + 1) times")
                            return true
                        }
                    }
                }
            }
        }

        // Check for alternating pattern
        let alternatingLength = useRelaxedThresholds ? 24 : 16
        if recentTokens.count >= alternatingLength {
            let lastTokens = Array(recentTokens.suffix(alternatingLength))
            let token0 = lastTokens[0]
            let token1 = lastTokens[1]

            if token0 != token1 && !(isSeparatorLine(token0) && isSeparatorLine(token1)) {
                var isAlternating = true
                var idx = 0
                while idx < alternatingLength {
                    let expectedToken = (idx % 2 == 0) ? token0 : token1
                    if lastTokens[idx] != expectedToken {
                        isAlternating = false
                        break
                    }
                    idx += 1
                }
                if isAlternating {
                    print("Alternating pattern detected: '\(token0)' and '\(token1)' alternating \(alternatingLength / 2) times")
                    return true
                }
            }
        }

        return false
    }

    func updateRepetitionTracking(_ token: String) {
        totalTokensGenerated += 1

        recentTokens.append(token)
        if recentTokens.count > maxRecentTokens {
            recentTokens.removeFirst()
        }

        recentOutput += token
        if recentOutput.count > maxRecentOutput {
            recentOutput = String(recentOutput.suffix(maxRecentOutput))
        }

        if !isGeneratingToolCall && recentOutput.count > 15 {
            if recentOutput.contains("\"tool\"") && (recentOutput.contains("\"content\"") || recentOutput.contains("\"tool_calls\"")) {
                isGeneratingToolCall = true
                print("🔧 [REPETITION] Detected tool call JSON in output — raising repetition thresholds")
            }
        }

        if token.contains("#!/") {
            shebangCount += 1
        } else if recentOutput.count >= 3 {
            let tail = String(recentOutput.suffix(3))
            if tail == "#!/" && shebangCount == 0 {
                shebangCount += 1
            } else if tail.hasSuffix("#!/") {
                shebangCount += 1
            }
        }

        if recentTokens.count >= phraseLength {
            let phrase = recentTokens.suffix(phraseLength).joined()
            recentPhrases.append(phrase)
            if recentPhrases.count > maxRecentPhrases {
                recentPhrases.removeFirst()
            }
        }
    }

    func clearRepetitionTracking() {
        recentTokens.removeAll()
        recentPhrases.removeAll()
        recentOutput = ""
        isGeneratingToolCall = false
        totalTokensGenerated = 0
        shebangCount = 0
    }

    // MARK: - Output Cleaning

    func cleanOutput(_ text: String) -> String {
        var cleaned = text
        let originalLength = text.count

        if let template = template {
            // An affix that is nothing but whitespace is not a marker. Llama's
            // bot prefix is a single space; stripping it everywhere deleted
            // every space in the reply ("Helloworld").
            for affix in [template.system.prefix, template.system.suffix,
                          template.user.prefix, template.user.suffix,
                          template.bot.prefix, template.bot.suffix,
                          template.prefix]
            where !affix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cleaned = cleaned.replacingOccurrences(of: affix, with: "")
            }
        }

        cleaned = cleaned
            .replacingOccurrences(of: "<start_of_turn>", with: "")
            .replacingOccurrences(of: "<end_of_turn>", with: "")
            .replacingOccurrences(of: "<bos>", with: "")
            .replacingOccurrences(of: "<eos>", with: "")
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .replacingOccurrences(of: "<|im_start|>", with: "")
            .replacingOccurrences(of: "<|endoftext|>", with: "")

        if cleaned.count != originalLength {
            print("🧹 [CLEAN] Removed \(originalLength - cleaned.count) chars: '\(text)' -> '\(cleaned)'")
        }

        return cleaned
    }

    // MARK: - MLX Generation Core

    /// Process a token string from MLX generation: check stop sequences, repetition, clean output
    /// Returns false if generation should stop
    func processToken(_ tokenStr: String, to output: AsyncStream<String>.Continuation) -> Bool {
        // Track token for repetition detection
        updateRepetitionTracking(tokenStr)

        // Check for repetitive patterns — stop generation but never replace
        // in-progress output with the prompt guide (the final check after
        // generation handles that). Replacing mid-stream causes the prompt
        // guide to appear even when the model already produced useful text.
        if detectRepetition() {
            print("🔴 [REPETITION] Detected - recentOutput length: \(recentOutput.count)")
            return false
        }

        // Check for stop sequence on RAW token string BEFORE cleaning
        // (cleanOutput strips template tokens like <end_of_turn> / <|im_end|> which ARE the stop sequences)
        if let stopSeq = stopSequence, !stopSeq.isEmpty {
            if tokenStr.contains(stopSeq) {
                if let range = tokenStr.range(of: stopSeq) {
                    let before = String(tokenStr[..<range.lowerBound])
                    let cleanedBefore = cleanOutput(before)
                    if !cleanedBefore.isEmpty {
                        output.yield(cleanedBefore)
                    }
                }
                return false
            }
        }

        // Clean template tokens from output
        let word = cleanOutput(tokenStr)

        if !word.isEmpty {
            output.yield(word)
        }
        return true
    }

    /// Generate a response using the MLX model
    func getResponse(from input: String) -> AsyncStream<String> {
        // Capture all needed values upfront on the current actor to avoid data races
        let modelLoadTask = self.modelLoadTask
        let userInput = self.input
        let systemPrompt = self.template?.systemPrompt
        let history = self.history
        let historyLimit = self.historyLimit
        let temp = self.temp
        let topP = self.topP
        let repeatPenalty = self.repeatPenalty
        let maxTokens = self.maxTokenCount

        self.shouldContinuePredicting = true
        self.clearRepetitionTracking()

        #if SCREENSHOT_BUILD
        return AsyncStream { $0.finish() }
        #else
        return AsyncStream { continuation in
            Task { [weak self] in
                // Wait for model loading to complete before accessing the container
                if let modelLoadTask = modelLoadTask {
                    await modelLoadTask.value
                }

                guard let container = self?.modelContainer else {
                    print("❌ [MLX getResponse] Model container is nil after awaiting load")
                    continuation.yield("Error: Model not loaded. Please ensure model files are present.")
                    continuation.finish()
                    return
                }

                LLM.isGenerating = true
                let memBefore = Memory.snapshot()
                print("📊 [MLX mem] pre-gen  active=\(memBefore.activeMemory / 1024 / 1024)MB peak=\(memBefore.peakMemory / 1024 / 1024)MB cache=\(memBefore.cacheMemory / 1024 / 1024)MB")
                do {
                    // Build chat messages using MLXLMCommon.Chat.Message
                    var chatMessages: [MLXLMCommon.Chat.Message] = []

                    if let systemPrompt = systemPrompt {
                        chatMessages.append(.system(systemPrompt))
                    }

                    // Add conversation history
                    let limitedHistory = history.count > historyLimit
                        ? Array(history.suffix(historyLimit))
                        : history

                    // Sanitize first, then enforce a hard CHARACTER budget on
                    // top of the message-count cap. `historyLimit` only counts
                    // turns — a single Mac-synthetic tool-prompt turn could
                    // bloat past activation memory on iPhone 15 Pro. Drop the
                    // oldest turns until total chars fit the budget.
                    #if os(iOS)
                    // ~2 K tokens. The KV cache during generation scales linearly
                    // with context length: at 4 bytes/element × 2 (K+V) × 24 layers
                    // × 4 KV heads × 256 head_dim per token ≈ 100 KB/token. For
                    // 2 K tokens that's ~200 MB of KV cache on top of the 3.3 GB
                    // model weights, leaving ~500 MB of headroom under iOS's
                    // ~4 GB per-app highwater limit. 32 K chars (~8 K tokens)
                    // was too aggressive and drove the app into jetsam.
                    let totalCharBudget = 8_000
                    #else
                    let totalCharBudget = 256_000 // ~64K tokens on Mac
                    #endif

                    var sanitized: [(role: Role, content: String)] = []
                    sanitized.reserveCapacity(limitedHistory.count)
                    for chat in limitedHistory {
                        let cleaned = LLM.sanitizeHistoryContent(chat.content)
                        guard !cleaned.isEmpty else { continue }
                        sanitized.append((chat.role, cleaned))
                    }

                    // Current user input is non-negotiable — reserve its budget
                    // first, then trim the oldest history until we fit.
                    var remaining = totalCharBudget - userInput.count
                    if remaining < 0 { remaining = 0 }
                    while sanitized.reduce(0, { $0 + $1.content.count }) > remaining,
                          !sanitized.isEmpty {
                        let dropped = sanitized.removeFirst()
                        print("⚠️ [MLX] dropped oldest \(dropped.role) turn (\(dropped.content.count) chars) to fit context budget")
                    }

                    for entry in sanitized {
                        if entry.role == .user {
                            chatMessages.append(.user(entry.content))
                        } else {
                            chatMessages.append(.assistant(entry.content))
                        }
                    }

                    // Add current user input
                    chatMessages.append(.user(userInput))

                    // Final safety: never call processor.prepare with an empty
                    // chat — VLM processors can trap on it.
                    guard !chatMessages.isEmpty else {
                        continuation.yield("Error: empty chat history")
                        continuation.finish()
                        LLM.isGenerating = false
                        return
                    }

                    let generateConfig = GenerateParameters(
                        temperature: temp,
                        topP: topP,
                        repetitionPenalty: repeatPenalty
                    )

                    // Prepare input and generate inside container.perform.
                    // `Chat.Message` isn't declared Sendable upstream — wrap
                    // in a SendableBox so the @Sendable `container.perform`
                    // closure can capture the array without Swift 6 errors.
                    let chatMessagesBox = LLM.SendableBox(value: chatMessages)
                    let weakSelf = self
                    let _ = try await container.perform { context in
                        let mlxUserInput = UserInput(chat: chatMessagesBox.value)
                        let mlxInput = try await context.processor.prepare(input: mlxUserInput)

                        var tokenCount = 0
                        let stream = try MLXLMCommon.generate(
                            input: mlxInput,
                            cache: nil,
                            parameters: generateConfig,
                            context: context
                        )
                        for await generation in stream {
                            guard weakSelf?.shouldContinuePredicting == true && !Task.isCancelled else {
                                break
                            }
                            if let text = generation.chunk, !text.isEmpty {
                                if let strongSelf = weakSelf {
                                    if !strongSelf.processToken(text, to: continuation) {
                                        break
                                    }
                                } else {
                                    break
                                }
                            }
                            tokenCount += 1
                            if tokenCount >= maxTokens {
                                break
                            }
                        }
                    }

                } catch {
                    if !Task.isCancelled {
                        print("❌ [MLX getResponse] Error: \(error)")
                        continuation.yield("Error: \(error.localizedDescription)")
                    }
                }

                LLM.isGenerating = false
                let memAfter = Memory.snapshot()
                print("📊 [MLX mem] post-gen active=\(memAfter.activeMemory / 1024 / 1024)MB peak=\(memAfter.peakMemory / 1024 / 1024)MB cache=\(memAfter.cacheMemory / 1024 / 1024)MB")
                // Release activation/KV-cache memory after generation — keeps GPU footprint low
                Memory.clearCache()
                continuation.finish()
            }
        }
        #endif
    }

    private var input: String = ""
    private(set) var isAvailable = true

    internal func getPromptGuide(for userInput: String) -> String {
        let cleanInput = userInput
            .replacingOccurrences(of: "<start_of_turn>", with: "")
            .replacingOccurrences(of: "<end_of_turn>", with: "")
            .replacingOccurrences(of: "<|im_start|>", with: "")
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var guide = "I need more context to provide a helpful response.\n\n"
        guide += "**Here's how to get better results:**\n\n"
        guide += "**Be Specific**: Instead of \"\(cleanInput)\", try:\n"
        guide += "• \"Can you explain [topic] in simple terms?\"\n"
        guide += "• \"Write a [type of content] about [subject]\"\n"
        guide += "• \"Help me understand [concept]\"\n\n"
        guide += "**Provide Context**: Give me details about what you need:\n"
        guide += "• What you're trying to accomplish\n"
        guide += "• Any relevant background information\n"
        guide += "• The format or style you prefer\n\n"
        guide += "**Ask Complete Questions**: Frame your request clearly:\n"
        guide += "• \"What are the main causes of [topic]?\"\n"
        guide += "• \"How do I [accomplish task]?\"\n"
        guide += "• \"Explain the difference between [A] and [B]\"\n\n"
        guide += "Try rephrasing with more detail, and I'll be happy to help!"

        return guide
    }

    internal func isUnhelpfulOutput(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty { print("⚠️ [isUnhelpful] EMPTY"); return true }
        if trimmed.contains("[Generation stopped: Repetitive output detected]") { print("⚠️ [isUnhelpful] REPETITION TAG"); return true }
        if trimmed == "..." || trimmed == ".." || trimmed == "." { print("⚠️ [isUnhelpful] DOTS"); return true }
        if trimmed == "Thinking..." { print("⚠️ [isUnhelpful] THINKING"); return true }
        if trimmed.allSatisfy({ $0.isWhitespace || $0 == "." || $0 == "…" }) { print("⚠️ [isUnhelpful] ALL_DOTS_WHITESPACE"); return true }

        // Only flag as unhelpful if truly degenerate (1-2 random chars).
        // Short but meaningful responses like "Yes", "No", "OK", emojis are fine.
        // "No" and "OK" are answers; a lone character or two symbols are not.
        let isTooShort = trimmed.count < 2
            || (trimmed.count < 3 && !trimmed.contains(where: { $0.isLetter || $0.isNumber }))
        if isTooShort && !trimmed.contains("`") && !trimmed.contains("#") && !trimmed.unicodeScalars.contains(where: { $0.properties.isEmoji }) {
            print("⚠️ [isUnhelpful] SHORT(\(trimmed.count)): '\(trimmed)'")
            return true
        }

        print("✅ [isUnhelpful] FALSE - len=\(trimmed.count), preview='\(trimmed.prefix(80))'")
        return false
    }

    @InferenceActor
    public func getCompletion(from input: borrowing String) async -> String {
        guard isAvailable else { fatalError("LLM is being used") }
        isAvailable = false
        let response = getResponse(from: input)
        var output = ""
        for await responseDelta in response {
            output += responseDelta
        }
        isAvailable = true
        return output
    }

    @InferenceActor
    public func respond(to input: String, with makeOutputFrom: @escaping (AsyncStream<String>) async -> String) async {
        let debugPath = NSHomeDirectory() + "/ari_respond_debug.log"
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try? "\(timestamp) respond(to:with:) ENTERED, isAvailable=\(isAvailable), modelContainer=\(modelContainer == nil ? "nil" : "set"), input=\(input.prefix(40))\n".write(toFile: debugPath, atomically: true, encoding: .utf8)
        guard isAvailable else {
            try? "\(timestamp) respond(to:with:) EARLY RETURN - isAvailable is false!\n".append(toFile: debugPath)
            return
        }
        isAvailable = false
        self.input = input

        let limitedHistory = history.count > historyLimit ? Array(history.suffix(historyLimit)) : history
        print("🔍 [RESPOND] Total history: \(history.count), using: \(limitedHistory.count) (limit: \(historyLimit))")

        let processedInput = preprocess(input, limitedHistory)
        let response = getResponse(from: processedInput)
        var output = await makeOutputFrom(response)

        let dp = NSHomeDirectory() + "/ari_respond_debug.log"
        try? "RAW output from makeOutputFrom: '\(output.prefix(200))'\n".append(toFile: dp)

        // Final aggressive cleaning
        output = cleanOutput(output)
        try? "After cleanOutput: '\(output.prefix(200))'\n".append(toFile: dp)
        output = removeThinkText(from: output, isFinal: true)
        try? "After removeThinkText: '\(output.prefix(200))'\n".append(toFile: dp)
        print("🔍 [RESPOND] After final cleaning - length: \(output.count), content: '\(output.prefix(100))...'")

        if isUnhelpfulOutput(output) {
            try? "isUnhelpfulOutput=TRUE → replacing with prompt guide\n".append(toFile: dp)
            print("✅ [RESPOND] Output is unhelpful, replacing with prompt guide for input: '\(input)'")
            output = getPromptGuide(for: input)
        } else {
            print("✅ [RESPOND] Output is acceptable")
            // Sanitize before persisting — `input` may have been prepended
            // with the macOS Code Session tool-definitions prompt. Storing
            // the clean version keeps history small and avoids re-feeding
            // the synthetic prompt to local models on other devices when
            // the conversation syncs.
            history += [Chat(role: .user, content: LLM.sanitizeHistoryContent(input)),
                        Chat(role: .bot, content: output)]
        }
        let historyCount = history.count
        if historyLimit < historyCount {
            history.removeFirst(min(2, historyCount))
        }

        self.output = output
        print("📤 [RESPOND] Published cleaned output to Bot (\(output.count) chars)")

        postprocess(output)
        isAvailable = true
    }

    // MARK: - Vision Respond (iOS)

    #if os(iOS)
    open func respond(to input: String, with image: UIImage? = nil) async {
        var processedInput = input
        var imageData: Data? = nil

        if let image = image {
            if isVLM {
                let targetSize = getVisionTargetSize()
                let resizedImage = resizeImage(image, to: targetSize)
                let compressionQuality: CGFloat = 0.7
                if let data = resizedImage?.jpegData(compressionQuality: compressionQuality) {
                    imageData = data
                    processedInput = input
                    print("📷 Processing image for MLX VLM model")
                    print("📷 Image size: \(targetSize)")
                    self.recentTokens.removeAll()
                    self.recentPhrases.removeAll()
                }
            } else {
                processedInput = "[Note: This model doesn't support images. Use a VLM model for image understanding.]\n\(input)"
            }
        }

        if let imageData = imageData {
            await respondWithImage(to: processedInput, imageData: imageData)
        } else {
            await respond(to: processedInput) { [self] response in
                await setOutput(to: "")
                var rawOutput = ""
                for await responseDelta in response {
                    update(responseDelta)
                    rawOutput += responseDelta
                    await setOutput(to: rawOutput)
                }
                update(nil)
                let cleanedOutput = removeThinkText(from: rawOutput, isFinal: true)
                let trimmedOutput = cleanedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalOutput = trimmedOutput.isEmpty ? "..." : trimmedOutput
                await setOutput(to: finalOutput)
                return finalOutput
            }
        }
    }

    func resizeImage(_ image: UIImage, to size: CGSize) -> UIImage? {
        let aspectRatio = image.size.width / image.size.height
        var newSize = size

        if aspectRatio > 1 {
            newSize.height = size.width / aspectRatio
        } else {
            newSize.width = size.height * aspectRatio
        }

        UIGraphicsBeginImageContextWithOptions(newSize, true, 1.0)
        defer { UIGraphicsEndImageContext() }

        UIColor.white.setFill()
        UIRectFill(CGRect(origin: .zero, size: newSize))

        let drawRect = CGRect(x: 0, y: 0, width: newSize.width, height: newSize.height)
        image.draw(in: drawRect)

        return UIGraphicsGetImageFromCurrentImageContext()
    }
    #endif

    // MARK: - Vision Respond (macOS)

    #if os(macOS)
    open func respond(to input: String, with image: NSImage? = nil) async {
        var processedInput = input
        var imageData: Data? = nil

        if let image = image {
            if isVLM {
                let targetSize = getVisionTargetSize()
                let resizedImage = resizeImage(image, to: targetSize)

                if let tiffData = resizedImage?.tiffRepresentation,
                   let bitmap = NSBitmapImageRep(data: tiffData),
                   let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) {
                    imageData = data
                    processedInput = input
                    print("📷 Processing image for MLX VLM model")
                    print("📷 Image size: \(targetSize)")
                    self.recentTokens.removeAll()
                    self.recentPhrases.removeAll()
                }
            } else {
                processedInput = "[Note: This model doesn't support images. Use a VLM model for image understanding.]\n\(input)"
            }
        }

        if let imageData = imageData {
            await respondWithImage(to: processedInput, imageData: imageData)
        } else {
            await respond(to: processedInput) { [self] response in
                await setOutput(to: "")
                var rawOutput = ""
                for await responseDelta in response {
                    update(responseDelta)
                    rawOutput += responseDelta
                    await setOutput(to: rawOutput)
                }
                update(nil)
                let cleanedOutput = removeThinkText(from: rawOutput, isFinal: true)
                let trimmedOutput = cleanedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalOutput = trimmedOutput.isEmpty ? "..." : trimmedOutput
                await setOutput(to: finalOutput)
                return finalOutput
            }
        }
    }

    private func resizeImage(_ image: NSImage, to size: CGSize) -> NSImage? {
        let newImage = NSImage(size: size)
        newImage.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()

        let aspectRatio = image.size.width / image.size.height
        var drawRect = NSRect(origin: .zero, size: size)

        if aspectRatio > 1 {
            drawRect.size.height = size.width / aspectRatio
            drawRect.origin.y = (size.height - drawRect.size.height) / 2
        } else {
            drawRect.size.width = size.height * aspectRatio
            drawRect.origin.x = (size.width - drawRect.size.width) / 2
        }

        image.draw(in: drawRect, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0)
        newImage.unlockFocus()

        return newImage
    }
    #endif

    // MARK: - Vision Support (MLX VLM)

    /// Get the target image size for the current VLM model
    func getVisionTargetSize() -> CGSize {
        let mn = modelPath.lowercased()
        if mn.contains("gemma") {
            return CGSize(width: 896, height: 896)
        } else if mn.contains("qwen2.5-vl") || mn.contains("qwen2-vl") {
            return CGSize(width: 448, height: 448)
        } else if mn.contains("smolvlm") {
            return CGSize(width: 384, height: 384)
        } else {
            return CGSize(width: 512, height: 512)
        }
    }

    /// Respond to a prompt with an attached image using MLX VLM
    private func respondWithImage(to input: String, imageData: Data) async {
        guard !Task.isCancelled else { return }

        // Wait for model loading to complete
        if let modelLoadTask = modelLoadTask {
            await modelLoadTask.value
        }

        guard let container = self.modelContainer, isVLM else {
            let modelName = URL(fileURLWithPath: modelPath).lastPathComponent
            let guidance = """
            **Vision not available for \(modelName)**

            This model does not support images. To use vision:

            1. Go to **Settings → Model Management**
            2. Download a VLM (Vision Language Model) such as:
               • Qwen2.5-VL-3B-Instruct-4bit
               • SmolVLM-500M-Instruct-bf16
            3. Select the VLM model for your conversation

            VLM models bundle their vision encoder — no separate mmproj file needed!
            """
            await setOutput(to: guidance)
            return
        }

        shouldContinuePredicting = true
        clearRepetitionTracking()

        nonisolated(unsafe) var generatedOutput = ""

        #if !SCREENSHOT_BUILD
        do {
            // Build chat messages with image for VLM
            guard let ciImage = CIImage(data: imageData) else {
                generatedOutput = "Error: Could not create image from provided data"
                await setOutput(to: generatedOutput)
                return
            }

            var chatMessages: [MLXLMCommon.Chat.Message] = []

            if let systemPrompt = template?.systemPrompt {
                chatMessages.append(.system(systemPrompt))
            }
            chatMessages.append(.user(input, images: [.ciImage(ciImage)]))

            let generateConfig = GenerateParameters(
                temperature: temp,
                topP: topP,
                repetitionPenalty: repeatPenalty
            )

            // Prepare VLM input and generate inside container.perform.
            // Wrap in SendableBox so the @Sendable closure can capture the
            // non-Sendable `[Chat.Message]` without Swift 6 errors.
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
                    guard self.shouldContinuePredicting && !Task.isCancelled else {
                        break
                    }

                    if let newText = generation.chunk, !newText.isEmpty {
                        self.updateRepetitionTracking(newText)
                        if self.detectRepetition() {
                            print("📷 Stopping due to repetition")
                            break
                        }

                        if let stopSeq = self.stopSequence, newText.contains(stopSeq) {
                            if let range = newText.range(of: stopSeq) {
                                let before = String(newText[..<range.lowerBound])
                                if !before.isEmpty {
                                    generatedOutput += before
                                }
                            }
                            break
                        }

                        generatedOutput += newText
                        let snapshot = generatedOutput
                        Task { @MainActor in
                            self.update(newText)
                            self.output = snapshot
                        }
                    }

                    tokenCount += 1
                    if tokenCount >= 2048 {
                        break
                    }
                }
            }
        } catch {
            if !Task.isCancelled {
                generatedOutput = "Error: \(error.localizedDescription)"
            }
        }
        #endif

        guard !Task.isCancelled else { return }

        await MainActor.run { [self, generatedOutput] in
            update(nil)
            let cleaned = removeThinkText(from: generatedOutput, isFinal: true)
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            output = trimmed.isEmpty ? "..." : trimmed

            history.append(Chat(role: .user, content: "[Image attached] \(input)"))
            history.append(Chat(role: .bot, content: trimmed))
        }
    }

    // MARK: - Default Respond

    open func respond(to input: String) async {
        await respond(to: input) { [self] response in
            await setOutput(to: "")
            var rawOutput = ""
            for await responseDelta in response {
                update(responseDelta)
                rawOutput += responseDelta
                await setOutput(to: rawOutput)
            }
            update(nil)
            let cleanedOutput = removeThinkText(from: rawOutput, isFinal: true)
            let trimmedOutput = cleanedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalOutput = trimmedOutput.isEmpty ? "..." : trimmedOutput
            await setOutput(to: finalOutput)
            // Return the local value directly — NOT self.output — to avoid
            // a cross-actor race where the @Published property hasn't propagated yet.
            return finalOutput
        }
    }

    // MARK: - Platform Context Limits

    private static func getPlatformContextLimit() -> Int {
        #if os(macOS)
        return 20000
        #else
        if isRunningInAppIntent() {
            return 2048
        } else {
            return 4096
        }
        #endif
    }

    private static func isRunningInAppIntent() -> Bool {
        return Bundle.main.bundleIdentifier?.contains("Intents") == true ||
               Bundle.main.bundleIdentifier?.contains("SiriExtension") == true ||
               ProcessInfo.processInfo.processName.contains("Intent") ||
               ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]?.contains("Intents") == true
    }
}

// MARK: - Debug Logging Extension

private extension String {
    func append(toFile path: String) throws {
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            if let data = self.data(using: .utf8) {
                handle.write(data)
            }
            handle.closeFile()
        } else {
            try self.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Utility Extensions

extension [String] {
    mutating func scoup(_ count: Int) {
        guard 0 < count else { return }
        let firstIndex = count
        let lastIndex = count * 2
        self.removeSubrange(firstIndex..<lastIndex)
    }
}

extension Token {
    enum Kind {
        case end
        case couldBeEnd
        case normal
    }
}

// MARK: - Role

public enum Role: Codable, Sendable {
    case user
    case bot
}

// MARK: - Template

public struct Template {
    public typealias Attachment = (prefix: String, suffix: String)
    public let system: Attachment
    public let user: Attachment
    public let bot: Attachment
    public let systemPrompt: String?
    public let stopSequence: String?
    public let prefix: String
    public let shouldDropLast: Bool

    public init(
        prefix: String = "",
        system: Attachment? = nil,
        user: Attachment? = nil,
        bot: Attachment? = nil,
        stopSequence: String? = nil,
        systemPrompt: String?,
        shouldDropLast: Bool = false
    ) {
        self.system = system ?? ("", "")
        self.user = user  ?? ("", "")
        self.bot = bot ?? ("", "")
        self.stopSequence = stopSequence
        self.systemPrompt = systemPrompt
        self.prefix = prefix
        self.shouldDropLast = shouldDropLast
    }

    public var preprocess: (_ input: String, _ history: [Chat]) -> String {
        return { [self] input, history in
            var processed = prefix
            print("🔍 [PREPROCESS] Starting with prefix: '\(prefix)'")

            if let systemPrompt {
                let systemPart = "\(system.prefix)\(systemPrompt)\(system.suffix)"
                print("🔍 [PREPROCESS] Adding system prompt: '\(systemPart.prefix(80))...'")
                processed += systemPart
            } else {
                print("⚠️ [PREPROCESS] No system prompt!")
            }

            print("🔍 [PREPROCESS] History count: \(history.count)")
            for chat in history {
                if chat.role == .user {
                    processed += "\(user.prefix)\(chat.content)\(user.suffix)"
                } else {
                    processed += "\(bot.prefix)\(chat.content)\(bot.suffix)"
                }
            }
            processed += "\(user.prefix)\(input)\(user.suffix)"
            if shouldDropLast {
                processed += bot.prefix.dropLast()
            } else {
                processed += bot.prefix
            }

            print("🔍 [PREPROCESS] Final processed length: \(processed.count) chars")
            print("🔍 [PREPROCESS] First 100 chars: '\(processed.prefix(100))'")
            return processed
        }
    }

    public static func chatML(_ systemPrompt: String? = nil) -> Template {
        return Template(
            system: ("<|im_start|>system\n", "<|im_end|>\n"),
            user: ("<|im_start|>user\n", "<|im_end|>\n"),
            bot: ("<|im_start|>assistant\n", "<|im_end|>\n"),
            stopSequence: "<|im_end|>",
            systemPrompt: systemPrompt
        )
    }

    public static func alpaca(_ systemPrompt: String? = nil) -> Template {
        return Template(
            system: ("", "\n\n"),
            user: ("### Instruction:\n", "\n\n"),
            bot: ("### Response:\n", "\n\n"),
            stopSequence: "###",
            systemPrompt: systemPrompt
        )
    }

    public static func deepseek(_ systemPrompt: String? = nil) -> Template {
        return Template(
            system: ("<｜begin▁of▁sentence｜>", "\n\n"),
            user: ("User: ", "\n\n"),
            bot: ("Assistant:", "\n\n"),
            stopSequence: "<｜end▁of▁sentence｜>",
            systemPrompt: systemPrompt
        )
    }

    public static func deepseekR1(_ systemPrompt: String? = nil) -> Template {
        return Template(
            system: ("<｜begin▁of▁sentence｜>", "\n\n"),
            user: ("<｜User｜>", "\n\n"),
            bot: ("<｜Assistant｜><｜thinking｜>\n", "<｜/thinking｜>\n\n"),
            stopSequence: "<｜end▁of▁sentence｜>",
            systemPrompt: systemPrompt
        )
    }

    public static func qwen3(_ systemPrompt: String? = nil, _ thinking: Bool = false) -> Template {
        return Template(
            system: ("<|im_start|>system\n", "<|im_end|>\n"),
            user: ("<|im_start|>user\n", (thinking ? " /think" : " /no_think") + "<|im_end|>\n"),
            bot: ("<|im_start|>assistant\n", "<|im_end|>\n"),
            stopSequence: "<|im_end|>",
            systemPrompt: systemPrompt
        )
    }

    public static func qwen35(_ systemPrompt: String? = nil, _ thinking: Bool = false) -> Template {
        let defaultSystemPrompt = systemPrompt ?? "You are a helpful, friendly, and concise AI assistant."
        let botPrefix = thinking ? "<|im_start|>assistant\n" : "<|im_start|>assistant\n<think>\n</think>\n\n"
        return Template(
            system: ("<|im_start|>system\n", "<|im_end|>\n"),
            user: ("<|im_start|>user\n", "<|im_end|>\n"),
            bot: (botPrefix, "<|im_end|>\n"),
            stopSequence: "<|im_end|>",
            systemPrompt: defaultSystemPrompt
        )
    }

    public static func gemma(_ systemPrompt: String? = nil) -> Template {
        let defaultSystemPrompt = systemPrompt ?? "You are a helpful, friendly, and concise AI assistant."
        print("✅ [TEMPLATE] Creating Gemma template")
        return Template(
            prefix: "<bos>",
            system: ("<start_of_turn>system\n", "<end_of_turn>\n"),
            user: ("<start_of_turn>user\n", "<end_of_turn>\n"),
            bot: ("<start_of_turn>model\n", "<end_of_turn>\n"),
            stopSequence: "<end_of_turn>",
            systemPrompt: defaultSystemPrompt
        )
    }

    public static func llama(_ systemPrompt: String? = nil) -> Template {
        return Template(
            prefix: "[INST] ",
            system: ("<<SYS>>\n", "\n<</SYS>>\n\n"),
            user: ("", " [/INST]"),
            bot: (" ", "</s><s>[INST] "),
            stopSequence: "</s>",
            systemPrompt: systemPrompt,
            shouldDropLast: true
        )
    }

    public static let mistral = Template(
        user: ("[INST] ", " [/INST]"),
        bot: ("", "</s> "),
        stopSequence: "</s>",
        systemPrompt: nil
    )
}

// MARK: - Custom Template

public struct CustomTemplate: Codable {
    public let prefix: String
    public let systemPrefix: String
    public let systemSuffix: String
    public let userPrefix: String
    public let userSuffix: String
    public let botPrefix: String
    public let botSuffix: String
    public let stopSequence: String?
    public let systemPrompt: String?
    public let imageMarker: String?

    public init(
        prefix: String = "",
        systemPrefix: String = "",
        systemSuffix: String = "",
        userPrefix: String = "",
        userSuffix: String = "",
        botPrefix: String = "",
        botSuffix: String = "",
        stopSequence: String? = nil,
        systemPrompt: String? = nil,
        imageMarker: String? = nil
    ) {
        self.prefix = prefix
        self.systemPrefix = systemPrefix
        self.systemSuffix = systemSuffix
        self.userPrefix = userPrefix
        self.userSuffix = userSuffix
        self.botPrefix = botPrefix
        self.botSuffix = botSuffix
        self.stopSequence = stopSequence
        self.systemPrompt = systemPrompt
        self.imageMarker = imageMarker
    }
}

// MARK: - Model Sampling Params

/// Per-model sampling parameter overrides stored in UserDefaults as "ModelParams_<modelName>"
public struct ModelSamplingParams: Codable {
    public var temperature: Float?
    public var topK: Int32?
    public var topP: Float?
    public var repeatPenalty: Float?

    public init(temperature: Float? = nil, topK: Int32? = nil, topP: Float? = nil, repeatPenalty: Float? = nil) {
        self.temperature = temperature
        self.topK = topK
        self.topP = topP
        self.repeatPenalty = repeatPenalty
    }

    public func save(for modelName: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "ModelParams_\(modelName)")
        }
    }

    public static func load(for modelName: String) -> ModelSamplingParams? {
        guard let data = UserDefaults.standard.data(forKey: "ModelParams_\(modelName)") else { return nil }
        return try? JSONDecoder().decode(ModelSamplingParams.self, from: data)
    }

    public static func remove(for modelName: String) {
        UserDefaults.standard.removeObject(forKey: "ModelParams_\(modelName)")
    }
}

// MARK: - Quantization

public enum Quantization: String {
    case IQ1_S, IQ1_M
    case IQ2_XXS, IQ2_XS, IQ2_S, IQ2_M
    case Q2_K_S, Q2_K
    case IQ3_XXS, IQ3_XS, IQ3_S, IQ3_M
    case Q3_K_S, Q3_K_M, Q3_K_L
    case IQ4_XS, IQ4_NL
    case Q4_0, Q4_1, Q4_K_S, Q4_K_M
    case Q5_0, Q5_1, Q5_K_S, Q5_K_M
    case Q6_K, Q8_0
    // MLX quantization levels
    case mlx_4bit, mlx_8bit, mlx_bf16
}

// MARK: - HuggingFace Model

public enum HuggingFaceError: Error {
    case network(statusCode: Int)
    case noFilteredURL
    case urlIsNilForSomeReason
}

public struct HuggingFaceModel {
    public let name: String
    public let template: Template
    public let filterRegexPattern: String

    public init(_ name: String, template: Template, filterRegexPattern: String) {
        self.name = name
        self.template = template
        self.filterRegexPattern = filterRegexPattern
    }

    public init(_ name: String, _ quantization: Quantization = .Q4_K_M, template: Template) {
        self.name = name
        self.template = template
        self.filterRegexPattern = "(?i)\(quantization.rawValue)"
    }

    private func getDownloadURLStrings() async throws -> [String] {
        let url = URL(string: "https://huggingface.co/\(name)/tree/main")!
        let data = try await url.getData()
        let content = String(data: data, encoding: .utf8)!
        // MLX models use safetensors
        let downloadURLPattern = #"(?<=href=").*\.(safetensors|gguf)\?download=true"#
        let matches = try! downloadURLPattern.matches(in: content)
        let root = "https://huggingface.co"
        return matches.map { match in root + match }
    }

    private func getDownloadURL() async throws -> URL? {
        let urlStrings = try await getDownloadURLStrings()
        for urlString in urlStrings {
            let found = try filterRegexPattern.hasMatch(in: urlString)
            if found { return URL(string: urlString)! }
        }
        return nil
    }

    public func download(to directory: URL = .documentsDirectory, as name: String? = nil, _ updateProgress: @escaping (Double) -> Void) async throws -> URL {
        var destination: URL
        if let name {
            destination = directory.appending(path: name)
            guard !destination.exists else { updateProgress(1); return destination }
        }
        guard let downloadURL = try await getDownloadURL() else { throw HuggingFaceError.noFilteredURL }
        destination = directory.appending(path: downloadURL.lastPathComponent)
        guard !destination.exists else { return destination }
        try await downloadURL.downloadData(to: destination, updateProgress)
        return destination
    }

    public static func tinyLLaMA(_ quantization: Quantization = .Q4_K_M, _ systemPrompt: String) -> HuggingFaceModel {
        HuggingFaceModel("TheBloke/TinyLlama-1.1B-Chat-v1.0-GGUF", quantization, template: .chatML(systemPrompt))
    }
}

// MARK: - URL Extensions

extension URL {
    @backDeployed(before: iOS 16)
    public func appending(path: String) -> URL {
        appendingPathComponent(path)
    }
    @backDeployed(before: iOS 16)
    public static var documentsDirectory: URL {
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: path) }
    fileprivate func getData() async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: self)
        let statusCode = (response as! HTTPURLResponse).statusCode
        guard statusCode / 100 == 2 else { throw HuggingFaceError.network(statusCode: statusCode) }
        return data
    }
    fileprivate func downloadData(to destination: URL, _ updateProgress: @escaping (Double) -> Void) async throws {
        var observation: NSKeyValueObservation!
        let url: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: self) { url, response, error in
                if let error { return continuation.resume(throwing: error) }
                guard let url else { return continuation.resume(throwing: HuggingFaceError.urlIsNilForSomeReason) }
                let statusCode = (response as! HTTPURLResponse).statusCode
                guard statusCode / 100 == 2 else { return continuation.resume(throwing: HuggingFaceError.network(statusCode: statusCode)) }
                continuation.resume(returning: url)
            }
            observation = task.progress.observe(\.fractionCompleted) { progress, _ in
                updateProgress(progress.fractionCompleted)
            }
            task.resume()
        }
        _ = observation
        try FileManager.default.moveItem(at: url, to: destination)
    }
}

// MARK: - String Extensions

private extension String {
    func matches(in content: String) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: self)
        let range = NSRange(location: 0, length: content.utf16.count)
        let matches = pattern.matches(in: content, range: range)
        return matches.map { match in String(content[Range(match.range, in: content)!]) }
    }
    func hasMatch(in content: String) throws -> Bool {
        let pattern = try NSRegularExpression(pattern: self)
        let range = NSRange(location: 0, length: content.utf16.count)
        return pattern.firstMatch(in: content, range: range) != nil
    }
    func firstMatch(in content: String) throws -> String? {
        let pattern = try NSRegularExpression(pattern: self)
        let range = NSRange(location: 0, length: content.utf16.count)
        guard let match = pattern.firstMatch(in: content, range: range) else { return nil }
        return String(content[Range(match.range, in: content)!])
    }
}

// MARK: - Screenshot-build MLX shims
//
// Opaque stand-ins for the two MLX types that appear in `LLM`'s stored-property
// and method signatures (`ModelContainer`, `Memory`). Every real MLX *call site*
// is excluded from the screenshot build via `#if !SCREENSHOT_BUILD`, so these
// are only ever used to satisfy the type checker — never exercised at runtime.
// Entirely invisible to the shipping Ari build: `SCREENSHOT_BUILD` is defined
// only for the `AriScreenshots` target, where MLX is not linked.
#if SCREENSHOT_BUILD
final class ModelContainer {}

enum Memory {
    struct Snapshot {
        var activeMemory = 0
        var peakMemory = 0
        var cacheMemory = 0
    }
    static var cacheLimit = 0
    static func clearCache() {}
    static func snapshot() -> Snapshot { Snapshot() }
}
#endif
