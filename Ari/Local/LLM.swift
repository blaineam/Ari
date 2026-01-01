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
        let modelContextLimit = Int(llama_model_n_ctx_train(model))
        let platformContextLimit = LLM.getPlatformContextLimit()
        self.maxTokenCount = min(Int(maxTokenCount), min(platformContextLimit, modelContextLimit))
        
        params.n_ctx = UInt32(self.maxTokenCount)
        // Use smaller batch size to reduce memory usage
        #if os(macOS)
        params.n_batch = min(512, params.n_ctx)
        #else
        params.n_batch = min(256, params.n_ctx)  // Even smaller batch on iOS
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
        currentGenerationTask?.cancel()
        currentGenerationTask = nil
        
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
    
    private var currentCount: Int32!
    private var decoded = ""
    
    // Repetition detection variables
    private var recentTokens: [String] = []
    private var recentPhrases: [String] = []
    private var recentOutput: String = ""  // Track raw output for character-level detection
    private let maxRecentTokens = 200
    private let maxRecentPhrases = 50
    private let maxRecentOutput = 3000  // Characters to track
    private let repetitionThreshold = 4  // Require more repetitions before triggering
    private let phraseLength = 6  // Length of phrase to check for repetition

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
        if recentTokens.count >= 15 {
            let lastToken = recentTokens.last!
            let lastFifteenTokens = recentTokens.suffix(15)
            let sameTokenCount = lastFifteenTokens.filter { $0 == lastToken }.count

            if sameTokenCount >= 12 {  // 80% of last 15 tokens are the same
                print("Single token repetition detected: '\(lastToken)' repeated \(sameTokenCount) times in last 15 tokens")
                return true
            }
        }

        // Check for longer pattern repetition (15-25 tokens) - require 3 consecutive repeats
        if recentTokens.count >= 75 {
            for patternLength in [15, 20, 25] {
                if recentTokens.count >= patternLength * 3 {
                    let pattern1 = Array(recentTokens.suffix(patternLength))
                    let pattern2 = Array(recentTokens.suffix(patternLength * 2).prefix(patternLength))
                    let pattern3 = Array(recentTokens.suffix(patternLength * 3).prefix(patternLength))
                    if pattern1 == pattern2 && pattern2 == pattern3 {
                        print("Long pattern repetition detected: \(patternLength) tokens repeating 3 times")
                        return true
                    }
                }
            }
        }

        // Check for character-level repetition (catches "..." loops, emoji loops, etc.)
        if recentOutput.count >= 200 {
            // Check for repeating substrings of various lengths
            for substringLength in [20, 40, 60] {
                if recentOutput.count >= substringLength * 4 {
                    let lastChunk = String(recentOutput.suffix(substringLength))
                    let searchRange = String(recentOutput.suffix(substringLength * 4).prefix(substringLength * 3))
                    // Count occurrences
                    var count = 0
                    var searchStart = searchRange.startIndex
                    while let range = searchRange.range(of: lastChunk, range: searchStart..<searchRange.endIndex) {
                        count += 1
                        searchStart = range.upperBound
                        if count >= 3 {  // Require 4 total occurrences (3 in search + 1 current)
                            print("Character-level repetition detected: '\(lastChunk.prefix(30))...' repeated \(count + 1) times")
                            return true
                        }
                    }
                }
            }
        }

        // Check for alternating pattern (A B A B A B A B A B) - require 10 tokens
        if recentTokens.count >= 10 {
            let last10 = Array(recentTokens.suffix(10))
            if last10[0] == last10[2] && last10[2] == last10[4] && last10[4] == last10[6] && last10[6] == last10[8] &&
               last10[1] == last10[3] && last10[3] == last10[5] && last10[5] == last10[7] && last10[7] == last10[9] &&
               last10[0] != last10[1] {
                print("Alternating pattern detected: '\(last10[0])' and '\(last10[1])' alternating 5 times")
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

                    // First check for custom template with imageMarker
                    let templateKey = "CustomTemplate_\(modelName)"
                    if let customTemplateData = UserDefaults.standard.data(forKey: templateKey),
                       let customTemplate = try? JSONDecoder().decode(CustomTemplate.self, from: customTemplateData),
                       let imageMarker = customTemplate.imageMarker, !imageMarker.isEmpty {
                        // Use custom imageMarker - replace {prompt} placeholder with actual input
                        processedInput = imageMarker.replacingOccurrences(of: "{prompt}", with: input)
                        print("📷 Using custom image marker template")
                    } else if modelName.contains("gemma") {
                        // Gemma vision models use special tokens
                        processedInput = "<image>\n\(input)"
                    } else if modelName.contains("llava-v1.6") {
                        // LLaVA 1.6 format
                        processedInput = "<|im_start|>user\n<image>\n\(input)<|im_end|>\n<|im_start|>assistant\n"
                    } else if modelName.contains("llava") {
                        // Standard LLaVA format
                        processedInput = "USER: <image>\n\(input)\nASSISTANT:"
                    } else if modelName.contains("minicpm") {
                        // MiniCPM-V format
                        processedInput = "<image>\n\(input)"
                    } else if modelName.contains("qwen2-vl") {
                        // Qwen2-VL format
                        processedInput = "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n<image>\n\(input)<|im_end|>\n<|im_start|>assistant\n"
                    } else if modelName.contains("llama-3.2-vision") {
                        // Llama 3.2 Vision format
                        processedInput = "<|image|>\n\(input)"
                    } else if modelName.contains("smolvlm") {
                        // SmolVLM uses IDEFICS-3 format with <image> token
                        processedInput = "<image>\(input)"
                    } else {
                        // Generic format for other vision models
                        processedInput = "<image>\n\(input)"
                    }
                    
                    // Log for debugging
                    print("Processing image for vision model: \(modelName)")
                    print("Image size: \(targetSize)")
                    print("Prompt format: \(processedInput.prefix(100))...")
                    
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
                    } else if modelName.contains("gemma") {
                        // Gemma vision models use special tokens
                        processedInput = "<image>\n\(input)"
                    } else if modelName.contains("llava-v1.6") {
                        // LLaVA 1.6 format
                        processedInput = "<|im_start|>user\n<image>\n\(input)<|im_end|>\n<|im_start|>assistant\n"
                    } else if modelName.contains("llava") {
                        // Standard LLaVA format
                        processedInput = "USER: <image>\n\(input)\nASSISTANT:"
                    } else if modelName.contains("minicpm") {
                        // MiniCPM-V format
                        processedInput = "<image>\n\(input)"
                    } else if modelName.contains("qwen2-vl") {
                        // Qwen2-VL format
                        processedInput = "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n<image>\n\(input)<|im_end|>\n<|im_start|>assistant\n"
                    } else if modelName.contains("llama-3.2-vision") {
                        // Llama 3.2 Vision format
                        processedInput = "<|image|>\n\(input)"
                    } else if modelName.contains("smolvlm") {
                        // SmolVLM uses IDEFICS-3 format with <image> token
                        processedInput = "<image>\(input)"
                    } else {
                        // Generic format for other vision models
                        processedInput = "<image>\n\(input)"
                    }
                    
                    // Log for debugging
                    print("Processing image for vision model: \(modelName)")
                    print("Image size: \(targetSize)")
                    print("Prompt format: \(processedInput.prefix(100))...")
                    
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

        // Tokenize image (just the image marker, not the full prompt)
        guard let chunks = mmCtx.tokenize(text: input, bitmap: bitmap) else {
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
        var currentPosition: Int32 = 0

        // === STEP 1: Decode text BEFORE image (user turn start) ===
        let (textBeforeImage, textAfterImage) = getVisionPromptParts(input)

        if !textBeforeImage.isEmpty {
            let beforeTokens = model.encode(textBeforeImage)
            if !beforeTokens.isEmpty {
                var beforeBatch = llama_batch_init(Int32(beforeTokens.count), 0, 1)
                defer { llama_batch_free(beforeBatch) }

                for (i, token) in beforeTokens.enumerated() {
                    beforeBatch.add(token, currentPosition + Int32(i), [0], i == beforeTokens.count - 1)
                }

                guard llama_decode(llamaCtx, beforeBatch) == 0 else {
                    await setOutput(to: "❌ Failed to decode pre-image text")
                    return
                }

                currentPosition += Int32(beforeTokens.count)
                print("📷 Pre-image text decoded, position now: \(currentPosition)")
            }
        }

        // === STEP 2: Decode the image embeddings ===
        guard let imageEndPosition = mmCtx.decodeImageChunk(
            chunks: chunks,
            llamaContext: llamaCtx,
            model: model,
            position: currentPosition,
            batchSize: batchSize
        ) else {
            await setOutput(to: "❌ Failed to decode image into context")
            return
        }

        currentPosition = imageEndPosition
        print("📷 Image injected, position now: \(currentPosition)")

        // === STEP 3: Decode text AFTER image (user prompt + turn end + model turn start) ===
        if !textAfterImage.isEmpty {
            let afterTokens = model.encode(textAfterImage)
            if !afterTokens.isEmpty {
                var afterBatch = llama_batch_init(Int32(afterTokens.count), 0, 1)
                defer { llama_batch_free(afterBatch) }

                for (i, token) in afterTokens.enumerated() {
                    afterBatch.add(token, currentPosition + Int32(i), [0], i == afterTokens.count - 1)
                }

                guard llama_decode(llamaCtx, afterBatch) == 0 else {
                    await setOutput(to: "❌ Failed to decode post-image text")
                    return
                }

                currentPosition += Int32(afterTokens.count)
                print("📷 Post-image text decoded, position now: \(currentPosition)")
            }
        }

        print("📷 Total context ready, generating from position: \(currentPosition)")

        // Now generate response using the context with image embeddings
        await generateMultimodalResponse(
            context: llamaCtx,
            startPosition: currentPosition,
            input: input
        )
    }

    /// Split the vision prompt into text before and after the image
    /// Returns (textBeforeImage, textAfterImage)
    private func getVisionPromptParts(_ input: String) -> (String, String) {
        let modelName = String(cString: path).lowercased()
        print("📷 Vision prompt format for model: \(modelName)")

        if modelName.contains("gemma-3") || modelName.contains("gemma3") {
            // Gemma 3: <start_of_turn>user\n[IMAGE]prompt<end_of_turn>\n<start_of_turn>model\n
            return (
                "<start_of_turn>user\n",
                "\(input)<end_of_turn>\n<start_of_turn>model\n"
            )
        } else if modelName.contains("llava-v1.6") || modelName.contains("llava-1.6") {
            // LLaVA 1.6: <|im_start|>user\n[IMAGE]prompt<|im_end|>\n<|im_start|>assistant\n
            return (
                "<|im_start|>user\n",
                "\(input)<|im_end|>\n<|im_start|>assistant\n"
            )
        } else if modelName.contains("llava") {
            // Standard LLaVA: USER: [IMAGE]prompt\nASSISTANT:
            return (
                "USER: ",
                "\(input)\nASSISTANT:"
            )
        } else if modelName.contains("minicpm") {
            // MiniCPM-V
            return (
                "<用户>",
                "\(input)<AI>"
            )
        } else if modelName.contains("qwen2-vl") || modelName.contains("qwen-vl") {
            // Qwen2-VL
            return (
                "<|im_start|>user\n",
                "\(input)<|im_end|>\n<|im_start|>assistant\n"
            )
        } else if modelName.contains("llama-3.2-vision") || modelName.contains("llama3.2-vision") {
            // Llama 3.2 Vision
            return (
                "<|start_header_id|>user<|end_header_id|>\n\n",
                "\(input)<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n"
            )
        } else if modelName.contains("smolvlm") {
            // SmolVLM uses IDEFICS-3 format: <|im_start|>User: <image>prompt<end_of_utterance>\nAssistant:
            return (
                "<|im_start|>User: ",
                "\(input)<end_of_utterance>\n<|im_start|>Assistant:"
            )
        } else {
            // Generic ChatML fallback
            return (
                "<|im_start|>user\n",
                "\(input)<|im_end|>\n<|im_start|>assistant\n"
            )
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
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))

            let token = llama_sampler_sample(sampler, context, -1)

            // Check for cancellation or end token
            guard !Task.isCancelled, token != model.endToken else { break }

            // Decode token to string
            let tokenStr = model.decodeOnly(token)

            // Track for repetition detection
            updateRepetitionTracking(tokenStr)
            if detectRepetition() {
                print("📷 Stopping due to repetition")
                break
            }

            // Check for stop sequence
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
            let trimmed = generatedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            output = trimmed.isEmpty ? "..." : trimmed

            // Add to history
            history.append(Chat(role: .user, content: "[Image attached] \(input)"))
            history.append(Chat(role: .bot, content: trimmed))
        }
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
            return 5120   // 5k tokens for iOS app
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

