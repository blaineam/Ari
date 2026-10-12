//
//  LLMRepetitionGuardTests.swift
//  AriTests
//
//  The local engine's degenerate-output guard, driven token by token through
//  the same entry points generation uses. An LLM built with an empty path
//  never loads a model (the cloud-model case), so none of this touches MLX,
//  which aborts in the Simulator.
//

import XCTest
@testable import Ari

final class LLMRepetitionGuardTests: XCTestCase {

    private func engine() -> LLM { LLM(from: "") }

    /// Feeds tokens the way `processToken` does, without the stream.
    private func feed(_ llm: LLM, _ tokens: [String]) {
        for token in tokens { llm.updateRepetitionTracking(token) }
    }

    private func distinct(_ count: Int, prefix: String = "w") -> [String] {
        (0..<count).map { "\(prefix)\($0) " }
    }

    // MARK: Tracking

    func testSeparatorLinesAreSingleCharacterRunsOnly() {
        let llm = engine()
        XCTAssertTrue(llm.isSeparatorLine("-----"))
        XCTAssertTrue(llm.isSeparatorLine("  ====  "))
        XCTAssertFalse(llm.isSeparatorLine(""))
        XCTAssertFalse(llm.isSeparatorLine("   "))
        XCTAssertFalse(llm.isSeparatorLine("-=-="))
    }

    func testTrackingCountsTokensAndBuildsOverlappingPhrases() {
        let llm = engine()
        feed(llm, distinct(5))
        XCTAssertEqual(llm.totalTokensGenerated, 5)
        XCTAssertTrue(llm.recentPhrases.isEmpty, "a phrase needs six tokens")
        feed(llm, ["w5 ", "w6 "])
        XCTAssertEqual(llm.recentPhrases.count, 2, "every token past the sixth adds a sliding phrase")
        XCTAssertEqual(llm.recentPhrases.first, "w0 w1 w2 w3 w4 w5 ")
        XCTAssertEqual(llm.recentOutput, "w0 w1 w2 w3 w4 w5 w6 ")
    }

    func testTrackingWindowsAreBounded() {
        let llm = engine()
        feed(llm, distinct(300))
        XCTAssertEqual(llm.recentTokens.count, 200)
        XCTAssertEqual(llm.recentPhrases.count, 50)
        XCTAssertEqual(llm.totalTokensGenerated, 300)
        XCTAssertEqual(llm.recentTokens.last, "w299 ")
        feed(llm, [String(repeating: "x", count: 6000)])
        XCTAssertEqual(llm.recentOutput.count, 5000)
    }

    func testToolCallJSONRaisesTheToolCallFlag() {
        let llm = engine()
        feed(llm, ["{\"tool\": ", "\"write\", ", "\"content\": ", "\"hi\"}"])
        XCTAssertTrue(llm.isGeneratingToolCall)
        let plain = engine()
        feed(plain, ["just ", "a ", "tool ", "mentioned ", "in prose, with no JSON at all."])
        XCTAssertFalse(plain.isGeneratingToolCall)
    }

    func testShebangsAreCountedWholeAndSplitAcrossTokens() {
        let llm = engine()
        feed(llm, ["#!/bin/sh\n"])
        XCTAssertEqual(llm.shebangCount, 1)
        feed(llm, ["#!", "/", "usr/bin/env python"])
        XCTAssertEqual(llm.shebangCount, 2, "'#!' then '/' across two tokens is still one shebang")
    }

    func testClearingTrackingResetsEverything() {
        let llm = engine()
        feed(llm, ["{\"tool\": ", "\"content\": ", "#!/bin/sh"] + distinct(10))
        llm.clearRepetitionTracking()
        XCTAssertTrue(llm.recentTokens.isEmpty)
        XCTAssertTrue(llm.recentPhrases.isEmpty)
        XCTAssertEqual(llm.recentOutput, "")
        XCTAssertFalse(llm.isGeneratingToolCall)
        XCTAssertEqual(llm.totalTokensGenerated, 0)
        XCTAssertEqual(llm.shebangCount, 0)
    }

    // MARK: Detection

    func testNothingIsFlaggedBeforeThirtyTokens() {
        let llm = engine()
        feed(llm, Array(repeating: "again ", count: 29))
        XCTAssertFalse(llm.detectRepetition())
    }

    func testVariedProseIsNeverFlagged() {
        let llm = engine()
        feed(llm, distinct(120))
        XCTAssertFalse(llm.detectRepetition())
    }

    func testARepeatingPhraseIsFlagged() {
        let llm = engine()
        let cycle = ["the ", "cat ", "sat ", "on ", "a ", "mat. "]
        feed(llm, distinct(8) + Array(repeating: cycle, count: 4).flatMap { $0 })
        XCTAssertTrue(llm.detectRepetition())
    }

    func testSingleWordLoopsAreFlagged() {
        let llm = engine()
        feed(llm, Array(repeating: "banana ", count: 40))
        XCTAssertTrue(llm.detectRepetition())
    }

    func testSeparatorRunsAreNotRepetition() {
        let llm = engine()
        feed(llm, Array(repeating: "-----", count: 60))
        XCTAssertFalse(llm.detectRepetition(), "a horizontal rule is formatting, not a loop")
    }

    func testRunsOfWhitespaceAreFlagged() {
        let llm = engine()
        feed(llm, Array(repeating: "\n", count: 30))
        XCTAssertTrue(llm.detectRepetition())
    }

    func testRepeatedToolCallBlocksAreFlagged() {
        let llm = engine()
        let call = "{\"tool\": \"read_file\", \"path\": \"a.txt\"}"
        feed(llm, distinct(14) + [call, " and again ", call] + distinct(14, prefix: "z"))
        XCTAssertTrue(llm.detectRepetition())
    }

    func testASingleToolCallBlockIsFine() {
        let llm = engine()
        let call = "{\"tool\": \"read_file\", \"path\": \"a.txt\"}"
        feed(llm, distinct(14) + [call] + distinct(20, prefix: "z"))
        XCTAssertFalse(llm.detectRepetition())
    }

    func testThreeShebangsAreFlagged() {
        let llm = engine()
        feed(llm, distinct(10) + ["#!/bin/sh\n"] + distinct(5, prefix: "m") + ["#!/bin/sh\n"]
             + distinct(5, prefix: "n") + ["#!/bin/sh\n"] + distinct(10, prefix: "o"))
        XCTAssertEqual(llm.shebangCount, 3)
        XCTAssertTrue(llm.detectRepetition())
    }

    func testToolCallJSONThrashingBetweenCodeFencesIsFlagged() {
        let llm = engine()
        var tokens = ["{ \"tool\": ", "\"write\", \"content\": ", "\"x\" "]
        tokens += distinct(15)
        tokens += ["```json ", "```"]
        tokens += (0..<30).map { "filler-line-number-\($0)-with-some-padding " }
        feed(llm, tokens)
        XCTAssertTrue(llm.isGeneratingToolCall)
        XCTAssertGreaterThanOrEqual(llm.recentOutput.count, 500)
        XCTAssertTrue(llm.detectRepetition())
    }

    func testALargeRepeatedBlockIsFlagged() {
        let llm = engine()
        let block = (0..<10).map { String(format: "tok%02d-abcdefghijklmn", $0) }
        XCTAssertEqual(block.joined().count, 200)
        feed(llm, block + block + block)
        XCTAssertTrue(llm.detectRepetition())
    }

    func testToolCallsGetMoreRoomBeforeAPatternCountsAsALoop() {
        let toolPrefix = ["{\"tool\": ", "\"write\", ", "\"content\": ", "\"x\" ", "a1 ", "a2 ", "a3 ", "a4 "]
        let cycle = ["p ", "q ", "r ", "s ", "t ", "u "]

        // Four turns of a six-token cycle is a loop in ordinary text...
        let plain = engine()
        feed(plain, distinct(8) + Array(repeating: cycle, count: 4).flatMap { $0 })
        XCTAssertTrue(plain.detectRepetition())

        // ...but a tool call legitimately repeats structure, so it takes five.
        let tool = engine()
        feed(tool, toolPrefix + Array(repeating: cycle, count: 4).flatMap { $0 })
        XCTAssertTrue(tool.isGeneratingToolCall)
        XCTAssertFalse(tool.detectRepetition())
        feed(tool, cycle)
        XCTAssertTrue(tool.detectRepetition())
    }

    func testALongPatternRepeatingFourTimesIsFlagged() {
        let llm = engine()
        let pattern = (0..<15).map { "seg\($0) " }
        feed(llm, distinct(15, prefix: "pre") + Array(repeating: pattern, count: 4).flatMap { $0 })
        XCTAssertGreaterThanOrEqual(llm.recentTokens.count, 75)
        XCTAssertTrue(llm.detectRepetition())
    }

    // MARK: processToken

    private func drain(_ stream: AsyncStream<String>) async -> [String] {
        var out: [String] = []
        for await piece in stream { out.append(piece) }
        return out
    }

    func testProcessTokenYieldsCleanedText() async {
        let llm = engine()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        XCTAssertTrue(llm.processToken("Hello", to: continuation))
        XCTAssertTrue(llm.processToken("<|im_end|>", to: continuation), "a bare template token is dropped, not fatal")
        XCTAssertTrue(llm.processToken(" world<eos>", to: continuation))
        continuation.finish()
        let pieces = await drain(stream)
        XCTAssertEqual(pieces, ["Hello", " world"])
    }

    func testProcessTokenStopsAtTheStopSequenceAndKeepsTextBeforeIt() async {
        let llm = LLM(from: "", stopSequence: "<end_of_turn>")
        let (stream, continuation) = AsyncStream<String>.makeStream()
        XCTAssertTrue(llm.processToken("Almost", to: continuation))
        XCTAssertFalse(llm.processToken(" done<end_of_turn>ignored", to: continuation))
        continuation.finish()
        let pieces = await drain(stream)
        XCTAssertEqual(pieces, ["Almost", " done"])
    }

    func testProcessTokenStopsWithoutYieldingWhenTheStopSequenceLeads() async {
        let llm = LLM(from: "", stopSequence: "###")
        let (stream, continuation) = AsyncStream<String>.makeStream()
        XCTAssertFalse(llm.processToken("###", to: continuation))
        continuation.finish()
        let pieces = await drain(stream)
        XCTAssertTrue(pieces.isEmpty)
    }

    func testProcessTokenStopsAGenerationThatLoops() async throws {
        let llm = engine()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var stoppedAt: Int?
        for i in 1...60 where stoppedAt == nil {
            if !llm.processToken("loop ", to: continuation) { stoppedAt = i }
        }
        continuation.finish()
        let stop = try XCTUnwrap(stoppedAt)
        XCTAssertGreaterThanOrEqual(stop, 30, "never before the thirty-token floor")
        let pieces = await drain(stream)
        XCTAssertEqual(pieces.count, stop - 1, "the looping token is not emitted")
    }

    // MARK: cleanOutput

    func testCleanOutputStripsEveryTemplateMarker() {
        let llm = engine()
        XCTAssertEqual(llm.cleanOutput("<bos><start_of_turn>hi<end_of_turn><eos><|im_start|><|im_end|><|endoftext|>"), "hi")
        llm.template = .gemma()
        XCTAssertEqual(llm.cleanOutput("<start_of_turn>model\nHello there<end_of_turn>\n"), "Hello there")
    }

    func testCleanOutputKeepsTheSpacesOfATemplateWhoseAffixIsWhitespace() {
        // Llama's bot prefix is a single space. Stripping it as a "marker"
        // deleted every space in the reply.
        let llm = engine()
        llm.template = .llama()
        XCTAssertEqual(llm.cleanOutput("Hello big world"), "Hello big world")
        XCTAssertEqual(llm.cleanOutput("Fine.</s><s>[INST] "), "Fine.")
    }
}
