//
//  ChatPresentationPasteTests.swift
//  AriTests
//
//  Text pasted from Windows or a web form arrives with CRLF line endings.
//  Swift reads "\r\n" as ONE character, so splitting pasted lines on "\n"
//  alone left a whole CRLF paste as a single group.
//

import XCTest
@testable import Ari

final class ChatPresentationPasteTests: XCTestCase {

    func testEveryKindOfLineEndingSplitsPastedLines() {
        let expected = #"templated: {red\, dark} {blue} {green}"#
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("red, dark\nblue\ngreen"), expected)
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("red, dark\r\nblue\r\ngreen"), expected, "CRLF")
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("red, dark\rblue\rgreen"), expected, "old Mac CR")
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("red, dark\r\n\r\nblue\r\ngreen\r\n"), expected,
                       "blank lines and a trailing break add no groups")
    }
}
