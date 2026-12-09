//
//  Qwen4TokenizerHardeningTests.swift
//
//  Round 14: the tokenizer files come from a downloaded model folder. A rank outside the vocabulary must throw (it used to allocate tens of GB or
//  trap on a negative subscript), and a tokenizer_config.json without the chat special tokens must throw from applyChatTemplate, not crash.
//

import Foundation
import XCTest

@testable import MLXLLM

final class Qwen4TokenizerHardeningTests: XCTestCase {
    private func folder(vocabulary: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("qwen4-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try vocabulary.write(to: d.appendingPathComponent("tiktoken.model"), atomically: true, encoding: .utf8)
        return d
    }

    func testAHugeRankThrowsInsteadOfAllocating() throws {
        let d = try folder(vocabulary: "AA== 99999999999\n")
        defer { try? FileManager.default.removeItem(at: d) }
        XCTAssertThrowsError(try Qwen4Tokenizer(directory: d))
    }

    func testANegativeRankThrowsInsteadOfTrapping() throws {
        let d = try folder(vocabulary: "AA== -1\n")
        defer { try? FileManager.default.removeItem(at: d) }
        XCTAssertThrowsError(try Qwen4Tokenizer(directory: d))
    }

    func testARankAtTheVocabularySizeThrows() throws {
        let d = try folder(vocabulary: "AA== \(Qwen4Tokenizer.baseVocabularySize)\n")
        defer { try? FileManager.default.removeItem(at: d) }
        XCTAssertThrowsError(try Qwen4Tokenizer(directory: d))
    }
}
