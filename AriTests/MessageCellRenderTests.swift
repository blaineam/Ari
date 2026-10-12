//
//  MessageCellRenderTests.swift
//  AriTests
//
//  The chat bubble: user text stays plain, assistant text is markdown with code
//  blocks (syntax highlighting, copy button), and the timestamp in the context
//  menu says "Today at", "Yesterday at" or a short date. Rendered with
//  ImageRenderer so the markdown and code-block builders actually run.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class MessageCellRenderTests: XCTestCase {

    private func render<V: View>(_ view: V) -> UIImage? {
        ImageRenderer(content: view.frame(width: 320)).uiImage
    }

    func testAUserMessageRendersAsPlainText() {
        XCTAssertNotNil(render(MessageCell(contentMessage: "**not bold** just text", isCurrentUser: true)))
    }

    func testAnAssistantMessageWithMarkdownAndACodeBlockRenders() {
        let markdown = """
        Here is **some** code:

        ```swift
        let greeting = "hello"
        print(greeting)
        ```

        And a list:
        - one
        - two
        """
        let image = render(MessageCell(contentMessage: markdown, isCurrentUser: false))
        XCTAssertNotNil(image)
        XCTAssertGreaterThan(image?.size.height ?? 0, 60, "a code block and a list make a tall bubble")
    }

    func testACodeBlockWithNoLanguageOrAnUnknownOneStillRenders() {
        XCTAssertNotNil(render(MessageCell(contentMessage: "```\nplain\n```", isCurrentUser: false)))
        XCTAssertNotNil(render(MessageCell(contentMessage: "```klingon\nnuqneH\n```", isCurrentUser: false)))
    }

    func testABubbleWithAllItsActionsRenders() {
        let cell = MessageCell(contentMessage: "q", isCurrentUser: true, timestamp: Date(),
                               onRetry: {}, onDelete: {}, onRepeat: {})
        XCTAssertNotNil(render(cell))
    }

    func testTimestampsReadTodayYesterdayOrAShortDate() throws {
        let cell = MessageCell(contentMessage: "x", isCurrentUser: false)
        let calendar = Calendar.current
        let now = Date()

        XCTAssertTrue(cell.formatTimestamp(now).hasPrefix("Today at "))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        XCTAssertTrue(cell.formatTimestamp(yesterday).hasPrefix("Yesterday at "))

        let longAgo = try XCTUnwrap(calendar.date(byAdding: .day, value: -30, to: now))
        let text = cell.formatTimestamp(longAgo)
        XCTAssertFalse(text.hasPrefix("Today"))
        XCTAssertFalse(text.hasPrefix("Yesterday"))
        XCTAssertTrue(text.contains(","), "short date, then the time: \(text)")
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        XCTAssertEqual(text, formatter.string(from: longAgo))
    }
}
