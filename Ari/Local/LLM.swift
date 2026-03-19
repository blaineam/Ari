import Foundation
import llama
#if os(iOS)
import UIKit
#elseif os(macOS)
import llama.mtmd
import AppKit
#endif

public typealias Token = llama_token
public typealias Model = OpaquePointer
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
}

@globalActor public actor InferenceActor {
    static public let shared = InferenceActor()
}

open class LLM: ObservableObject {
    public var model: Model?
    public var clipModel: Model? // For vision models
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
                stopSequenceLength = 0
                return
            }
            print("✅ [TEMPLATE didSet] Setting preprocess from template")
            print("✅ [TEMPLATE didSet] Template has systemPrompt: \(template.systemPrompt != nil)")
            preprocess = template.preprocess
            if let stopSeqString = template.stopSequence?.utf8CString {
                self.stopSequence = stopSeqString
                self.stopSequenceLength = stopSeqString.count - 1
                print("✅ [TEMPLATE didSet] Set stop sequence: '\(template.stopSequence ?? "")' (length: \(self.stopSequenceLength))")
            } else {
                self.stopSequence = nil
                self.stopSequenceLength = 0
                print("⚠️ [TEMPLATE didSet] No stop sequence in template")
            }
        }
    }
    
    public var seed: UInt32
    public var topK: Int32
    public var topP: Float
    public var temp: Float
    public var repeatPenalty: Float?   // Custom repeat penalty override (nil = use model default)
    public var historyLimit: Int
    public var path: [CChar]
    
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
        // e.g., output is just "<thin" or "<think" without the closing ">"
        let trimmedForPartial = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedForPartial.isEmpty {
            return result
        }

        // Check for incomplete <think> tag at the very start of output (streaming)
        let thinkTag = "<think>"
        if trimmedForPartial.count < thinkTag.count && thinkTag.hasPrefix(trimmedForPartial) {
            // Output is just the beginning of a <think> tag — show indicator
            return thinkingIndicator
        }

        // Handle Qwen 3.5 "Thinking Process:" pattern (untagged thinking output)
        // Pattern: starts with "Thinking Process:" or "< Thinking Process:" before actual content
        if trimmedForPartial.hasPrefix("Thinking Process:") ||
           trimmedForPartial.hasPrefix("< Thinking Process:") ||
           trimmedForPartial.hasPrefix("<\nThinking Process:") ||
           trimmedForPartial.hasPrefix("**Thinking Process") {
            // Find where the actual response starts (after the thinking block)
            let responsePatterns = ["\n\n## ", "\n\n### ", "\n\n**Answer", "\n\n**Response",
                                    "\n\nHere", "\n\nChanging", "\n\nTo ", "\n\nSure",
                                    "\n\nI ", "\n\nThe ", "\n\nYes", "\n\nNo ", "\n\nOkay",
                                    "\n\nBased on", "\n\nIn ", "\n\nIt ", "\n\nThis "]
            for pattern in responsePatterns {
                if let responseStart = result.range(of: pattern) {
                    result = String(result[responseStart.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return result
                }
            }
            // Thinking still in progress — show indicator during streaming
            return thinkingIndicator
        }

        return result
    }
    
    @Published public private(set) var output = ""    
    @MainActor public func setOutput(to newOutput: consuming String) {
        // Move the consuming operation first to avoid multiple uses
        var out = removeThinkText(from: newOutput)

        // Process the output copy

        // CRITICAL FIX: Remove the user prompt that's being included in the response
        // This happens when the model generates the entire conversation instead of just the response

        // Look for patterns where the user input is being repeated in the output
        // Common patterns:
        // "<|im_start|>user\nUSER_INPUT<|im_end|>\n<|im_start|>assistant\nRESPONSE"
        // "USER_INPUT\nRESPONSE"

        // Try to extract just the assistant's response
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
            // With special=true decode, these may appear as literal text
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
    
    private var context: Context!
    private var batch: llama_batch!
    private let maxTokenCount: Int
    private let totalTokenCount: Int
    private let newlineToken: Token
    private var stopSequence: ContiguousArray<CChar>?
    private var stopSequenceLength: Int
    private var params: llama_context_params
    private var isFull = false
    private var updateProgress: (Double) -> Void = { _ in }
    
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
        // Handle empty path (cloud model case)
        guard !path.isEmpty else {
            self.path = [0]  // Empty C string
            self.model = nil
            self.totalTokenCount = 0
            self.newlineToken = 0
            self.maxTokenCount = Int(maxTokenCount)
            self.seed = seed
            self.topK = topK
            self.topP = topP
            self.temp = temp
            self.historyLimit = historyLimit
            self.history = history
            self.stopSequence = stopSequence?.utf8CString
            self.stopSequenceLength = (self.stopSequence?.count ?? 1) - 1
            // Don't initialize batch when there's no model
            batch = llama_batch()
            batch.token = nil
            params = llama_context_default_params()
            return
        }
        
        self.path = path.cString(using: .utf8)!
        var modelParams = llama_model_default_params()
        
        // Optimize memory usage
        modelParams.use_mmap = true     // Use memory mapping for efficient loading
        modelParams.use_mlock = false   // Don't lock memory pages to allow OS to manage memory
        
        // Offload ALL layers to Metal GPU for maximum performance on Apple Silicon
        // Apple Silicon uses unified memory so the entire model can run on GPU
        #if targetEnvironment(simulator)
        modelParams.n_gpu_layers = 0  // No GPU on simulator
        #elseif os(iOS)
        modelParams.n_gpu_layers = 99
        #else
        modelParams.n_gpu_layers = 99  // Offload all layers to Metal on macOS/iOS/visionOS
        #endif
        
        // Initialize values
        self.seed = seed
        self.topK = topK
        self.topP = topP
        self.temp = temp
        self.historyLimit = historyLimit
        self.history = history
        self.stopSequence = stopSequence?.utf8CString
        self.stopSequenceLength = (self.stopSequence?.count ?? 1) - 1
        
        // Get model name for template selection
        let modelName = path.lowercased()

        // Don't load mmproj at init time - it will be loaded on-demand when an image is actually provided
        // This saves 200-400MB of memory for text-only queries, preventing OOM crashes on iOS
        // Vision support is initialized in initializeMultimodalIfNeeded() when actually needed

        // Auto-select template based on model name
        // IMPORTANT: Manually set stopSequence since didSet doesn't fire during init
        if modelName.contains("gemma-3") || modelName.contains("gemma3") || modelName.contains("gemma-2") || modelName.contains("gemma2") {
            print("🔍 [INIT] Detected Gemma model: \(modelName)")
            let t = Template.gemma()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
                print("✅ [INIT] Set stop sequence: '\(t.stopSequence!)' (length: \(self.stopSequenceLength))")
            }
        } else if modelName.contains("deepseek-r1") || modelName.contains("deepseek_r1") {
            let t = Template.deepseekR1()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else if modelName.contains("deepseek") {
            let t = Template.deepseek()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else if modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") || modelName.contains("qwen3_5") {
            print("🔍 [INIT] Detected Qwen 3.5 model: \(modelName)")
            let hasThinking = modelName.contains("thinking")
            let t = Template.qwen35(nil, hasThinking)
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
            // Qwen 3.5 recommended sampling parameters (per official docs)
            // Model always thinks by default; thinking output is stripped by removeThinkText()
            if hasThinking {
                // Thinking mode: temperature=1.0, top_p=0.95, top_k=20
                self.topK = 20
                self.topP = 0.95
                self.temp = 1.0
            } else {
                // Non-thinking/general mode: temperature=0.7, top_p=0.8, top_k=20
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
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else if modelName.contains("llama") {
            let t = Template.llama()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else if modelName.contains("mistral") {
            let t = Template.mistral
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else if modelName.contains("alpaca") {
            let t = Template.alpaca()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        } else {
            // Default to ChatML template
            let t = Template.chatML()
            self.template = t
            self.preprocess = t.preprocess
            if let stopSeq = t.stopSequence?.utf8CString {
                self.stopSequence = stopSeq
                self.stopSequenceLength = stopSeq.count - 1
            }
        }
        
        // Check for custom template override
        // Only disable custom templates for the BUNDLED Gemma model (fixes token 238 issue)
        // User-supplied Gemma models should support custom templates
        let isBundledGemmaModel = modelName.contains("gemma-3-4b-it-Q4_K_M")
        if !isBundledGemmaModel,
           let customTemplateData = UserDefaults.standard.data(forKey: "CustomTemplate_\(modelName)"),
           let customTemplate = try? JSONDecoder().decode(CustomTemplate.self, from: customTemplateData) {
            print("⚠️ [INIT] Custom template found for \(modelName) - overriding default template")
            print("⚠️ [INIT] Custom system prompt: \(customTemplate.systemPrompt ?? "none")")
            self.template = Template(
                prefix: customTemplate.prefix,
                system: (customTemplate.systemPrefix, customTemplate.systemSuffix),
                user: (customTemplate.userPrefix, customTemplate.userSuffix),
                bot: (customTemplate.botPrefix, customTemplate.botSuffix),
                stopSequence: customTemplate.stopSequence,
                systemPrompt: customTemplate.systemPrompt
            )
        } else {
            if isBundledGemmaModel {
                print("✅ [INIT] Using built-in template for bundled Gemma model (custom templates disabled)")
            } else {
                print("✅ [INIT] Using default template (no custom override found)")
            }
        }

        // Apply custom sampling parameter overrides (user-tuned per-model params)
        // Not available for the bundled Gemma model
        let modelFileName = URL(fileURLWithPath: String(cString: self.path)).lastPathComponent
        if !isBundledGemmaModel,
           let customParams = ModelSamplingParams.load(for: modelFileName) {
            if let t = customParams.temperature { self.temp = t; print("🎛️ [INIT] Custom temp: \(t)") }
            if let k = customParams.topK { self.topK = k; print("🎛️ [INIT] Custom topK: \(k)") }
            if let p = customParams.topP { self.topP = p; print("🎛️ [INIT] Custom topP: \(p)") }
            if let rp = customParams.repeatPenalty { self.repeatPenalty = rp; print("🎛️ [INIT] Custom repeatPenalty: \(rp)") }
        }

        params = llama_context_default_params()
        
        guard let model = llama_model_load_from_file(self.path, modelParams) else {
            print("ERROR: Failed to load LLM model from path: \(String(cString: self.path))")
            print("The app will not function correctly without a model.")
            self.model = nil
            self.totalTokenCount = 0
            self.newlineToken = 0
            self.maxTokenCount = Int(maxTokenCount)
            // Don't initialize batch when there's no model
            batch = llama_batch()
            batch.token = nil  // Explicitly mark as uninitialized
            return
        }
        params = llama_context_default_params()
        let processorCount = Int32(ProcessInfo().processorCount)
        
        // Set maxTokenCount based on model context limits and runtime environment
        let modelContextLimit = Int(llama_model_n_ctx_train(model))
        let platformContextLimit = LLM.getPlatformContextLimit()
        self.maxTokenCount = min(Int(maxTokenCount), min(platformContextLimit, modelContextLimit))
        
        params.n_ctx = UInt32(self.maxTokenCount)
        // Use modern batch sizes - devices can handle larger batches for better performance
        #if os(macOS)
        params.n_batch = min(2048, params.n_ctx)
        #else
        params.n_batch = min(2048, params.n_ctx)  // Modern iOS devices handle 2048 easily
        #endif
        params.n_threads = processorCount
        params.n_threads_batch = processorCount
        self.model = model
        // Mark that a local model was loaded (sticky flag for graceful termination)
        ActiveBotTracker.shared.markLocalModelLoaded()
        // Set the remaining values
        self.totalTokenCount = Int(llama_vocab_n_tokens(llama_model_get_vocab(model)))
        self.newlineToken = model.newLineToken
        batch = llama_batch_init(Int32(self.maxTokenCount), 0, 1)
    }
    
    deinit {
        cleanup()
    }
    
    // Explicit cleanup method for more control
    public func cleanup() {
        // Stop any ongoing predictions
        shouldContinuePredicting = false
        currentGenerationTask?.cancel()
        currentGenerationTask = nil

        // Track if we had a model before cleanup (for backend free decision)
        let hadModel = model != nil

        // Only free the batch if we have a valid model (batch was actually allocated)
        if hadModel && batch.token != nil {
            llama_batch_free(batch)
            // Mark batch as freed by setting token to nil
            batch.token = nil
            batch.n_tokens = 0
        }

        // Free vision model if loaded
        if let clipModel = clipModel {
            llama_model_free(clipModel)
            self.clipModel = nil
        }

        // Explicitly free context before model
        if context != nil {
            context = nil  // This will trigger Context's deinit which calls llama_free
        }

        // Free the model last
        if let model = model {
            llama_model_free(model)
            self.model = nil
        }

        // Clear other references
        self.output = ""
        self.history.removeAll()

        // DON'T clear template or preprocess!
        // These are needed for stop sequence detection even after cleanup
        // If we clear template, stopSequence becomes nil and stop tokens appear in output!
        print("🧹 Cleanup complete - template and preprocess preserved")

        // Only free backend if we actually had a model
        // This forces Metal resources to be released before app termination
        if hadModel {
            // Force backend cleanup to free Metal GPU resources
            llama_backend_free()
        }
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
        // Also clear the batch to stop any pending operations
        if batch.n_tokens > 0 {
            batch.n_tokens = 0
        }
    }
    
    @InferenceActor
    private func predictNextToken() async -> Token {
        guard shouldContinuePredicting, let model = model else { return 0 }
        let samplerParams = llama_sampler_chain_default_params()
        let sampler = llama_sampler_chain_init(samplerParams)
        
        let modelNameStr = String(cString: path).lowercased()
        let isGemma = modelNameStr.contains("gemma")
        let isQwen35 = modelNameStr.contains("qwen3.5") || modelNameStr.contains("qwen-3.5") || modelNameStr.contains("qwen3_5")

        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK))
        llama_sampler_chain_add(sampler, llama_sampler_init_min_p(0.0, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(temp))

        // Add presence penalty for Qwen 3.5 (recommended: 1.5 per official docs)
        // This penalizes tokens that have already appeared, reducing repetitive loops.
        // Applied after top_k/top_p to avoid scanning full vocabulary.
        if let rp = repeatPenalty {
            // User-specified repeat penalty overrides model defaults
            // llama_sampler_init_penalties(penalty_last_n, penalty_repeat, penalty_freq, penalty_present)
            llama_sampler_chain_add(sampler, llama_sampler_init_penalties(256, rp, 0.0, 0.0))
        } else if isQwen35 {
            llama_sampler_chain_add(sampler, llama_sampler_init_penalties(256, 1.0, 0.0, 1.5))
        }

        llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))

        // Add DRY (Don't Repeat Yourself) sampler with proper configuration
        // Parameters: vocab, n_ctx_train, dry_multiplier, dry_base, dry_allowed_length, dry_penalty_last_n, seq_breakers, num_breakers

        // Skip DRY sampler for Gemma models - they seem sensitive to it
        if !isGemma {
            if let stopSequence = stopSequence {
                stopSequence.withUnsafeBufferPointer { buffer in
                    if let ss = buffer.baseAddress {
                        let cString = UnsafeMutablePointer<CChar>.allocate(capacity: stopSequence.count + 1)
                        cString.initialize(from: ss, count: stopSequence.count)
                        cString[stopSequence.count] = 0 // Null-terminate

                        // Create the pointer array
                        let pointerArray = UnsafeMutablePointer<UnsafePointer<CChar>?>.allocate(capacity: 2)
                        pointerArray[0] = UnsafePointer(cString)
                        pointerArray[1] = nil
                        if isQwen35 {
                            // Moderate DRY for Qwen 3.5 since we already have presence penalty
                            llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, pointerArray, 0))
                        } else if modelNameStr.contains("deepseek") || modelNameStr.contains("qwen") {
                            // Much stronger DRY for DeepSeek and Qwen 3 models
                            llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 8, 2.5, 5.0, 4, 512, pointerArray, 0))
                        } else {
                            // Standard DRY penalties for other models
                            llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, pointerArray, 0))
                        }
                    }
                }
            } else {
                // Even without stop sequence, add DRY sampler with no sequence breakers
                if isQwen35 {
                    llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, nil, 0))
                } else if modelNameStr.contains("deepseek") || modelNameStr.contains("qwen") {
                    // Much stronger DRY for DeepSeek and Qwen 3 models
                    llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 8, 2.5, 5.0, 4, 512, nil, 0))
                } else {
                    // Standard DRY penalties for other models
                    llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, nil, 0))
                }
            }
        }

        let i = batch.n_tokens - 1
        let token = llama_sampler_sample(sampler, context.pointer, i)
        
        batch.clear()
        batch.add(token, currentCount, [0], true)
        guard context.decode(batch) else { 
            return 0  // Return end token on decode failure
        }
        return token
    }
    
    private var currentCount: Int32!
    private var decoded = ""
    
    // Repetition detection variables
    private var recentTokens: [String] = []
    private var recentPhrases: [String] = []
    private var recentOutput: String = ""  // Track raw output for character-level detection
    private let maxRecentTokens = 200
    private let maxRecentPhrases = 50
    private let maxRecentOutput = 5000  // Characters to track (enough to see ~2 tool call blocks)
    private let repetitionThreshold = 4  // Require more repetitions before triggering
    private let phraseLength = 6  // Length of phrase to check for repetition
    private var isGeneratingToolCall = false  // Tracks if we're inside a tool call JSON block
    private var totalTokensGenerated = 0  // Total tokens in this generation (not windowed)
    private var shebangCount = 0  // Persistent count of #!/ shebang lines across entire generation

    open func recoverFromLengthy(_ input: borrowing String, to output:  borrowing AsyncStream<String>.Continuation) {
        output.yield("tl;dr")
    }

    /// Returns true if a string consists of only a single character repeated (separator/divider lines).
    /// e.g., "====", "----", "****", "────", "════" are all separator lines.
    private func isSeparatorLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Check if all characters are the same (handles multi-byte chars like ═, ─, etc.)
        let firstChar = trimmed.first!
        return trimmed.allSatisfy { $0 == firstChar }
    }

    private func detectRepetition() -> Bool {
        // Don't check for repetition until we have at least 30 tokens
        // This prevents false positives on short, legitimate responses
        guard recentTokens.count >= 30 else { return false }

        // Check for exact token repetition
        guard recentTokens.count >= phraseLength else { return false }

        // === CRITICAL CHECK: Repeated tool call blocks ===
        // Detect the model looping by re-generating entire tool calls. The system prompt
        // tells the model to use one tool at a time, so seeing {"tool" twice = loop.
        // This check runs FIRST and ignores isGeneratingToolCall thresholds because
        // macro-level loops (entire response blocks repeating) must always be caught.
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
        // #!/... should only appear once in a single generation (it's the first line of a script).
        // Multiple shebangs means the model is regenerating the same script in a loop,
        // even if each repetition is textually different (different format, rewritten code).
        if shebangCount >= 3 {
            print("🔴 [REPETITION] Multiple shebang lines detected (\(shebangCount) instances of '#!/')")
            return true
        }

        // === CRITICAL CHECK: Tool call JSON + code fences ===
        // The system prompt says "Do NOT wrap tool calls in markdown backticks or code fences."
        // If we detect a tool call AND code fences, the model is format-thrashing in a loop
        // (e.g., first attempt as JSON, then switches to markdown code blocks).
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
        // Detect entire paragraphs, responses, or tool call blocks being repeated verbatim.
        // A 200+ char exact substring appearing twice is almost never legitimate.
        // This runs regardless of isGeneratingToolCall — macro loops must always be caught.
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

        // When generating tool call JSON (especially write_file with code content),
        // legitimate code patterns can trigger false positives. Use higher thresholds
        // to allow the model to finish generating the tool call while still catching
        // genuine infinite loops.
        //
        // HOWEVER: after 400 tokens (~1200-2000 chars), the model should have completed
        // its tool call. If it's still going, revert to normal (strict) thresholds to
        // catch loops where the model regenerates similar-but-not-identical content.
        let isLongGeneration = totalTokensGenerated >= 400
        let useRelaxedThresholds = isGeneratingToolCall && !isLongGeneration

        if isLongGeneration && isGeneratingToolCall {
            // Log once when we transition to strict mode
            if totalTokensGenerated == 400 {
                print("🔧 [REPETITION] 400+ tokens in tool call generation — reverting to strict thresholds")
            }
        }

        // Get the last phrase
        let lastPhrase = recentTokens.suffix(phraseLength).joined()
        let trimmedPhrase = lastPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmptyPhrase = trimmedPhrase.isEmpty

        // Skip repetition check for separator/divider lines (e.g., "========", "--------")
        // These are legitimate code output patterns
        if isSeparatorLine(trimmedPhrase) { return false }

        // Check for phrase-level repetition
        // Use stricter threshold for empty/whitespace phrases (require 10+ reps vs 5 for content)
        // In tool calls, raise thresholds significantly — code has many repeating 6-token patterns
        // (e.g., variable assignments, echo statements, comment lines)
        let thresholdForThisPhrase: Int
        if useRelaxedThresholds {
            thresholdForThisPhrase = isEmptyPhrase ? 25 : 15
        } else {
            thresholdForThisPhrase = isEmptyPhrase ? 10 : 5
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

        // Check for immediate repetition pattern (e.g., "the the the")
        // In tool calls, require 5 consecutive repeats instead of 3 to avoid
        // false positives on similar code blocks (e.g., repeated if-else patterns)
        let immediateRepeatCount = useRelaxedThresholds ? 5 : 3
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
                // Don't flag separator lines as repetition
                if !isSeparatorLine(firstPattern) {
                    print("Immediate repetition detected: '\(firstPattern)' repeated \(immediateRepeatCount) times")
                    return true
                }
            }
        }

        // Check for single token repetition (e.g., same word repeated many times)
        // NOTE: Only skip the single-token check for short tokens — do NOT return false
        // for the entire function, as that would skip all subsequent checks.
        if recentTokens.count >= 20 {
            let lastToken = recentTokens.last!
            if lastToken.count > 1 && !isSeparatorLine(lastToken) {
                let lastTwentyTokens = recentTokens.suffix(20)
                let sameTokenCount = lastTwentyTokens.filter { $0 == lastToken }.count

                if sameTokenCount >= 18 {  // 90% of last 20 tokens are the same
                    print("Single token repetition detected: '\(lastToken)' repeated \(sameTokenCount) times in last 20 tokens")
                    return true
                }
            }
        }

        // Check for longer pattern repetition (15-25 tokens)
        // In tool calls, require 5 consecutive repeats instead of 3 — code often has
        // structurally similar blocks (functions, variable declarations) that repeat 3x legitimately
        let longPatternRepeatCount = useRelaxedThresholds ? 5 : 3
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
                        // Don't flag if it's a separator line
                        let joined = basePattern.joined()
                        if !isSeparatorLine(joined) {
                            print("Long pattern repetition detected: \(patternLength) tokens repeating \(longPatternRepeatCount) times")
                            return true
                        }
                    }
                }
            }
        }

        // Check for character-level repetition (catches "..." loops, emoji loops, etc.)
        // In tool calls, skip this check entirely for shorter substrings (20, 40) since
        // code naturally has many repeating character patterns (indentation, similar lines).
        // Only check longer substrings (60+) with a higher occurrence threshold.
        if recentOutput.count >= 200 {
            let substringLengths: [Int] = useRelaxedThresholds ? [60] : [20, 40, 60]
            let charRepeatThreshold = useRelaxedThresholds ? 5 : 3  // Occurrences in search range

            for substringLength in substringLengths {
                if recentOutput.count >= substringLength * (charRepeatThreshold + 1) {
                    let lastChunk = String(recentOutput.suffix(substringLength))
                    // Skip if the chunk is a separator line (all same character)
                    if isSeparatorLine(lastChunk) { continue }
                    let searchRange = String(recentOutput.suffix(substringLength * (charRepeatThreshold + 1)).prefix(substringLength * charRepeatThreshold))
                    // Count occurrences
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

        // Check for alternating pattern (A B A B A B...)
        // In tool calls, require 24 tokens (12 alternations) to avoid false positives
        let alternatingLength = useRelaxedThresholds ? 24 : 16
        if recentTokens.count >= alternatingLength {
            let lastTokens = Array(recentTokens.suffix(alternatingLength))
            let token0 = lastTokens[0]
            let token1 = lastTokens[1]

            // Skip if tokens are the same or if both are separator characters
            if token0 != token1 && !(isSeparatorLine(token0) && isSeparatorLine(token1)) {
                // Check if pattern alternates perfectly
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

    private func updateRepetitionTracking(_ token: String) {
        totalTokensGenerated += 1

        // Add token to recent tokens
        recentTokens.append(token)
        if recentTokens.count > maxRecentTokens {
            recentTokens.removeFirst()
        }

        // Track raw output for character-level detection
        recentOutput += token
        if recentOutput.count > maxRecentOutput {
            recentOutput = String(recentOutput.suffix(maxRecentOutput))
        }

        // Detect if we're generating a tool call JSON block (e.g., write_file with code content).
        // Once detected, stays true for the rest of the generation to use higher repetition thresholds,
        // preventing false positives on legitimate code patterns inside tool call content.
        if !isGeneratingToolCall && recentOutput.count > 15 {
            // Check for JSON tool call patterns: {"tool": or { "tool":
            if recentOutput.contains("\"tool\"") && (recentOutput.contains("\"content\"") || recentOutput.contains("\"tool_calls\"")) {
                isGeneratingToolCall = true
                print("🔧 [REPETITION] Detected tool call JSON in output — raising repetition thresholds")
            }
        }

        // Track shebang lines (#!/...) — these should only appear once per generation.
        // Multiple shebangs = model regenerating scripts in a loop.
        // Check if the token or the junction with previous output forms "#!/"
        if token.contains("#!/") {
            shebangCount += 1
        } else if recentOutput.count >= 3 {
            let tail = String(recentOutput.suffix(3))
            if tail == "#!/" && shebangCount == 0 {
                // First shebang was formed across a token boundary
                shebangCount += 1
            } else if tail.hasSuffix("#!/") {
                shebangCount += 1
            }
        }

        // Update phrase tracking
        if recentTokens.count >= phraseLength {
            let phrase = recentTokens.suffix(phraseLength).joined()
            recentPhrases.append(phrase)
            if recentPhrases.count > maxRecentPhrases {
                recentPhrases.removeFirst()
            }
        }
    }

    private func clearRepetitionTracking() {
        recentTokens.removeAll()
        recentPhrases.removeAll()
        recentOutput = ""
        isGeneratingToolCall = false
        totalTokensGenerated = 0
        shebangCount = 0
    }
    
    private func prepare(from input: borrowing String, to output: borrowing AsyncStream<String>.Continuation) -> Bool {
        guard !input.isEmpty else { return false }
        guard let model = model else {
            output.yield("Error: Model not loaded. Please ensure model files are present.")
            return false
        }

        // Reset the prediction flag and repetition tracking when starting a new prediction
        shouldContinuePredicting = true
        clearRepetitionTracking()

        print("🔍 [PREPARE] Context params - n_ctx: \(params.n_ctx), n_batch: \(params.n_batch), maxTokenCount: \(maxTokenCount)")
        print("🔍 [PREPARE] Input length: \(input.count) chars")

        // Try to create context, handle memory allocation failure
        guard let newContext = Context(model, params) else {
            output.yield("Error: Insufficient memory to create context. Try using a smaller model or reducing context size.")
            return false
        }
        context = newContext
        var tokens = encode(input)
        print("🔍 [DEBUG] Encoded to \(tokens.count) tokens")

        // Log special tokens with their decoded values for debugging
        let bosToken = llama_vocab_bos(llama_model_get_vocab(model))
        let eosToken = model.endToken
        let eotToken = llama_vocab_eot(llama_model_get_vocab(model))
        let metadataBOS = llama_vocab_get_add_bos(llama_model_get_vocab(model))
        print("🔍 [DEBUG] BOS token: \(bosToken) (decoded: '\(model.decodeOnly(bosToken))'), metadata add_bos: \(metadataBOS)")
        print("🔍 [DEBUG] EOS token: \(eosToken) (decoded: '\(model.decodeOnly(eosToken))')")
        print("🔍 [DEBUG] EOT token: \(eotToken) (decoded: '\(eotToken >= 0 ? model.decodeOnly(eotToken) : "N/A")')")
        print("🔍 [DEBUG] Newline token: \(newlineToken)")
        print("🔍 [DEBUG] Model vocab size: \(totalTokenCount)")
        print("🔍 [DEBUG] First token in prompt: \(tokens.first.map { "ID=\($0), decoded='\(model.decodeOnly($0))'" } ?? "empty")")
        print("🔍 [DEBUG] Prompt token IDs: \(tokens)")

        // Decode prompt tokens to verify they're correct
        print("🔍 [DEBUG] Prompt decoded:")
        for (i, token) in tokens.enumerated() {
            let decoded = model.decodeOnly(token)
            print("  Token \(i): ID=\(token), text='\(decoded.replacingOccurrences(of: "\n", with: "\\n"))'")
        }

        var initialCount = tokens.count
        currentCount = Int32(initialCount)
        if maxTokenCount <= currentCount {
            while !history.isEmpty && maxTokenCount <= currentCount {
                history.removeFirst(min(2, history.count))
                let limitedHistory = history.count > historyLimit ? Array(history.suffix(historyLimit)) : history
                tokens = encode(preprocess(self.input, limitedHistory))
                initialCount = tokens.count
                currentCount = Int32(initialCount)
            }
            if maxTokenCount <= currentCount {
                isFull = true
                recoverFromLengthy(input, to: output)
                return false
            }
        }

        // Clear batch before adding new tokens
        batch.clear()
        print("🔍 [PREPARE] Adding \(tokens.count) tokens to batch")

        // Validate token count doesn't exceed limits
        let batchLimit = min(2048, maxTokenCount)

        if tokens.count > maxTokenCount {
            output.yield("Error: Prompt has \(tokens.count) tokens but context limit is \(maxTokenCount). Try a shorter prompt or increase context size.")
            return false
        }

        if tokens.count > batchLimit {
            output.yield("Error: Prompt has \(tokens.count) tokens but batch limit is \(batchLimit). Prompt is too long.")
            return false
        }

        for (i, token) in tokens.enumerated() {
            // Position is i (0, 1, 2...), logit is true only for last token
            batch.add(token, Int32(i), [0], i == initialCount - 1)
        }

        print("🔍 [PREPARE] Batch prepared with \(batch.n_tokens) tokens, calling decode...")
        print("🔍 [PREPARE] Batch limit: \(batchLimit), Context limit: \(maxTokenCount)")
        guard context.decode(batch) else {
            output.yield("Error: Failed to decode context. Model may be corrupted or incompatible.")
            return false
        }
        shouldContinuePredicting = true
        return true
    }
    
    @InferenceActor
    private func finishResponse(from response: inout [String], to output: borrowing AsyncStream<String>.Continuation) async {
        multibyteCharacter.removeAll()
        var input = ""
        if !history.isEmpty {
            history.removeFirst(min(2, history.count))
            let limitedHistory = history.count > historyLimit ? Array(history.suffix(historyLimit)) : history
            input = preprocess(self.input, limitedHistory)
        } else {
            response.scoup(response.count / 3)
            let limitedHistory = history.count > historyLimit ? Array(history.suffix(historyLimit)) : history
            input = preprocess(self.input, limitedHistory)
            input += response.joined()
        }
        let rest = getResponse(from: input)
        for await restDelta in rest {
            output.yield(restDelta)
        }
    }
    
    // Helper to clean template tokens from output
    private func cleanOutput(_ text: String) -> String {
        var cleaned = text
        let originalLength = text.count

        if let template = template {
            cleaned = cleaned
                .replacingOccurrences(of: template.system.prefix, with: "")
                .replacingOccurrences(of: template.system.suffix, with: "")
                .replacingOccurrences(of: template.user.prefix, with: "")
                .replacingOccurrences(of: template.user.suffix, with: "")
                .replacingOccurrences(of: template.bot.prefix, with: "")
                .replacingOccurrences(of: template.bot.suffix, with: "")
                .replacingOccurrences(of: template.prefix, with: "")
        }

        // Always clean common tokens and ALL variations
        // With special=true in decode(), special tokens render as text — clean them here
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

    private func process(_ token: Token, to output: borrowing AsyncStream<String>.Continuation) -> Bool {
        struct saved {
            static var stopSequenceEndIndex = 0
            static var letters: [CChar] = []
            static var hasLoggedStopSequenceStatus = false
        }

        // Log stop sequence status once per generation
        if !saved.hasLoggedStopSequenceStatus {
            if stopSequence != nil {
                print("✅ [PROCESS] Stop sequence is set (length: \(stopSequenceLength))")
            } else {
                print("⚠️ [PROCESS] Stop sequence is NIL - this will cause stop tokens to show in output!")
                print("⚠️ [PROCESS] Template: \(template != nil ? "set" : "nil")")
            }
            saved.hasLoggedStopSequenceStatus = true
        }

        guard let model = model else {
            print("🔍 [DEBUG] Model is nil in process()")
            saved.hasLoggedStopSequenceStatus = false
            return false
        }

        // Check end-of-generation tokens (EOS and EOT)
        // Always stop on these — the model is signaling it's done generating.
        // decode() now uses special=true so decoding special tokens won't crash.
        let eotToken = llama_vocab_eot(llama_model_get_vocab(model))
        if token == model.endToken {
            print("🔍 [DEBUG] EOS token reached (token ID: \(token))")
            saved.hasLoggedStopSequenceStatus = false
            return false
        }
        if eotToken >= 0 && token == eotToken && eotToken != model.endToken {
            print("🔍 [DEBUG] EOT token reached (token ID: \(token))")
            saved.hasLoggedStopSequenceStatus = false
            return false
        }
        var word = decode(token)

        // Debug: Check if this token decodes to the stop sequence
        if word.contains("<end_of_turn>") || word.contains("end_of_turn") {
            print("🛑 [TOKEN] Token \(token) decoded to stop sequence: '\(word)'")
        }

        // Debug: Log first few tokens to see what's being generated
        if recentTokens.count < 15 {
            let displayWord = word.replacingOccurrences(of: "\n", with: "\\n")
            print("🔍 [DEBUG] Token \(recentTokens.count + 1): ID=\(token), decoded='\(displayWord)', bytes=\(word.utf8.count)")
        }

        // Track token for repetition detection
        updateRepetitionTracking(word)

        // Check for repetitive patterns
        if detectRepetition() {
            print("🔴 [REPETITION] Detected - recentOutput: '\(recentOutput)'")
            print("🔴 [REPETITION] Input was: '\(self.input)'")

            // If no useful output was generated, provide helpful guidance
            if isUnhelpfulOutput(recentOutput) {
                print("🔴 [REPETITION] Output is unhelpful, showing prompt guide")
                output.yield(getPromptGuide(for: self.input))
            } else {
                print("🔴 [REPETITION] Output has content, showing technical message")
                output.yield("\n[Generation stopped: Repetitive output detected]")
            }
            return false
        }
        
        // Clean template tokens from output
        word = cleanOutput(word)

        guard let stopSequence else {
            print("⚠️ [STOP] No stop sequence set, yielding word directly")
            output.yield(word)
            return true
        }

        // Check if this word contains the stop sequence
        if word.contains("<end_of_turn>") {
            print("🛑 [STOP] Found <end_of_turn> in word: '\(word)'")
            // Remove the stop sequence and everything after it
            if let range = word.range(of: "<end_of_turn>") {
                let beforeStop = String(word[..<range.lowerBound])
                if !beforeStop.isEmpty {
                    let cleanedBeforeStop = cleanOutput(beforeStop)
                    print("🛑 [STOP] Yielding text before stop: '\(cleanedBeforeStop)'")
                    output.yield(cleanedBeforeStop)
                }
            }
            print("🛑 [STOP] Stopping generation")
            return false
        }

        var found = 0 < saved.stopSequenceEndIndex
        var letters: [CChar] = []
        for letter in word.utf8CString {
            guard letter != 0 else { break }
            if letter == stopSequence[saved.stopSequenceEndIndex] {
                saved.stopSequenceEndIndex += 1
                found = true
                saved.letters.append(letter)
                guard saved.stopSequenceEndIndex == stopSequenceLength else { continue }
                print("🛑 [STOP] Complete stop sequence detected via character matching")
                saved.stopSequenceEndIndex = 0
                saved.letters.removeAll()
                return false
            } else if found {
                saved.stopSequenceEndIndex = 0
                if !saved.letters.isEmpty {
                    word = String(cString: saved.letters + [0]) + word
                    saved.letters.removeAll()
                }
                output.yield(cleanOutput(word))
                return true
            }
            letters.append(letter)
        }
        if !letters.isEmpty {
            let finalWord = found ? String(cString: letters + [0]) : word
            output.yield(cleanOutput(finalWord))
        }
        return true
    }
    
    private func getResponse(from input: String) -> AsyncStream<String> {
        .init { output in Task {
            defer { context = nil }
            guard prepare(from: input, to: output) else { return output.finish() }
            var response: [String] = []
            while currentCount < maxTokenCount && shouldContinuePredicting {
                let token = await predictNextToken()
                // Check again after async call in case stop was called
                guard shouldContinuePredicting else { return output.finish() }
                if !process(token, to: output) { return output.finish() }
                currentCount += 1
            }
            await finishResponse(from: &response, to: output)
            return output.finish()
        } }
    }
    
    private var input: String = ""
    private var isAvailable = true

    internal func getPromptGuide(for userInput: String) -> String {
        // Clean the input of any template formatting that might have leaked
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

        // Check various unhelpful output patterns
        if trimmed.isEmpty { return true }
        if trimmed.contains("[Generation stopped: Repetitive output detected]") { return true }
        if trimmed == "..." || trimmed == ".." || trimmed == "." { return true }
        if trimmed == "Thinking..." { return true }
        if trimmed.allSatisfy({ $0.isWhitespace || $0 == "." || $0 == "…" }) { return true }

        // Don't flag short output as unhelpful if it looks like the start of real content
        // (code blocks, markdown, punctuation that's part of a response)
        if trimmed.count < 5 && !trimmed.contains(" ") && !trimmed.contains("`") && !trimmed.contains("#") {
            return true
        }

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
        guard isAvailable else { return }
        isAvailable = false
        self.input = input

        // Limit history BEFORE preprocessing to avoid exceeding context limits
        let limitedHistory = history.count > historyLimit ? Array(history.suffix(historyLimit)) : history
        print("🔍 [RESPOND] Total history: \(history.count), using: \(limitedHistory.count) (limit: \(historyLimit))")

        let processedInput = preprocess(input, limitedHistory)
        let response = getResponse(from: processedInput)
        var output = await makeOutputFrom(response)

        // Final aggressive cleaning of ALL template tokens and thinking blocks from output
        output = cleanOutput(output)
        output = removeThinkText(from: output, isFinal: true)
        print("🔍 [RESPOND] After final cleaning - length: \(output.count), content: '\(output.prefix(100))...'")

        // Check if output is unhelpful and replace with prompt guide
        if isUnhelpfulOutput(output) {
            print("✅ [RESPOND] Output is unhelpful, replacing with prompt guide for input: '\(input)'")
            output = getPromptGuide(for: input)
            // DON'T add prompt guide to history — it would pollute the context for the
            // next attempt, making the model more likely to produce another unhelpful response.
        } else {
            print("✅ [RESPOND] Output is acceptable")
            history += [Chat(role: .user, content: input),
                        Chat(role: .bot, content: output)]
        }
        let historyCount = history.count
        if historyLimit < historyCount {
            history.removeFirst(min(2, historyCount))
        }

        // Update published output with cleaned version for Bot UI
        self.output = output
        print("📤 [RESPOND] Published cleaned output to Bot (\(output.count) chars)")

        postprocess(output)
        isAvailable = true
    }
    
    #if os(iOS)
    open func respond(to input: String, with image: UIImage? = nil) async {
        var processedInput = input
        var imageEmbedding: Data? = nil
        
        // If image is provided, process it for vision models
        if let image = image {
            // Check if this is a vision model
            let modelName = String(cString: path).lowercased()
            let isVisionModel = modelName.contains("vision") || modelName.contains("gemma") ||
                               modelName.contains("llava") || modelName.contains("bakllava") ||
                               modelName.contains("minicpm") || modelName.contains("qwen2-vl") ||
                               modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") ||
                               modelName.contains("moondream") || modelName.contains("llama-3.2-vision") ||
                               modelName.contains("smolvlm")

            if isVisionModel {
                // Different models have different image size requirements
                let targetSize: CGSize
                if modelName.contains("gemma") {
                    // Gemma 2 vision models support various sizes, default to 896x896
                    targetSize = CGSize(width: 896, height: 896)
                } else if modelName.contains("llava-v1.6") {
                    // LLaVA 1.6 models use 336x336 or 672x672
                    targetSize = CGSize(width: 336, height: 336)
                } else if modelName.contains("llava") {
                    // Older LLaVA models typically use 336x336
                    targetSize = CGSize(width: 336, height: 336)
                } else if modelName.contains("minicpm") {
                    // MiniCPM-V models support various resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") {
                    // Qwen 3.5 supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("qwen2-vl") {
                    // Qwen2-VL supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("llama-3.2-vision") {
                    // Llama 3.2 Vision models
                    targetSize = CGSize(width: 560, height: 560)
                } else if modelName.contains("smolvlm") {
                    // SmolVLM uses 384x384 images
                    targetSize = CGSize(width: 384, height: 384)
                } else {
                    // Default size for other vision models
                    targetSize = CGSize(width: 512, height: 512)
                }

                let resizedImage = resizeImage(image, to: targetSize)

                // Process image for embedding
                #if os(iOS)
                let compressionQuality: CGFloat = 0.7  // Lower on iOS to reduce memory
                #else
                let compressionQuality: CGFloat = 0.9
                #endif
                if let imageData = resizedImage?.jpegData(compressionQuality: compressionQuality) {
                    imageEmbedding = imageData

                    // For native mtmd path: DON'T add image markers here!
                    // The mtmd library handles image embedding via <__media__> marker internally,
                    // and getVisionPromptParts() handles the prompt formatting.
                    // Adding markers here causes them to appear as literal text in the prompt.
                    //
                    // Just pass the original user input - respondWithImage will format it correctly.
                    processedInput = input

                    // Log for debugging
                    print("📷 Processing image for vision model: \(modelName)")
                    print("📷 Image size: \(targetSize)")
                    print("📷 User prompt: \(input.prefix(100))...")

                    // Clear repetition detection for image queries
                    self.recentTokens.removeAll()
                    self.recentPhrases.removeAll()
                }
            } else {
                // Non-vision model with image - warn the user
                processedInput = "[Note: This model doesn't support images. Proceeding with text only.]\n\(input)"
            }
        }
        
        // If we have image embedding, use the multimodal response method
        if let imageData = imageEmbedding {
            await respondWithImage(to: processedInput, imageData: imageData)
        } else {
            // Regular text-only response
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
                await setOutput(to: trimmedOutput.isEmpty ? "..." : trimmedOutput)
                return output
            }
        }
    }


    private func resizeImage(_ image: UIImage, to size: CGSize) -> UIImage? {
        // Maintain aspect ratio while fitting within target size
        let aspectRatio = image.size.width / image.size.height
        var newSize = size
        
        if aspectRatio > 1 {
            // Landscape image
            newSize.height = size.width / aspectRatio
        } else {
            // Portrait image  
            newSize.width = size.height * aspectRatio
        }
        
        UIGraphicsBeginImageContextWithOptions(newSize, true, 1.0)
        defer { UIGraphicsEndImageContext() }
        
        // Fill with white background (some models expect this)
        UIColor.white.setFill()
        UIRectFill(CGRect(origin: .zero, size: newSize))
        
        // Draw the image centered
        let drawRect = CGRect(
            x: 0,
            y: 0,
            width: newSize.width,
            height: newSize.height
        )
        image.draw(in: drawRect)
        
        return UIGraphicsGetImageFromCurrentImageContext()
    }
    #endif
    
    #if os(macOS)
    open func respond(to input: String, with image: NSImage? = nil) async {
        var processedInput = input
        var imageEmbedding: Data? = nil
        
        // If image is provided, process it for vision models
        if let image = image {
            // Check if this is a vision model
            let modelName = String(cString: path).lowercased()
            let isVisionModel = modelName.contains("vision") || modelName.contains("gemma") ||
                               modelName.contains("llava") || modelName.contains("bakllava") ||
                               modelName.contains("minicpm") || modelName.contains("qwen2-vl") ||
                               modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") ||
                               modelName.contains("moondream") || modelName.contains("llama-3.2-vision") ||
                               modelName.contains("smolvlm")

            if isVisionModel {
                // Different models have different image size requirements
                let targetSize: CGSize
                if modelName.contains("gemma") {
                    // Gemma 2 vision models support various sizes, default to 896x896
                    targetSize = CGSize(width: 896, height: 896)
                } else if modelName.contains("llava-v1.6") {
                    // LLaVA 1.6 models use 336x336 or 672x672
                    targetSize = CGSize(width: 336, height: 336)
                } else if modelName.contains("llava") {
                    // Older LLaVA models typically use 336x336
                    targetSize = CGSize(width: 336, height: 336)
                } else if modelName.contains("minicpm") {
                    // MiniCPM-V models support various resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") {
                    // Qwen 3.5 supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("qwen2-vl") {
                    // Qwen2-VL supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("llama-3.2-vision") {
                    // Llama 3.2 Vision models
                    targetSize = CGSize(width: 560, height: 560)
                } else if modelName.contains("smolvlm") {
                    // SmolVLM uses 384x384 images
                    targetSize = CGSize(width: 384, height: 384)
                } else {
                    // Default size for other vision models
                    targetSize = CGSize(width: 512, height: 512)
                }

                let resizedImage = resizeImage(image, to: targetSize)
                
                // Process image for embedding
                if let tiffData = resizedImage?.tiffRepresentation,
                   let bitmap = NSBitmapImageRep(data: tiffData),
                   let imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) {
                    imageEmbedding = imageData

                    // First check for custom template with imageMarker
                    let templateKey = "CustomTemplate_\(modelName)"
                    if let customTemplateData = UserDefaults.standard.data(forKey: templateKey),
                       let customTemplate = try? JSONDecoder().decode(CustomTemplate.self, from: customTemplateData),
                       let imageMarker = customTemplate.imageMarker, !imageMarker.isEmpty {
                        // Use custom imageMarker - replace {prompt} placeholder with actual input
                        processedInput = imageMarker.replacingOccurrences(of: "{prompt}", with: input)
                        print("📷 Using custom image marker template")
                    } else {
                        // For native mtmd path: DON'T add image markers here!
                        // The mtmd library handles image embedding via <__media__> marker internally,
                        // and getVisionPromptParts() handles the prompt formatting.
                        // Adding markers here causes them to appear as literal text in the prompt.
                        processedInput = input
                    }

                    // Log for debugging
                    print("📷 Processing image for vision model: \(modelName)")
                    print("📷 Image size: \(targetSize)")
                    print("📷 User prompt: \(input.prefix(100))...")

                    // Clear repetition detection for image queries
                    self.recentTokens.removeAll()
                    self.recentPhrases.removeAll()
                }
            } else {
                // Non-vision model with image - warn the user
                processedInput = "[Note: This model doesn't support images. Proceeding with text only.]\n\(input)"
            }
        }
        
        // If we have image embedding, use the multimodal response method
        if let imageData = imageEmbedding {
            await respondWithImage(to: processedInput, imageData: imageData)
        } else {
            // Regular text-only response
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
                await setOutput(to: trimmedOutput.isEmpty ? "..." : trimmedOutput)
                return output
            }
        }
    }

    private func resizeImage(_ image: NSImage, to size: CGSize) -> NSImage? {
        // Create a new image with the target size
        let newImage = NSImage(size: size)
        
        newImage.lockFocus()
        
        // Fill with white background (some models expect this)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        
        // Calculate aspect-fit rect
        let aspectRatio = image.size.width / image.size.height
        var drawRect = NSRect(origin: .zero, size: size)
        
        if aspectRatio > 1 {
            // Landscape image
            drawRect.size.height = size.width / aspectRatio
            drawRect.origin.y = (size.height - drawRect.size.height) / 2
        } else {
            // Portrait image
            drawRect.size.width = size.height * aspectRatio
            drawRect.origin.x = (size.width - drawRect.size.width) / 2
        }
        
        // Draw the image centered
        image.draw(in: drawRect, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0)
        
        newImage.unlockFocus()
        
        return newImage
    }
    #endif
    
    // MARK: - Multimodal/Vision Support
    //
    // Uses llama.cpp native multimodal APIs (mtmd/clip) for vision processing
    // Requires: 1) llama.xcframework built with multimodal support
    //           2) mmproj file downloaded for the vision model
    //

    /// Multimodal context for vision processing
    private var multimodalContext: MultimodalContext?

    /// Get the model name from the path for mmproj lookup
    private var currentModelName: String {
        let pathString = String(cString: path)
        let url = URL(fileURLWithPath: pathString)
        return url.lastPathComponent  // e.g., "gemma-3-4b-it-Q4_K_M.gguf"
    }

    /// Track if mmproj loading failed (vs not being configured)
    private var mmprojLoadFailed = false

    /// Initialize multimodal context if mmproj is available for this model
    @MainActor
    private func initializeMultimodalIfNeeded() -> Bool {
        guard multimodalContext == nil else { return true }
        guard let model = model else { return false }

        let manager = LlamaMultimodalManager.shared
        let modelName = currentModelName
        guard let mmprojPath = manager.getMmprojPath(forModel: modelName) else {
            print("⚠️ No mmproj file associated with model: \(modelName)")
            mmprojLoadFailed = false
            return false
        }

        #if os(iOS)
        // On iOS, use fewer threads to reduce memory pressure
        let threadCount = min(4, Int32(ProcessInfo.processInfo.activeProcessorCount))
        #else
        let threadCount = Int32(ProcessInfo.processInfo.activeProcessorCount)
        #endif

        multimodalContext = MultimodalContext(
            mmprojPath: mmprojPath,
            model: model,
            useGPU: true,
            threads: threadCount
        )

        if multimodalContext == nil {
            mmprojLoadFailed = true
            print("❌ Failed to initialize multimodal context - check model/mmproj compatibility")
        }

        return multimodalContext != nil
    }

    /// Check if vision/multimodal is available for this model
    @MainActor
    public var isVisionAvailable: Bool {
        guard isLocalVisionEnabled else { return false }
        let manager = LlamaMultimodalManager.shared
        return manager.modelHasVisionSupport(currentModelName) && model != nil
    }

    /// Respond to a prompt with an attached image
    /// Uses llama.cpp's native multimodal support (mtmd/clip)
    /// Following LocalLLMClient pattern: decode text BEFORE image, then image, then text AFTER
    private func respondWithImage(to input: String, imageData: Data) async {
        // Early cancellation check
        guard !Task.isCancelled else { return }

        // Check if multimodal is available
        let initialized = await MainActor.run { initializeMultimodalIfNeeded() }
        guard initialized, let mmCtx = multimodalContext else {
            // Show different messages based on whether mmproj failed to load vs not configured
            let modelName = currentModelName.replacingOccurrences(of: ".gguf", with: "")
            let loadFailed = await MainActor.run { mmprojLoadFailed }

            let guidance: String
            if loadFailed {
                // The mmproj file was found but failed to load
                // This is usually due to model/mmproj incompatibility, not memory
                guidance = """
                **Vision loading failed for \(modelName)**

                The mmproj file couldn't be loaded. Common causes:

                1. **Model mismatch** - The mmproj may not be compatible with this model variant
                   - Each model size (1B, 4B, etc.) typically needs its own matching mmproj
                   - Check that you've associated the correct mmproj for \(modelName)

                2. **Corrupted file** - Try re-downloading the mmproj file

                3. **Memory pressure** - Close other apps and try again

                Go to **Settings → Model Management → Vision Models** to check your mmproj configuration.
                """
            } else {
                guidance = """
                **Vision not available for \(modelName)**

                To enable image understanding for this model:

                1. Go to **Settings → Model Management**
                2. Scroll down to **Vision Models (mmproj)**
                3. Download an mmproj file (e.g., gemma-3-4b-mmproj for Gemma 3 models)
                4. Long-press on your model and select **Set Vision Model**
                5. Choose the downloaded mmproj to associate with this model

                After setup, you'll be able to send images with your prompts.
                """
            }
            await setOutput(to: guidance)
            return
        }

        guard let model = model else {
            await setOutput(to: "❌ Model not loaded")
            return
        }

        // Create bitmap from image data
        guard let (bitmap, width, height) = mmCtx.createBitmap(from: imageData) else {
            await setOutput(to: "❌ Failed to process image")
            return
        }
        defer { mmCtx.freeBitmap(bitmap) }

        print("📷 Processing image: \(width)x\(height)")

        // Build the full prompt with the image marker embedded
        let fullPrompt = getVisionPrompt(input)
        print("📷 Full prompt: \(fullPrompt.prefix(150))...")

        // Tokenize the full prompt (which includes the image marker)
        guard let chunks = mmCtx.tokenize(fullPrompt: fullPrompt, bitmap: bitmap) else {
            await setOutput(to: "❌ Failed to tokenize image and text")
            return
        }
        defer { mmCtx.freeChunks(chunks) }

        // Create llama context for generation
        guard let llamaCtx = llama_init_from_model(model, params) else {
            await setOutput(to: "❌ Failed to create llama context")
            return
        }
        defer { llama_free(llamaCtx) }

        let batchSize = Int32(min(512, Int(params.n_ctx)))

        // Decode ALL chunks (text and image) in order
        guard let currentPosition = mmCtx.decodeAllChunks(
            chunks: chunks,
            llamaContext: llamaCtx,
            model: model,
            batchSize: batchSize
        ) else {
            await setOutput(to: "❌ Failed to decode prompt into context")
            return
        }

        print("📷 Total context ready, generating from position: \(currentPosition)")

        // Now generate response using the context with image embeddings
        await generateMultimodalResponse(
            context: llamaCtx,
            startPosition: currentPosition,
            input: input
        )
    }

    /// Build the full vision prompt with the image marker embedded
    /// The marker is <__media__> which mtmd will replace with image embeddings
    private func getVisionPrompt(_ input: String) -> String {
        let modelName = String(cString: path).lowercased()
        let marker = MultimodalContext.defaultMarker  // <__media__>
        print("📷 Vision prompt format for model: \(modelName), marker: \(marker)")

        if modelName.contains("gemma-3") || modelName.contains("gemma3") {
            // Gemma 3: <start_of_turn>user\n<image>prompt<end_of_turn>\n<start_of_turn>model\n
            return "<start_of_turn>user\n\(marker)\n\(input)<end_of_turn>\n<start_of_turn>model\n"
        } else if modelName.contains("llava-v1.6") || modelName.contains("llava-1.6") {
            // LLaVA 1.6: <|im_start|>user\n<image>prompt<|im_end|>\n<|im_start|>assistant\n
            return "<|im_start|>user\n\(marker)\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        } else if modelName.contains("llava") {
            // Standard LLaVA: USER: <image>prompt\nASSISTANT:
            return "USER: \(marker)\n\(input)\nASSISTANT:"
        } else if modelName.contains("minicpm") {
            // MiniCPM-V
            return "<用户>\(marker)\n\(input)<AI>"
        } else if modelName.contains("qwen3.5") || modelName.contains("qwen-3.5") {
            // Qwen 3.5 vision uses ChatML format with image marker
            return "<|im_start|>user\n\(marker)\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        } else if modelName.contains("qwen2-vl") || modelName.contains("qwen-vl") {
            // Qwen2-VL
            return "<|im_start|>user\n\(marker)\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        } else if modelName.contains("llama-3.2-vision") || modelName.contains("llama3.2-vision") {
            // Llama 3.2 Vision
            return "<|start_header_id|>user<|end_header_id|>\n\n\(marker)\n\(input)<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n"
        } else if modelName.contains("smolvlm") {
            // SmolVLM uses IDEFICS-3 format
            return "<|im_start|>User: \(marker)\(input)<end_of_utterance>\n<|im_start|>Assistant:"
        } else {
            // Generic ChatML fallback
            return "<|im_start|>user\n\(marker)\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        }
    }

    /// Generate response after image has been injected into context
    @InferenceActor
    private func generateMultimodalResponse(context: OpaquePointer, startPosition: Int32, input: String) async {
        guard let model = model else { return }

        await MainActor.run { [self] in
            output = ""
        }

        shouldContinuePredicting = true
        clearRepetitionTracking()

        var currentPos = startPosition
        var generatedOutput = ""
        let maxGenerateTokens: Int32 = 2048

        while currentPos < startPosition + maxGenerateTokens && shouldContinuePredicting && !Task.isCancelled {
            // Sample next token
            let samplerParams = llama_sampler_chain_default_params()
            let sampler = llama_sampler_chain_init(samplerParams)
            defer { llama_sampler_free(sampler) }

            llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK))
            llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(temp))

            // Add presence penalty for Qwen 3.5 multimodal responses
            let mmModelName = String(cString: path).lowercased()
            if mmModelName.contains("qwen3.5") || mmModelName.contains("qwen-3.5") || mmModelName.contains("qwen3_5") {
                llama_sampler_chain_add(sampler, llama_sampler_init_penalties(256, 1.0, 0.0, 1.5))
            }

            llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))

            let token = llama_sampler_sample(sampler, context, -1)

            // Check for cancellation
            guard !Task.isCancelled else { break }

            // Decode token to string
            let tokenStr = model.decodeOnly(token)

            // Check for end tokens (EOS and EOT) — always stop
            let eotToken = llama_vocab_eot(llama_model_get_vocab(model))
            if token == model.endToken || (eotToken >= 0 && token == eotToken) {
                break
            }

            // Track for repetition detection
            updateRepetitionTracking(tokenStr)
            if detectRepetition() {
                print("📷 Stopping due to repetition")
                break
            }

            // Check for stop sequence in decoded text
            if let stopSeq = stopSequence, tokenStr.contains(String(cString: Array(stopSeq))) {
                break
            }

            generatedOutput += tokenStr

            // Update UI
            await MainActor.run { [self, generatedOutput] in
                update(tokenStr)
                output = generatedOutput
            }

            // Check for cancellation after async operation
            guard !Task.isCancelled && shouldContinuePredicting else { break }

            // Prepare next batch with the generated token
            var nextBatch = llama_batch_init(1, 0, 1)
            nextBatch.add(token, currentPos, [0], true)

            guard llama_decode(context, nextBatch) == 0 else {
                llama_batch_free(nextBatch)
                break
            }
            llama_batch_free(nextBatch)

            currentPos += 1
        }

        // Finalize output - only if not cancelled
        guard !Task.isCancelled else { return }

        await MainActor.run { [self, generatedOutput] in
            update(nil)
            // Strip thinking blocks from multimodal output before display and history
            let cleaned = removeThinkText(from: generatedOutput, isFinal: true)
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            output = trimmed.isEmpty ? "..." : trimmed

            // Add cleaned output to history (no thinking blocks)
            history.append(Chat(role: .user, content: "[Image attached] \(input)"))
            history.append(Chat(role: .bot, content: trimmed))
        }
    }


    open func respond(to input: String) async {
        await respond(to: input) { [self] response in
            await setOutput(to: "")
            // Accumulate raw output separately so removeThinkText (inside setOutput)
            // can always see the full <think>...</think> block structure.
            // Previously we did `output + responseDelta` where `output` was already cleaned,
            // which stripped <think> but then leaked inner thinking content since </think>
            // had no matching opening tag.
            var rawOutput = ""
            for await responseDelta in response {
                update(responseDelta)
                rawOutput += responseDelta
                await setOutput(to: rawOutput)
            }
            update(nil)
            // Apply removeThinkText to complete raw output for final clean result
            let cleanedOutput = removeThinkText(from: rawOutput, isFinal: true)
            let trimmedOutput = cleanedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            await setOutput(to: trimmedOutput.isEmpty ? "..." : trimmedOutput)
            return output
        }
    }

    private var multibyteCharacter: [CUnsignedChar] = []
    private func decode(_ token: Token) -> String {
        guard let model = model else { return "" }

        // Add bounds checking to prevent crashes
        guard token >= 0 && token < llama_vocab_n_tokens(llama_model_get_vocab(model)) else {
            print("⚠️ Invalid token ID: \(token). Skipping.")
            return ""
        }

        return model.decode(token, with: &multibyteCharacter)
    }
    
    public func decode(_ tokens: [Token]) -> String {
        guard let model = model else { return "" }
        return tokens.map({model.decodeOnly($0)}).joined()
    }
    
    @inlinable
    public func encode(_ text: borrowing String) -> [Token] {
        guard let model = model else { return [] }
        return model.encode(text)
    }

    private static func getPlatformContextLimit() -> Int {
        #if os(macOS)
        return 20000  // 20k tokens on macOS
        #else
        if isRunningInAppIntent() {
            return 2048   // 2k tokens for Siri
        } else {
            // Reduced from 5120 to 4096 for better memory stability on iOS
            // This reduces KV cache size by ~20%, helping prevent OOM crashes
            return 4096   // 4k tokens for iOS app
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

extension Model {
    public var endToken: Token { llama_vocab_eos(llama_model_get_vocab(self)) }
    public var newLineToken: Token { llama_vocab_nl(llama_model_get_vocab(self)) }
    
    public func shouldAddBOS() -> Bool {
        let addBOS = llama_vocab_get_add_bos(llama_model_get_vocab(self));
        guard !addBOS else {
            return llama_vocab_type(self) == LLAMA_VOCAB_TYPE_SPM
        }
        return addBOS
    }
    
    public func decodeOnly(_ token: Token) -> String {
        var nothing: [CUnsignedChar] = []
        return decode(token, with: &nothing)
    }
    
    public func decode(_ token: Token, with multibyteCharacter: inout [CUnsignedChar]) -> String {
        // Add bounds checking to prevent crashes
        guard token >= 0 && token < llama_vocab_n_tokens(llama_model_get_vocab(self)) else {
            print("⚠️ Invalid token ID in decode: \(token). Returning empty string.")
            return ""
        }

        var bufferLength = 16
        var buffer: [CChar] = .init(repeating: 0, count: bufferLength)
        // special=true so that special tokens (EOS, EOT, <|im_end|>, etc.) are decoded
        // to their text representation instead of crashing or returning empty.
        // cleanOutput() handles stripping any template tokens from the actual output.
        let actualLength = Int(llama_token_to_piece(llama_model_get_vocab(self), token, &buffer, Int32(bufferLength), 0, true))
        guard 0 != actualLength else { return "" }
        if actualLength < 0 {
            bufferLength = -actualLength
            buffer = .init(repeating: 0, count: bufferLength)
            llama_token_to_piece(llama_model_get_vocab(self), token, &buffer, Int32(bufferLength), 0, true)
        } else {
            buffer.removeLast(bufferLength - actualLength)
        }
        if multibyteCharacter.isEmpty, let decoded = String(cString: buffer + [0], encoding: .utf8) {
            return decoded
        }
        multibyteCharacter.append(contentsOf: buffer.map { CUnsignedChar(bitPattern: $0) })
        guard let decoded = String(data: .init(multibyteCharacter), encoding: .utf8) else { return "" }
        multibyteCharacter.removeAll(keepingCapacity: true)
        return decoded
    }

    public func encode(_ text: borrowing String, addBOS: Bool? = nil) -> [Token] {
        // Use the model's metadata to decide whether to add BOS, unless explicitly overridden
        let shouldAddBOS: Bool
        if let addBOS = addBOS {
            shouldAddBOS = addBOS
        } else {
            // Respect the model's metadata: only add BOS for SPM vocabularies when metadata says to
            let metadataBOS = llama_vocab_get_add_bos(llama_model_get_vocab(self))
            if metadataBOS {
                shouldAddBOS = llama_vocab_type(llama_model_get_vocab(self)) == LLAMA_VOCAB_TYPE_SPM
            } else {
                shouldAddBOS = false
            }
        }
        // Use utf8.count for the byte length WITHOUT the null terminator.
        // cString(using:).count includes the null terminator, which caused llama_tokenize
        // to process the \0 byte as text, producing a stray token (e.g., token 188 on Qwen 3.5)
        // that confused the model into immediately generating EOS.
        let count = Int32(text.utf8.count)
        var tokenCount = count + 1
        let cTokens = UnsafeMutablePointer<llama_token>.allocate(capacity: Int(tokenCount)); defer { cTokens.deallocate() }
        // parse_special=true so that special tokens like <|im_start|>, <|im_end|>, <end_of_turn>, etc.
        // are tokenized as single special tokens rather than being split into individual characters.
        // Without this, models like Qwen 3.5 can't recognize the chat template structure.
        tokenCount = llama_tokenize(llama_model_get_vocab(self), text, count, cTokens, tokenCount, shouldAddBOS, true)
        let tokens = (0..<Int(tokenCount)).map { cTokens[$0] }
        return tokens
    }
}

private class Context {
    let pointer: OpaquePointer
    init?(_ model: Model, _ params: llama_context_params) {
        guard let ptr = llama_init_from_model(model, params) else {
            return nil
        }
        self.pointer = ptr
    }
    deinit {
        llama_free(pointer)
    }
    func decode(_ batch: llama_batch) -> Bool {
        guard llama_decode(pointer, batch) == 0 else { 
            print("Error: llama_decode failed - context may be full or corrupted")
            return false
        }
        return true
    }
}

extension llama_batch {
    mutating func clear() {
        self.n_tokens = 0
    }
    
    mutating func add(_ token: Token, _ position: Int32, _ ids: [Int], _ logit: Bool) {
        let i = Int(self.n_tokens)
        self.token[i] = token
        self.pos[i] = position
        self.n_seq_id[i] = Int32(ids.count)
        if let seq_id = self.seq_id[i] {
            for (j, id) in ids.enumerated() {
                seq_id[j] = Int32(id)
            }
        }
        self.logits[i] = logit ? 1 : 0
        self.n_tokens += 1
    }
}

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

public enum Role: Codable, Sendable {
    case user
    case bot
}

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
        // Updated DeepSeek template for R1 models
        return Template(
            system: ("<｜begin▁of▁sentence｜>", "\n\n"),
            user: ("User: ", "\n\n"),
            bot: ("Assistant:", "\n\n"),
            stopSequence: "<｜end▁of▁sentence｜>",
            systemPrompt: systemPrompt
        )
    }
    
    public static func deepseekR1(_ systemPrompt: String? = nil) -> Template {
        // DeepSeek R1 specific template with thinking support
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
        // Qwen 3.5 uses standard ChatML format.
        // IMPORTANT: Unlike Qwen 3, Qwen 3.5 does NOT support /think and /no_think soft switches.
        //
        // Non-thinking mode (default):
        //   Prefix the assistant turn with an empty think block: <think>\n</think>\n\n
        //   This is the standard Qwen 3.5 technique equivalent to enable_thinking=False
        //   in the Jinja chat template. It prevents the model from entering the thinking phase.
        //
        // Thinking mode:
        //   Use standard assistant prefix. Model will generate <think>...</think> before response.
        //   removeThinkText() strips thinking blocks, showing only the final answer.
        //
        // Recommended sampling params (set in init):
        //   Non-thinking: temperature=0.7, top_p=0.8, top_k=20, presence_penalty=1.5
        //   Thinking:     temperature=1.0, top_p=0.95, top_k=20, presence_penalty=1.5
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
        // Gemma 3 chat template: <bos><start_of_turn>role\ncontent<end_of_turn>\n
        // The model expects the template structure but generates content without tags
        let defaultSystemPrompt = systemPrompt ?? "You are a helpful, friendly, and concise AI assistant."

        print("✅ [TEMPLATE] Creating Gemma template")

        return Template(
            prefix: "<bos>",
            system: ("<start_of_turn>system\n", "<end_of_turn>\n"),
            user: ("<start_of_turn>user\n", "<end_of_turn>\n"),
            bot: ("<start_of_turn>model\n", "<end_of_turn>\n"),  // Suffix used for history messages; stop sequence handles current generation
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

// Custom template for user overrides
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

/// Per-model sampling parameter overrides stored in UserDefaults as "ModelParams_<modelName>"
/// When nil/absent, the model-specific defaults from LLM.swift are used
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

    /// Save to UserDefaults for a specific model
    public func save(for modelName: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "ModelParams_\(modelName)")
        }
    }

    /// Load from UserDefaults for a specific model (nil if not customized)
    public static func load(for modelName: String) -> ModelSamplingParams? {
        guard let data = UserDefaults.standard.data(forKey: "ModelParams_\(modelName)") else { return nil }
        return try? JSONDecoder().decode(ModelSamplingParams.self, from: data)
    }

    /// Remove custom params for a model (revert to defaults)
    public static func remove(for modelName: String) {
        UserDefaults.standard.removeObject(forKey: "ModelParams_\(modelName)")
    }
}

public enum Quantization: String {
    case IQ1_S
    case IQ1_M
    case IQ2_XXS
    case IQ2_XS
    case IQ2_S
    case IQ2_M
    case Q2_K_S
    case Q2_K
    case IQ3_XXS
    case IQ3_XS
    case IQ3_S
    case IQ3_M
    case Q3_K_S
    case Q3_K_M
    case Q3_K_L
    case IQ4_XS
    case IQ4_NL
    case Q4_0
    case Q4_1
    case Q4_K_S
    case Q4_K_M
    case Q5_0
    case Q5_1
    case Q5_K_S
    case Q5_K_M
    case Q6_K
    case Q8_0
}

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
        let downloadURLPattern = #"(?<=href=").*\.gguf\?download=true"#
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

