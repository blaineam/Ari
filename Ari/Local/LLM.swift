import Foundation
import llama
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

public typealias Token = llama_token
public typealias Model = OpaquePointer
public struct Chat: Identifiable, Hashable, Codable {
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
            guard let template else {
                preprocess = { input, _ in return input }
                stopSequence = nil
                stopSequenceLength = 0
                return
            }
            preprocess = template.preprocess
            if let stopSequence = template.stopSequence?.utf8CString {
                self.stopSequence = stopSequence
                stopSequenceLength = stopSequence.count - 1
            } else {
                stopSequence = nil
                stopSequenceLength = 0
            }
        }
    }
    
    public var seed: UInt32
    public var topK: Int32
    public var topP: Float
    public var temp: Float
    public var historyLimit: Int
    public var path: [CChar]
    
    public func removeThinkText(from string: String) -> String {
        guard let startRange = string.range(of: "<think>") else { return string }
        let startIndex = startRange.upperBound
        
        if let endRange = string.range(of: "</think>", range: startIndex..<string.endIndex) {
            let result = string.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: "")
            return removeThinkText(from: result) // Handle nested cases recursively
        } else {
            return String(string[..<startRange.lowerBound])
        }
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
            "<</think>",
            "<<think>",
            "<</response>",
            "<?</＞>",
            "<</＞",
            "<｜end▁of▁sentence｜>",
            "<｜begin▁of▁sentence｜>",
            "<｜Assistant｜>",
            "<｜User｜>",
//            "<im_end>",
//            "<im__end>",
//            "<|im__end|>",
//            "<im_start>assistant",
            "<|im__start|>assistant",
//            "<im_start>system",
            "<|im__start|>system",
//            "<im_start>user",
            "<|im__start|>user",
//            "<im_start>",
//            "<im__start>",
            "<|im__start|>",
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
        // Using llama.cpp b6488 which has working Metal shaders for iOS 18.2+/A19 Pro
        #if targetEnvironment(simulator)
        modelParams.n_gpu_layers = 0  // No GPU on simulator
        #else
        modelParams.n_gpu_layers = 99  // Use Metal GPU on all devices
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
        
        // Check if this is a vision model and load mmproj if needed
        let modelName = path.lowercased()
        let isVisionModel = modelName.contains("gemma-3") || modelName.contains("gemma3") || 
                           modelName.contains("vision") || modelName.contains("llava")
        
        if isVisionModel {
            // Load the mmproj file for vision support
            if let mmprojPath = Bundle.main.path(forResource: "mmproj-google_gemma-3-4b-it-f16", ofType: "gguf") {
                var mmprojParams = llama_model_default_params()
                mmprojParams.use_mmap = true
                
                let mmprojModel = llama_model_load_from_file(mmprojPath, mmprojParams)
                if mmprojModel != nil {
                    self.clipModel = mmprojModel
                    print("Loaded mmproj file for vision support")
                }
            }
        }
        
        // Auto-select template based on model name
        if modelName.contains("deepseek-r1") || modelName.contains("deepseek_r1") {
            self.template = Template.deepseekR1()
        } else if modelName.contains("deepseek") {
            self.template = Template.deepseek()
        } else if modelName.contains("qwen3") || modelName.contains("qwen-3") {
            let hasThinking = modelName.contains("thinking") || modelName.contains("2507")
            self.template = Template.qwen3(nil, hasThinking)
        } else if modelName.contains("llama") {
            self.template = Template.llama()
        } else if modelName.contains("mistral") {
            self.template = Template.mistral
        } else if modelName.contains("alpaca") {
            self.template = Template.alpaca()
        } else {
            // Default to ChatML template
            self.template = Template.chatML()
        }
        
        // Check for custom template override
        if let customTemplateData = UserDefaults.standard.data(forKey: "CustomTemplate_\(modelName)"),
           let customTemplate = try? JSONDecoder().decode(CustomTemplate.self, from: customTemplateData) {
            self.template = Template(
                prefix: customTemplate.prefix,
                system: (customTemplate.systemPrefix, customTemplate.systemSuffix),
                user: (customTemplate.userPrefix, customTemplate.userSuffix),
                bot: (customTemplate.botPrefix, customTemplate.botSuffix),
                stopSequence: customTemplate.stopSequence,
                systemPrompt: customTemplate.systemPrompt
            )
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
        // Use platform limit as the primary determinant, ignoring the passed maxTokenCount default
        let modelContextLimit = Int(llama_model_n_ctx_train(model))
        let platformContextLimit = LLM.getPlatformContextLimit()
        // Use platform limit (which is memory-aware) rather than the arbitrary default
        self.maxTokenCount = min(platformContextLimit, modelContextLimit)

        print("📊 Context configuration:")
        print("   Model context limit: \(modelContextLimit)")
        print("   Platform context limit: \(platformContextLimit)")
        print("   Using context size: \(self.maxTokenCount)")

        params.n_ctx = UInt32(self.maxTokenCount)

        #if os(macOS)
        params.n_batch = min(512, params.n_ctx)
        params.n_ubatch = min(512, params.n_ctx)
        #else
        // iOS optimizations for memory efficiency
        params.n_batch = min(128, params.n_ctx)   // Smaller batch for iOS
        params.n_ubatch = min(128, params.n_ctx)  // Smaller micro-batch

        // Flash attention enabled - using llama.cpp b6488 which works on iOS 26+/A19 Pro
        params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        print("   Flash attention: enabled")
        print("   Batch size: \(params.n_batch)")
        #endif

        params.n_threads = processorCount
        params.n_threads_batch = processorCount
        self.model = model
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
        
        // Only free the batch if we have a valid model (batch was actually allocated)
        if model != nil && batch.token != nil {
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
        // Reset preprocess to default
        self.preprocess = { input, _ in return input }
        self.template = nil
        
        // Only free/reinit backend if we actually had a model
        if model != nil {
            // Force backend cleanup to free any cached memory
            llama_backend_free()
            
            // Re-initialize backend for next model load
            llama_backend_init()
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
    
    private var shouldContinuePredicting = false
    public func stop() {
        shouldContinuePredicting = false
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
        
        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK))
        llama_sampler_chain_add(sampler, llama_sampler_init_min_p(0.0, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(temp))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))
        
        // Add DRY (Don't Repeat Yourself) sampler with proper configuration
        // Parameters: vocab, dry_k, dry_base, dry_mult, dry_allowed_length, dry_penalty_last_n, seq_breakers, num_breakers
        // dry_k: Number of top k tokens to consider for DRY penalty (4)
        // dry_base: Base multiplier for DRY penalty (1.75) 
        // dry_mult: Multiplier for how much to amplify the penalty for repetitive patterns (3.0)
        // dry_allowed_length: Allowed length before applying penalty (2)
        // dry_penalty_last_n: How many recent tokens to check (-1 = all)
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
                    // Check model type for stronger DRY settings
                    let modelNameStr = String(cString: path).lowercased()
                    if modelNameStr.contains("deepseek") || modelNameStr.contains("qwen") {
                        // Much stronger DRY for DeepSeek and Qwen models
                        llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 8, 2.5, 5.0, 4, 512, pointerArray, 0))
                    } else {
                        // Standard DRY penalties for other models
                        llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, pointerArray, 0))
                    }
                }
            }
        } else {
            // Even without stop sequence, add DRY sampler with no sequence breakers
            let modelNameStr = String(cString: path).lowercased()
            if modelNameStr.contains("deepseek") || modelNameStr.contains("qwen") {
                // Much stronger DRY for DeepSeek and Qwen models
                llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 8, 2.5, 5.0, 4, 512, nil, 0))
            } else {
                // Standard DRY penalties for other models
                llama_sampler_chain_add(sampler,llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, nil, 0))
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

    /// Predict next token for vision/multimodal generation
    /// Used after evalChunks which has already decoded all input chunks
    @InferenceActor
    private func predictNextTokenForVision() async -> Token {
        guard shouldContinuePredicting, let model = model else { return 0 }
        let samplerParams = llama_sampler_chain_default_params()
        let sampler = llama_sampler_chain_init(samplerParams)

        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK))
        llama_sampler_chain_add(sampler, llama_sampler_init_min_p(0.0, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(temp))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))

        // Add DRY sampler
        let modelNameStr = String(cString: path).lowercased()
        if modelNameStr.contains("deepseek") || modelNameStr.contains("qwen") {
            llama_sampler_chain_add(sampler, llama_sampler_init_dry(llama_model_get_vocab(model), 8, 2.5, 5.0, 4, 512, nil, 0))
        } else {
            llama_sampler_chain_add(sampler, llama_sampler_init_dry(llama_model_get_vocab(model), 4, 1.75, 3.0, 2, 256, nil, 0))
        }

        // Sample from position -1 (last logits position after evalChunks)
        let token = llama_sampler_sample(sampler, context.pointer, -1)
        llama_sampler_free(sampler)

        // Add the token to batch and decode for next iteration
        batch.clear()
        batch.add(token, currentCount, [0], true)
        guard context.decode(batch) else {
            return 0
        }
        return token
    }

    private var currentCount: Int32!
    private var decoded = ""
    
    // Repetition detection variables
    private var recentTokens: [String] = []
    private var recentPhrases: [String] = []
    private var recentOutput: String = ""  // Track raw output for character-level detection
    private let maxRecentTokens = 150
    private let maxRecentPhrases = 30
    private let maxRecentOutput = 2000  // Characters to track
    private let repetitionThreshold = 2  // Lowered - catch loops faster
    private let phraseLength = 5  // Length of phrase to check for repetition

    open func recoverFromLengthy(_ input: borrowing String, to output:  borrowing AsyncStream<String>.Continuation) {
        output.yield("tl;dr")
    }

    private func detectRepetition() -> Bool {
        // Check for exact token repetition
        guard recentTokens.count >= phraseLength else { return false }

        // Get the last phrase
        let lastPhrase = recentTokens.suffix(phraseLength).joined()

        // Check for phrase-level repetition
        var repetitionCount = 0
        for phrase in recentPhrases {
            if phrase == lastPhrase {
                repetitionCount += 1
                if repetitionCount >= repetitionThreshold {
                    print("Repetition detected: '\(lastPhrase)' repeated \(repetitionCount + 1) times")
                    return true
                }
            }
        }

        // Check for immediate repetition pattern (e.g., "the the the")
        if recentTokens.count >= phraseLength * 2 {
            let recentWords = Array(recentTokens.suffix(phraseLength * 2))
            let firstHalf = recentWords.prefix(phraseLength).joined()
            let secondHalf = recentWords.suffix(phraseLength).joined()

            if firstHalf == secondHalf {
                print("Immediate repetition detected: '\(firstHalf)'")
                return true
            }
        }

        // Check for single token repetition (e.g., same word repeated many times)
        if recentTokens.count >= 10 {
            let lastToken = recentTokens.last!
            let lastTenTokens = recentTokens.suffix(10)
            let sameTokenCount = lastTenTokens.filter { $0 == lastToken }.count

            if sameTokenCount >= 6 {  // Lowered threshold
                print("Single token repetition detected: '\(lastToken)' repeated \(sameTokenCount) times in last 10 tokens")
                return true
            }
        }

        // Check for longer pattern repetition (10-20 tokens)
        if recentTokens.count >= 40 {
            for patternLength in [10, 15, 20] {
                let lastPattern = Array(recentTokens.suffix(patternLength))
                let precedingTokens = Array(recentTokens.suffix(patternLength * 2).prefix(patternLength))
                if lastPattern == precedingTokens {
                    print("Long pattern repetition detected: \(patternLength) tokens repeating")
                    return true
                }
            }
        }

        // Check for character-level repetition (catches "..." loops, emoji loops, etc.)
        if recentOutput.count >= 100 {
            // Check for repeating substrings of various lengths
            for substringLength in [10, 20, 30, 50] {
                if recentOutput.count >= substringLength * 3 {
                    let lastChunk = String(recentOutput.suffix(substringLength))
                    let searchRange = String(recentOutput.suffix(substringLength * 3).prefix(substringLength * 2))
                    // Count occurrences
                    var count = 0
                    var searchStart = searchRange.startIndex
                    while let range = searchRange.range(of: lastChunk, range: searchStart..<searchRange.endIndex) {
                        count += 1
                        searchStart = range.upperBound
                        if count >= 2 {
                            print("Character-level repetition detected: '\(lastChunk.prefix(30))...' repeated \(count + 1) times")
                            return true
                        }
                    }
                }
            }
        }

        // Check for alternating pattern (A B A B A B)
        if recentTokens.count >= 6 {
            let last6 = Array(recentTokens.suffix(6))
            if last6[0] == last6[2] && last6[2] == last6[4] &&
               last6[1] == last6[3] && last6[3] == last6[5] &&
               last6[0] != last6[1] {
                print("Alternating pattern detected: '\(last6[0])' and '\(last6[1])' alternating")
                return true
            }
        }

        return false
    }

    private func updateRepetitionTracking(_ token: String) {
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
        
        // Try to create context, handle memory allocation failure
        guard let newContext = Context(model, params) else {
            output.yield("Error: Insufficient memory to create context. Try using a smaller model or reducing context size.")
            return false
        }
        context = newContext
        var tokens = encode(input)
        var initialCount = tokens.count
        currentCount = Int32(initialCount)
        if maxTokenCount <= currentCount {
            while !history.isEmpty && maxTokenCount <= currentCount {
                history.removeFirst(min(2, history.count))
                tokens = encode(preprocess(self.input, history))
                initialCount = tokens.count
                currentCount = Int32(initialCount)
            }
            if maxTokenCount <= currentCount {
                isFull = true
                recoverFromLengthy(input, to: output)
                return false
            }
        }
        for (i, token) in tokens.enumerated() {
            batch.n_tokens = Int32(i)
            batch.add(token, batch.n_tokens, [0], i == initialCount - 1)
        }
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
            input = preprocess(self.input, history)
        } else {
            response.scoup(response.count / 3)
            input = preprocess(self.input, history)
            input += response.joined()
        }
        let rest = getResponse(from: input)
        for await restDelta in rest {
            output.yield(restDelta)
        }
    }
    
    private func process(_ token: Token, to output: borrowing AsyncStream<String>.Continuation) -> Bool {
        struct saved {
            static var stopSequenceEndIndex = 0
            static var letters: [CChar] = []
        }
        guard let model = model, token != model.endToken else { return false }
        var word = decode(token)
        
        // Track token for repetition detection
        updateRepetitionTracking(word)
        
        // Check for repetitive patterns
        if detectRepetition() {
            print("Stopping generation due to repetition")
            output.yield("\n[Generation stopped: Repetitive output detected]")
            return false
        }
        
        guard let stopSequence else { output.yield(word); return true }
        var found = 0 < saved.stopSequenceEndIndex
        var letters: [CChar] = []
        for letter in word.utf8CString {
            guard letter != 0 else { break }
            if letter == stopSequence[saved.stopSequenceEndIndex] {
                saved.stopSequenceEndIndex += 1
                found = true
                saved.letters.append(letter)
                guard saved.stopSequenceEndIndex == stopSequenceLength else { continue }
                saved.stopSequenceEndIndex = 0
                saved.letters.removeAll()
                return false
            } else if found {
                saved.stopSequenceEndIndex = 0
                if !saved.letters.isEmpty {
                    word = String(cString: saved.letters + [0]) + word
                    saved.letters.removeAll()
                }
                output.yield(word)
                return true
            }
            letters.append(letter)
        }
        if !letters.isEmpty { output.yield(found ? String(cString: letters + [0]) : word) }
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
        let processedInput = preprocess(input, history)
        let response = getResponse(from: processedInput)
        let output = await makeOutputFrom(response)
        history += [Chat(role: .user, content: input),
                    Chat(role: .bot, content: output)]
        let historyCount = history.count
        if historyLimit < historyCount {
            history.removeFirst(min(2, historyCount))
        }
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
                               modelName.contains("moondream") || modelName.contains("llama-3.2-vision")
            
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
                } else if modelName.contains("qwen2-vl") {
                    // Qwen2-VL supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("llama-3.2-vision") {
                    // Llama 3.2 Vision models
                    targetSize = CGSize(width: 560, height: 560)
                } else {
                    // Default size for other vision models
                    targetSize = CGSize(width: 512, height: 512)
                }
                
                let resizedImage = resizeImage(image, to: targetSize)
                
                // Process image for embedding
                if let imageData = resizedImage?.jpegData(compressionQuality: 0.9) {
                    imageEmbedding = imageData

                    // DON'T add image markers here - mtmd tokenizer handles marker placement
                    // The marker (<__media__>) is added by mtmd_tokenize in LlamaMultimodal.swift
                    // Adding markers here would create double markers and confuse the model
                    processedInput = input

                    // Log for debugging
                    print("Processing image for vision model: \(modelName)")
                    print("Image size: \(targetSize)")
                    print("Prompt (markers added by mtmd): \(processedInput.prefix(100))...")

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
                for await responseDelta in response {
                    update(responseDelta)
                    await setOutput(to: output + responseDelta)
                }
                update(nil)
                let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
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
                               modelName.contains("moondream") || modelName.contains("llama-3.2-vision")
            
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
                } else if modelName.contains("qwen2-vl") {
                    // Qwen2-VL supports flexible resolutions
                    targetSize = CGSize(width: 448, height: 448)
                } else if modelName.contains("llama-3.2-vision") {
                    // Llama 3.2 Vision models
                    targetSize = CGSize(width: 560, height: 560)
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

                    // DON'T add image markers here - mtmd tokenizer handles marker placement
                    // The marker (<__media__>) is added by mtmd_tokenize in LlamaMultimodal.swift
                    // Adding markers here would create double markers and confuse the model
                    processedInput = input

                    // Log for debugging
                    print("Processing image for vision model: \(modelName)")
                    print("Image size: \(targetSize)")
                    print("Prompt (markers added by mtmd): \(processedInput.prefix(100))...")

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
                for await responseDelta in response {
                    update(responseDelta)
                    await setOutput(to: output + responseDelta)
                }
                update(nil)
                let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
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
    /// Track which mmproj was used to create the context (to detect changes)
    private var loadedMmprojPath: String?

    /// Initialize multimodal context if mmproj is available
    /// Also reinitializes if the mmproj path has changed since last load
    @MainActor
    private func initializeMultimodalIfNeeded() -> Bool {
        guard let model = model else { return false }

        let manager = LlamaMultimodalManager.shared
        guard let mmprojPath = manager.currentMmprojPath else {
            print("⚠️ No mmproj file selected for vision")
            return false
        }

        // Check if we need to (re)initialize - either no context or mmproj changed
        if multimodalContext != nil && loadedMmprojPath == mmprojPath {
            return true  // Already loaded with correct mmproj
        }

        // Clear old context if mmproj changed
        if loadedMmprojPath != nil && loadedMmprojPath != mmprojPath {
            print("🔄 mmproj changed from '\(loadedMmprojPath!)' to '\(mmprojPath)' - reinitializing vision")
            multimodalContext = nil
        }

        // Use CPU for vision encoder on iOS to avoid Metal buffer allocation issues
        // The 800MB+ mmproj model exceeds iOS Metal buffer limits
        #if os(iOS)
        let useGPUForVision = false
        print("📱 iOS: Using CPU for vision encoder (Metal buffer size limit)")
        #else
        let useGPUForVision = true
        #endif

        multimodalContext = MultimodalContext(
            mmprojPath: mmprojPath,
            model: model,
            useGPU: useGPUForVision,
            threads: Int32(ProcessInfo.processInfo.activeProcessorCount)
        )

        if multimodalContext != nil {
            loadedMmprojPath = mmprojPath
            print("✅ Loaded vision context with mmproj: \(mmprojPath)")
        }

        return multimodalContext != nil
    }

    /// Check if vision/multimodal is available
    @MainActor
    public var isVisionAvailable: Bool {
        let manager = LlamaMultimodalManager.shared
        return manager.currentMmprojPath != nil && model != nil
    }

    /// Respond to a prompt with an attached image
    /// Uses llama.cpp's native multimodal support (mtmd/clip)
    /// This properly uses mtmd_helper_eval_chunks to integrate both text and image into the context
    private func respondWithImage(to input: String, imageData: Data) async {
        // Check if multimodal is available
        let initialized = await MainActor.run { initializeMultimodalIfNeeded() }
        guard initialized, let mmCtx = multimodalContext else {
            // No vision support - show clear message and don't process
            let modelName = String(cString: path).components(separatedBy: "/").last ?? "this model"
            await setOutput(to: """
            ⚠️ Vision not available for \(modelName)

            To enable image understanding:
            1. Go to Model Management
            2. Download an mmproj file (e.g., gemma-3-4b-mmproj)
            3. Right-click your model and select "Set Vision Model"
            4. Try your prompt again

            Your prompt: "\(input)"
            """)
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

        // Tokenize text with image - mtmd handles the image marker
        guard let chunks = mmCtx.tokenize(text: input, bitmap: bitmap) else {
            await setOutput(to: "❌ Failed to tokenize image and text")
            return
        }
        defer { mmCtx.freeChunks(chunks) }

        // Create a fresh context for this generation
        guard let newContext = Context(model, params) else {
            await setOutput(to: "❌ Failed to create context")
            return
        }
        context = newContext

        // Reset prediction state
        shouldContinuePredicting = true
        clearRepetitionTracking()

        // Use evalChunks to properly process both text and image chunks through llama_decode
        // This is the key fix - it runs:
        // 1. llama_decode() on text chunks
        // 2. mtmd_encode() on image chunks, then feeds embeddings to llama_decode()
        let newPosition = mmCtx.evalChunks(
            chunks: chunks,
            llamaContext: context.pointer,
            position: 0,
            batchSize: Int32(min(512, params.n_batch))
        )

        if newPosition < 0 {
            await setOutput(to: "❌ Failed to evaluate multimodal chunks")
            context = nil
            return
        }

        print("✅ Multimodal chunks evaluated, starting generation from position \(newPosition)")
        currentCount = newPosition

        // Initialize batch for token generation
        // After evalChunks, logits are ready at position (newPosition - 1)
        // Set up batch.n_tokens so predictNextToken can sample correctly
        batch.clear()
        batch.n_tokens = 1  // Set to 1 so predictNextToken samples at index 0

        // Now generate tokens using the normal sampling loop
        await setOutput(to: "")
        var generatedOutput = ""

        while currentCount < maxTokenCount && shouldContinuePredicting {
            let token = await predictNextTokenForVision()
            guard shouldContinuePredicting else { break }

            // Check for end token
            guard token != model.endToken else { break }

            let word = decode(token)

            // Track for repetition detection
            updateRepetitionTracking(word)
            if detectRepetition() {
                print("Stopping generation due to repetition")
                break
            }

            // Check for stop sequence
            if let stopSeq = stopSequence, word.utf8CString.starts(with: stopSeq.dropLast()) {
                break
            }

            generatedOutput += word
            update(word)
            await setOutput(to: generatedOutput)
            currentCount += 1
        }

        update(nil)
        context = nil

        let trimmedOutput = generatedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedOutput.isEmpty ? "..." : trimmedOutput)

        // Add to history
        history.append(Chat(role: .user, content: "[Image attached] \(input)"))
        history.append(Chat(role: .bot, content: trimmedOutput))
    }

    private func formatPromptForVision(_ input: String) -> String {
        // Format prompt for vision models
        // The image marker is added by the multimodal tokenizer
        return input
    }
    
    open func respond(to input: String) async {
        await respond(to: input) { [self] response in
            await setOutput(to: "")
            for await responseDelta in response {
                update(responseDelta)
                await setOutput(to: output + responseDelta)
            }
            update(nil)
            let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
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
            // Scale context based on device memory for optimal performance
            let physicalMemory = ProcessInfo.processInfo.physicalMemory
            let memoryGB = Double(physicalMemory) / (1024 * 1024 * 1024)

            print("📱 Device memory: \(String(format: "%.1f", memoryGB)) GB")

            // Note: iPhone reports slightly less than marketed RAM (e.g., 11.3GB for 12GB device)
            if memoryGB >= 10 {
                return 8192   // 8k tokens for 12GB devices (iPhone 15/16/17 Pro Max report ~11GB)
            } else if memoryGB >= 7 {
                return 6144   // 6k tokens for 8GB devices (iPhone 15/16/17 Pro report ~7GB)
            } else if memoryGB >= 5 {
                return 4096   // 4k tokens for 6GB devices
            } else {
                return 2048   // 2k tokens for older devices
            }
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
        let actualLength = Int(llama_token_to_piece(llama_model_get_vocab(self), token, &buffer, Int32(bufferLength), 0, false))
        guard 0 != actualLength else { return "" }
        if actualLength < 0 {
            bufferLength = -actualLength
            buffer = .init(repeating: 0, count: bufferLength)
            llama_token_to_piece(self, token, &buffer, Int32(bufferLength), 0, false)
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

    public func encode(_ text: borrowing String) -> [Token] {
        let addBOS = true
        let count = Int32(text.cString(using: .utf8)!.count)
        var tokenCount = count + 1
        let cTokens = UnsafeMutablePointer<llama_token>.allocate(capacity: Int(tokenCount)); defer { cTokens.deallocate() }
        tokenCount = llama_tokenize(llama_model_get_vocab(self), text, count, cTokens, tokenCount, addBOS, false)
        let tokens = (0..<Int(tokenCount)).map { cTokens[$0] }
        return tokens
    }
}

private class Context {
    let pointer: OpaquePointer
    init?(_ model: Model, _ params: llama_context_params) {
        print("🔄 Creating llama context with params:")
        print("   n_ctx: \(params.n_ctx)")
        print("   n_batch: \(params.n_batch)")
        print("   n_ubatch: \(params.n_ubatch)")
        print("   n_threads: \(params.n_threads)")
        print("   flash_attn_type: \(params.flash_attn_type.rawValue)")

        guard let ptr = llama_init_from_model(model, params) else {
            print("❌ llama_init_from_model returned nil - insufficient memory or invalid params")
            return nil
        }
        print("✅ Context created successfully")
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

public enum Role: Codable {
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
            if let systemPrompt {
                processed += "\(system.prefix)\(systemPrompt)\(system.suffix)"
            }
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
            bot: ("<|im_start|>assistant\n", ""),
            stopSequence: "<|im_end|>",
            systemPrompt: systemPrompt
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
    
    public init(
        prefix: String = "",
        systemPrefix: String = "",
        systemSuffix: String = "",
        userPrefix: String = "",
        userSuffix: String = "",
        botPrefix: String = "",
        botSuffix: String = "",
        stopSequence: String? = nil,
        systemPrompt: String? = nil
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

