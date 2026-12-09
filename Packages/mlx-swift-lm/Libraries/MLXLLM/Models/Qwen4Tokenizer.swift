//
//  Qwen4Tokenizer.swift
//  mlx-swift-lm
//
//  Swift implementation of Qwen4's tiktoken BPE tokenizer and chat protocol, replacing the
//  Python `tokenization_qwen4.py` / `encoding_qwen4.py` that ship with the checkpoint (those
//  need `trust_remote_code`, which a Swift runtime cannot run).
//
//  Text-only: no tool calls, no media segments.
//

import Foundation
import MLXLMCommon

public enum Qwen4TokenizerError: Error, CustomStringConvertible {
    case missingFile(String)
    case badVocabulary(String)

    public var description: String {
        switch self {
        case .missingFile(let f): return "Qwen4 tokenizer: missing \(f)"
        case .badVocabulary(let m): return "Qwen4 tokenizer: \(m)"
        }
    }
}

public struct Qwen4TokenizerLoader: TokenizerLoader {
    public init() {}

    public func load(from directory: URL) async throws -> any Tokenizer {
        try Qwen4Tokenizer(directory: directory)
    }

    /// True when `directory` holds a Qwen4 checkpoint (tiktoken vocabulary).
    public static func handles(directory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("tiktoken.model").path)
    }
}

public final class Qwen4Tokenizer: Tokenizer, @unchecked Sendable {
    // Matches `Qwen4Tokenizer.pat_str` in tokenization_qwen4.py.
    private static let pattern =
        #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

    private static let reservedSpecialTokens = 276
    /// Number of base (non-special) tokens in the checkpoint's `tiktoken.model`; also the exclusive upper bound of a valid rank.
    static let baseVocabularySize = 248_044
    /// A pre-tokenized piece longer than this is merged in chunks: `bpe` is quadratic in the piece length, and one 100k-letter run in a tool result
    /// or a paste ran for minutes.
    static let maxBPEPieceBytes = 256
    private static let imStart = "<|im_start|>"
    private static let imEnd = "<|im_end|>"

    private let ranks: [Data: Int]
    private var tokenBytes: [Data]
    private let specialByName: [String: Int]
    private let specialById: [Int: String]
    private let regex: NSRegularExpression

    public let bosToken: String? = nil
    public let eosToken: String? = "<|im_end|>"
    public let unknownToken: String? = nil

    public init(directory: URL) throws {
        let vocabURL = directory.appendingPathComponent("tiktoken.model")
        guard let text = try? String(contentsOf: vocabURL, encoding: .utf8) else {
            throw Qwen4TokenizerError.missingFile("tiktoken.model")
        }
        var ranks = [Data: Int](minimumCapacity: 250_000)
        var bytesById = [Data]()
        for line in text.split(whereSeparator: { $0.isNewline }) {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let data = Data(base64Encoded: String(parts[0])),
                let rank = Int(parts[1])
            else { continue }
            // The rank comes from a file in a downloaded model folder: a huge one asked for tens of GB (`AA== 99999999999`) and a negative one
            // trapped on the subscript. Only ranks inside the expected vocabulary are accepted.
            guard rank >= 0, rank < Self.baseVocabularySize else {
                throw Qwen4TokenizerError.badVocabulary("rank \(rank) is outside 0..<\(Self.baseVocabularySize)")
            }
            ranks[data] = rank
            if rank >= bytesById.count {
                bytesById.append(contentsOf: [Data](repeating: Data(), count: rank - bytesById.count + 1))
            }
            bytesById[rank] = data
        }
        guard ranks.count == Self.baseVocabularySize else {
            throw Qwen4TokenizerError.badVocabulary("expected \(Self.baseVocabularySize) base tokens, found \(ranks.count)")
        }
        self.ranks = ranks

        // Special token names come from tokenizer_config.json; unnamed slots are reserved.
        var known = [Int: String]()
        if let cfgData = try? Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json")),
            let cfg = try JSONSerialization.jsonObject(with: cfgData) as? [String: Any],
            let added = cfg["added_tokens_decoder"] as? [String: [String: Any]]
        {
            for (id, info) in added {
                if let i = Int(id), let content = info["content"] as? String { known[i] = content }
            }
        }
        var byName = [String: Int]()
        var byId = [Int: String]()
        let first = ranks.count
        for id in first ..< first + Self.reservedSpecialTokens {
            let name = known[id] ?? "<|reserved_token_\(id)|>"
            byName[name] = id
            byId[id] = name
        }
        specialByName = byName
        specialById = byId
        tokenBytes = bytesById

        regex = try NSRegularExpression(pattern: Self.pattern)
    }

    // MARK: Encoding

    /// tiktoken's byte-pair merge for one pre-tokenized piece.
    private func bpe(_ piece: Data) -> [Int] {
        if let rank = ranks[piece] { return [rank] }
        if piece.count > Self.maxBPEPieceBytes {
            var out = [Int]()
            var start = piece.startIndex
            while start < piece.endIndex {
                let end = piece.index(start, offsetBy: Self.maxBPEPieceBytes, limitedBy: piece.endIndex) ?? piece.endIndex
                out.append(contentsOf: bpe(Data(piece[start ..< end])))
                start = end
            }
            return out
        }
        var parts: [Data] = piece.map { Data([$0]) }
        while parts.count > 1 {
            var bestRank = Int.max
            var bestIndex = -1
            for i in 0 ..< parts.count - 1 {
                if let rank = ranks[parts[i] + parts[i + 1]], rank < bestRank {
                    bestRank = rank
                    bestIndex = i
                }
            }
            if bestIndex < 0 { break }
            parts[bestIndex] = parts[bestIndex] + parts[bestIndex + 1]
            parts.remove(at: bestIndex + 1)
        }
        return parts.compactMap { ranks[$0] }
    }

    /// Encode literal text; special-token strings in the text are treated as plain text.
    public func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        let ns = text as NSString
        var ids = [Int]()
        regex.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let range = match?.range else { return }
            ids.append(contentsOf: bpe(Data(ns.substring(with: range).utf8)))
        }
        return ids
    }

    public func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        var bytes = Data()
        for id in tokenIds {
            if let special = specialById[id] {
                if !skipSpecialTokens { bytes.append(Data(special.utf8)) }
            } else if id >= 0, id < tokenBytes.count {
                bytes.append(tokenBytes[id])
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func convertTokenToId(_ token: String) -> Int? {
        if let id = specialByName[token] { return id }
        return ranks[Data(token.utf8)]
    }

    public func convertIdToToken(_ id: Int) -> String? {
        if let special = specialById[id] { return special }
        guard id >= 0, id < tokenBytes.count else { return nil }
        return String(data: tokenBytes[id], encoding: .utf8)
    }

    // MARK: Chat protocol

    private func text(of content: Any?) -> String {
        if let s = content as? String { return s }
        if let parts = content as? [[String: any Sendable]] {
            return parts.compactMap { ($0["text"] as? String) }.joined()
        }
        return ""
    }

    /// Port of `Qwen4ChatEncoder.encode` for text-only conversations.
    ///
    /// `additionalContext` may carry `reasoning_effort` ("xhigh" | "high" | "low" | "off")
    /// or `enable_thinking` (Bool).
    public func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        var effort = "high"
        let enableThinking = additionalContext?["enable_thinking"] as? Bool
        let requested = additionalContext?["reasoning_effort"] as? String
        switch (enableThinking, requested) {
        case (false, nil), (false, "off"), (nil, "off"): effort = "off"
        case (_, let e?) where ["xhigh", "high", "low"].contains(e): effort = e
        default: effort = "high"
        }

        // A tokenizer_config.json that is missing, unreadable or lacks `added_tokens_decoder` leaves these unnamed; throw instead of crashing.
        guard let im = specialByName[Self.imStart], let ie = specialByName[Self.imEnd],
            let thinkOpen = specialByName["<think>"], let thinkClose = specialByName["</think>"]
        else {
            throw Qwen4TokenizerError.badVocabulary("tokenizer_config.json does not name the chat special tokens")
        }
        let newline = encode(text: "\n", addSpecialTokens: false)

        var ids = [Int]()
        func block(_ role: String, _ body: [Int]) {
            ids.append(im)
            ids.append(contentsOf: encode(text: role + "\n", addSpecialTokens: false))
            ids.append(contentsOf: body)
            ids.append(ie)
            ids.append(contentsOf: newline)
        }

        block("system", encode(text: "Reasoning effort is set to \(effort).", addSpecialTokens: false))

        for message in messages {
            let role = message["role"] as? String ?? "user"
            let content = text(of: message["content"])
            switch role {
            case "system":
                block("system", encode(text: content, addSpecialTokens: false))
            case "user":
                block("user", encode(text: content, addSpecialTokens: false))
            case "assistant":
                let reasoning = (message["reasoning_content"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var body: [Int] = [thinkOpen]
                body.append(contentsOf: encode(text: reasoning, addSpecialTokens: false))
                body.append(thinkClose)
                body.append(
                    contentsOf: encode(
                        text: content.trimmingCharacters(in: .whitespacesAndNewlines),
                        addSpecialTokens: false))
                block("assistant", body)
            default:
                throw Qwen4TokenizerError.badVocabulary("unsupported message role: \(role)")
            }
        }

        ids.append(im)
        ids.append(contentsOf: encode(text: "assistant\n", addSpecialTokens: false))
        ids.append(thinkOpen)
        if effort == "off" { ids.append(thinkClose) }
        return ids
    }
}
