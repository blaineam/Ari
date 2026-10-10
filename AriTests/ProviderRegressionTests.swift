//
//  ProviderRegressionTests.swift
//  AriTests
//
//  Bugs the provider wire tests turned up, pinned so they stay fixed.
//

import XCTest
@testable import Ari

final class ProviderRegressionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        ProviderStub.install()
    }

    override func tearDown() {
        ProviderStub.uninstall()
        super.tearDown()
    }

    // MARK: Gemini streaming

    /// The Gemini stream reader decoded one byte at a time, and a lone byte of
    /// a multi-byte UTF-8 character is not a string — so every accented
    /// letter, CJK character and emoji was silently dropped from the reply.
    func testGeminiStreamingKeepsNonASCIIText() async throws {
        ProviderStub.enqueue(.text(#"[{"candidates":[{"content":{"parts":[{"text":"Café, 東京, naïve 👋"}]}}]}]"#))
        let reply = try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k")
        XCTAssertEqual(reply, "Café, 東京, naïve 👋")
    }

    /// Objects were split by counting braces, including braces inside string
    /// values. A streamed chunk of code is exactly where an unbalanced `{`
    /// shows up, and it swallowed that chunk and every one after it.
    func testGeminiStreamingIgnoresBracesInsideStrings() async throws {
        let body = """
        [{"candidates":[{"content":{"parts":[{"text":"func f() {"}]}}]}
        ,{"candidates":[{"content":{"parts":[{"text":"\\n    print(\\"}\\")\\n"}]}}]}
        ,{"candidates":[{"content":{"parts":[{"text":"}"}]}}]}
        ]
        """
        ProviderStub.enqueue(.text(body))
        let reply = try await CloudModelClient().makeGeminiRequestStreaming(prompt: "p", model: "gemini-3.5-flash", apiKey: "k")
        XCTAssertEqual(reply, "func f() {\n    print(\"}\")\n}")
    }
}
