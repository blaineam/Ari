//
//  PromptTemplateParserTests.swift
//  AriTests
//
//  "templated: a {red,blue} {car,boat}" expands to every combination, both
//  eagerly (the confirmation sheet shows a count and the list) and lazily (a
//  template too big to expand up front is streamed one prompt at a time). The
//  two paths must agree on content and order, honour escapes and nesting,
//  and neither may trap on a giant template.
//

import XCTest
@testable import Ari

final class PromptTemplateParserTests: XCTestCase {

    // MARK: Prefix

    func testThePrefixIsCaseAndWhitespaceInsensitive() {
        XCTAssertTrue(PromptTemplateParser.isTemplatedPrompt("templated: {a,b}"))
        XCTAssertTrue(PromptTemplateParser.isTemplatedPrompt("  TEMPLATED:{a,b}\n"))
        XCTAssertFalse(PromptTemplateParser.isTemplatedPrompt("a {red,blue} car"))
        XCTAssertFalse(PromptTemplateParser.isTemplatedPrompt("not templated: {a,b}"))
    }

    func testExtractTemplateDropsThePrefixAndSurroundingSpace() {
        XCTAssertEqual(PromptTemplateParser.extractTemplate("  Templated:   a {b,c} \n"), "a {b,c}")
        XCTAssertEqual(PromptTemplateParser.extractTemplate("  plain text  "), "plain text",
                       "a prompt without the prefix is only trimmed")
    }

    // MARK: Eager expansion

    func testCartesianProductInOrder() throws {
        let result = try PromptTemplateParser.generatePermutations("a {red,blue} {car,boat}")
        XCTAssertEqual(result, ["a red car", "a red boat", "a blue car", "a blue boat"])
        XCTAssertEqual(try PromptTemplateParser.countPermutations("a {red,blue} {car,boat}"), 4)
    }

    func testOptionsAreTrimmed() throws {
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("x{ a , b }y"), ["xay", "xby"])
    }

    func testNestedGroupsExpandInsideTheirOption() throws {
        let result = try PromptTemplateParser.generatePermutations("{cat,{big,small} dog}")
        XCTAssertEqual(result, ["cat", "big dog", "small dog"])
    }

    func testEscapesAreLiteralAndUnescapedInTheOutput() throws {
        let result = try PromptTemplateParser.generatePermutations(#"\{x\} {a\,b,c} back\\slash"#)
        XCTAssertEqual(result, [#"{x} a,b back\slash"#, #"{x} c back\slash"#])
    }

    func testAnUnmatchedBraceIsLiteral() throws {
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("a {b"), ["a {b"])
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("a } b"), ["a } b"])
    }

    func testEmptyGroupAndPlainTextAreOnePrompt() throws {
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("a{}b"), ["ab"])
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("no groups"), ["no groups"])
        XCTAssertEqual(try PromptTemplateParser.generatePermutations(""), [""])
        XCTAssertEqual(try PromptTemplateParser.generatePermutations("{a,}"), ["a", ""], "an empty alternative is kept")
    }

    /// A template whose expansion passes the limit must throw — that is what
    /// sends it down the lazy path instead of building every string in memory.
    /// Flat groups used to count as one alternative each, so "{…101…}{…100…}"
    /// (10,100 prompts) was expanded eagerly with no error.
    func testFlatTemplatesOverTheLimitThrow() {
        let hundredAndOne = "{" + (0...100).map(String.init).joined(separator: ",") + "}"
        let hundred = "{" + (0..<100).map(String.init).joined(separator: ",") + "}"
        XCTAssertThrowsError(try PromptTemplateParser.generatePermutations(hundredAndOne + hundred)) { error in
            guard case PromptTemplateParser.TemplateError.tooManyPermutations(let estimated, let limit)? =
                    error as? PromptTemplateParser.TemplateError else {
                return XCTFail("expected tooManyPermutations, got \(error)")
            }
            XCTAssertEqual(estimated, 10_100)
            XCTAssertEqual(limit, PromptTemplateParser.maxPermutations)
        }
        // Exactly at the limit is still fine.
        XCTAssertEqual(try PromptTemplateParser.countPermutations(hundred + hundred), 10_000)
    }

    func testErrorDescriptionsExplainTheLimit() {
        let many = PromptTemplateParser.TemplateError.tooManyPermutations(estimated: 20_000, limit: 10_000)
        XCTAssertTrue(many.localizedDescription.contains("20000"))
        XCTAssertTrue(many.localizedDescription.contains("10000"))
        XCTAssertTrue(PromptTemplateParser.TemplateError.arithmeticOverflow.localizedDescription.contains("overflow"))
    }

    // MARK: Lazy expansion

    func testLazySequenceMatchesTheEagerExpansion() throws {
        for template in [
            "a {red,blue} {car,boat}",
            "{cat,{big,small} dog} on {a,the} mat",
            #"\{x\} {a\,b,c} back\\slash"#,
            "a {b",
            "plain",
        ] {
            XCTAssertEqual(Array(PromptTemplateParser.permutationSequence(template)),
                           try PromptTemplateParser.generatePermutations(template), template)
        }
    }

    func testLazySequenceIsLazy() {
        // 10^12 prompts: only the first few are ever made.
        let template = String(repeating: "{0,1,2,3,4,5,6,7,8,9}", count: 12)
        var iterator = PromptTemplateParser.permutationSequence(template).makeIterator()
        XCTAssertEqual(iterator.next(), "000000000000")
        XCTAssertEqual(iterator.next(), "000000000001")
        XCTAssertEqual(iterator.next(), "000000000002")
    }

    func testIteratorStopsAtTheEnd() {
        var iterator = TemplatePermutationIterator(template: "{a,b}")
        XCTAssertEqual(iterator.next(), "a")
        XCTAssertEqual(iterator.next(), "b")
        XCTAssertNil(iterator.next())
        XCTAssertNil(iterator.next(), "stays finished")
    }

    /// The lazy path is where oversized templates go. Forty groups of four is
    /// 4^40 — more than Int holds — and multiplying it out used to trap,
    /// taking the app down mid-send.
    func testAGiantTemplateDoesNotTrapAndStillStreams() {
        let template = String(repeating: "{a,b,c,d}", count: 40)
        XCTAssertThrowsError(try PromptTemplateParser.generatePermutations(template),
                             "far too big for the eager path")
        var iterator = PromptTemplateParser.permutationSequence(template).makeIterator()
        XCTAssertEqual(iterator.next(), String(repeating: "a", count: 40))
        XCTAssertEqual(iterator.next(), String(repeating: "a", count: 39) + "b")
    }
}
