//
//  CLIPTokenizer.swift
//  CheckpointKit
//
//  CLIP's byte-pair tokenizer, shared by every Stable Diffusion text encoder
//  (ViT-L, ViT-H and ViT-bigG all use OpenAI's 49,408-token vocabulary).
//
//  Adapted from ml-explore/mlx-swift-examples (MIT), with two changes:
//
//  - The vocabulary is derived from the merges, the way OpenAI's CLIP builds
//    it, so only `clip-merges.txt` ships (OpenAI CLIP, MIT). The derivation is
//    checked against the published vocab.json in the tests.
//  - Text is byte-encoded before merging, as CLIP does. The original split
//    on characters, so anything outside ASCII — "café", "東京" — had no
//    vocabulary entry and was silently dropped from the prompt.
//

import Foundation

public final class CLIPTokenizer: @unchecked Sendable {

    public static let maximumLength = 77
    public static let startToken: Int32 = 49406
    public static let endToken: Int32 = 49407

    /// How the rest of the 77 positions are filled. CLIP ViT-L pads with the
    /// end token; OpenCLIP (bigG, ViT-H) pads with zero ("!"). Each U-Net
    /// was trained with its encoder's padding, and it attends to the padding.
    public enum Padding: Sendable {
        case endToken
        case zero

        var value: Int32 { self == .endToken ? CLIPTokenizer.endToken : 0 }
    }

    private struct Pair: Hashable {
        let a: String
        let b: String
    }

    private let ranks: [Pair: Int]
    public let vocabulary: [String: Int32]
    private let byteEncoder: [UInt8: Character]
    private var cache: [String: [String]] = [:]
    private let lock = NSLock()

    private let pattern = try! NSRegularExpression(
        pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#,
        options: [.caseInsensitive]
    )

    /// The tokenizer built from the merges bundled with this library.
    public static func bundled() throws -> CLIPTokenizer {
        guard let url = Bundle.module.url(forResource: "clip-merges", withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try CLIPTokenizer(mergesFile: url)
    }

    public convenience init(mergesFile url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        self.init(mergesText: text)
    }

    public init(mergesText: String) {
        // The first line is a version comment; CLIP uses the first
        // 49152 − 256 − 2 merges.
        let lines = mergesText.split(separator: "\n", omittingEmptySubsequences: false)
            .dropFirst()
            .prefix(49152 - 256 - 2)
            .filter { !$0.isEmpty }
        var ranks: [Pair: Int] = [:]
        var merges: [Pair] = []
        merges.reserveCapacity(lines.count)
        for (rank, line) in lines.enumerated() {
            let pieces = line.split(separator: " ")
            guard pieces.count == 2 else { continue }
            let pair = Pair(a: String(pieces[0]), b: String(pieces[1]))
            ranks[pair] = rank
            merges.append(pair)
        }
        self.ranks = ranks

        let encoder = Self.bytesToUnicode()
        self.byteEncoder = Dictionary(uniqueKeysWithValues: encoder)
        var vocabulary: [String: Int32] = [:]
        var next: Int32 = 0
        func add(_ token: String) {
            vocabulary[token] = next
            next += 1
        }
        for (_, character) in encoder { add(String(character)) }
        for (_, character) in encoder { add(String(character) + "</w>") }
        for pair in merges { add(pair.a + pair.b) }
        add("<|startoftext|>")
        add("<|endoftext|>")
        self.vocabulary = vocabulary
    }

    /// GPT-2's reversible byte → printable character table, in CLIP's order.
    static func bytesToUnicode() -> [(UInt8, Character)] {
        var bytes: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var characters = bytes
        var extra = 0
        for byte in 0..<256 where !bytes.contains(byte) {
            bytes.append(byte)
            characters.append(256 + extra)
            extra += 1
        }
        return zip(bytes, characters).map { (UInt8($0), Character(Unicode.Scalar(UInt32($1))!)) }
    }

    func bpe(_ token: String) -> [String] {
        lock.lock()
        if let cached = cache[token] { lock.unlock(); return cached }
        lock.unlock()

        var word = token.map { String($0) }
        guard !word.isEmpty else { return [] }
        word[word.count - 1] += "</w>"

        while word.count > 1 {
            var best: (index: Int, rank: Int)?
            for index in 0..<(word.count - 1) {
                if let rank = ranks[Pair(a: word[index], b: word[index + 1])], rank < (best?.rank ?? .max) {
                    best = (index, rank)
                }
            }
            guard let best else { break }
            let first = word[best.index]
            let second = word[best.index + 1]
            var merged: [String] = []
            var index = 0
            while index < word.count {
                if index < word.count - 1, word[index] == first, word[index + 1] == second {
                    merged.append(first + second)
                    index += 2
                } else {
                    merged.append(word[index])
                    index += 1
                }
            }
            word = merged
        }

        lock.lock()
        cache[token] = word
        lock.unlock()
        return word
    }

    /// The prompt's token ids between the start and end tokens, untruncated.
    public func encode(_ text: String) -> [Int32] {
        let clean = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let range = NSRange(clean.startIndex..., in: clean)
        var ids: [Int32] = []
        for match in pattern.matches(in: clean, range: range) {
            guard let swiftRange = Range(match.range, in: clean) else { continue }
            let piece = String(clean[swiftRange])
            if piece == "<|startoftext|>" || piece == "<|endoftext|>" { continue }
            let encoded = String(piece.utf8.compactMap { byteEncoder[$0] })
            for unit in bpe(encoded) {
                if let id = vocabulary[unit] { ids.append(id) }
            }
        }
        return ids
    }

    /// Exactly 77 ids: start, the prompt (truncated to fit), end, padding.
    public func tokenize(_ text: String, padding: Padding) -> [Int32] {
        let body = encode(text).prefix(Self.maximumLength - 2)
        var ids = [Self.startToken] + body + [Self.endToken]
        ids += Array(repeating: padding.value, count: Self.maximumLength - ids.count)
        return ids
    }

    /// Where the end token is — the position whose state is pooled.
    public static func endIndex(of ids: [Int32]) -> Int {
        ids.firstIndex(of: endToken) ?? (ids.count - 1)
    }
}
