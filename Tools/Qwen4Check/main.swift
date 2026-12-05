import Foundation
import MLX
import MLXLLM
import MLXLMCommon

// Usage: Qwen4Check <model-dir> [dump-logits-path]
setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: Qwen4Check <model-dir> [logits-out.json]"); exit(2) }
let dir = URL(fileURLWithPath: args[1])

let container = try await LLMModelFactory.shared.loadContainer(
    from: dir, using: Qwen4TokenizerLoader())
print("loaded")

if let prompt = ProcessInfo.processInfo.environment["QWEN4_ARI_PATH"] {
    // Mirrors MLXInferenceEngine.generate: UserInput(chat:) -> processor.prepare -> generate stream.
    try await container.perform { (ctx: ModelContext) in
        let box = [Chat.Message.system("You are a helpful assistant."), Chat.Message.user(prompt)]
        let input = try await ctx.processor.prepare(input: UserInput(chat: box))
        print("prompt tokens:", input.text.tokens.size)
        var chunks = 0
        var text = ""
        let params = GenerateParameters(temperature: 0.6, topP: 0.95)
        for await g in try MLXLMCommon.generate(input: input, cache: nil, parameters: params, context: ctx) {
            if let c = g.chunk { text += c; chunks += 1 }
            if chunks >= Int(ProcessInfo.processInfo.environment["QWEN4_TOKENS"] ?? "") ?? 120 { break }
        }
        print("ARI-PATH chunks:", chunks)
        print("ARI-PATH text:", text)
    }
    exit(0)
}

try await container.perform { (ctx: ModelContext) in
    let tok = ctx.tokenizer
    let tests: [[[String: any Sendable]]] = [
        [["role": "user", "content": "Hi there"]],
        [
            ["role": "system", "content": "Be brief."], ["role": "user", "content": "Hi"],
            ["role": "assistant", "content": "Hello!"], ["role": "user", "content": "Bye"],
        ],
    ]
    for m in tests {
        print("template ids:", try tok.applyChatTemplate(messages: m))
    }
    for s in ["Hello, world! 12345 héllo\n\nok", "  leading spaces and 日本語 text 🚀", "don't I'll We've"] {
        print("enc:", tok.encode(text: s, addSpecialTokens: false))
    }

    let env = ProcessInfo.processInfo.environment
    var ids = try tok.applyChatTemplate(
        messages: env["QWEN4_PROMPT"].map { [["role": "user", "content": $0]] } ?? tests[0],
        tools: nil,
        additionalContext: env["QWEN4_OFF"] != nil ? ["reasoning_effort": "off"] : nil)
    if args.count >= 4 {
        ids = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[3]))) as! [Int]
    }
    let cache = ctx.model.newCache(parameters: nil)
    let input = MLXArray(ids.map { Int32($0) })[.newAxis, 0...]
    var logits = MLXArray(0)
    var pos = 0
    while pos < ids.count {
        let end = min(ids.count, pos + 512)
        logits = ctx.model(MLXArray(ids[pos ..< end].map { Int32($0) })[.newAxis, 0...], cache: cache)
        eval(logits)
        pos = end
    }
    var last = logits[0, -1].asType(.float32)
    eval(last)
    let top = argSort(-last)[..<8]
    print("top8 ids:", top.asArray(Int32.self), "values:", take(last, top).asArray(Float.self))
    if args.count >= 3 {
        let arr = last.asArray(Float.self)
        try JSONSerialization.data(withJSONObject: arr).write(to: URL(fileURLWithPath: args[2]))
    }

    // Greedy decode 40 tokens through the cache.
    var out = [Int]()
    var next = Int(argMax(last).item(Int32.self))
    for _ in 0 ..< (Int(env["QWEN4_TOKENS"] ?? "") ?? 40) {
        out.append(next)
        logits = ctx.model(MLXArray([Int32(next)])[.newAxis, 0...], cache: cache)
        last = logits[0, -1].asType(.float32)
        next = Int(argMax(last).item(Int32.self))
    }
    print("generated:", out)
    print("text:", tok.decode(tokenIds: out, skipSpecialTokens: false))
}
