//
//  CodeSessionBrowserToolTests.swift
//  AriTests
//
//  The agent's browser_* tools end to end: browser_open serves workspace files over
//  the loopback server (auto-started, bound to an ephemeral port) and loads them
//  in the shared sandboxed web view; the follow-up tools (page text, eval, click,
//  type, select, scroll, wait, zoom, resize, console, back/forward) act on that
//  page. Public URLs are refused by policy and never reach the web view.
//

import XCTest
@testable import Ari

@MainActor
final class CodeSessionBrowserToolTests: CodeSessionManagerTestCase {

    private let browser = SandboxedBrowserManager.shared
    private let server = LocalHTTPServer.shared
    private let openWebKey = "ari.browser.openWebBrowsingEnabled"
    private var savedOpenWeb: Any?
    private var serverWasRunning = false

    override func setUp() async throws {
        try await super.setUp()
        savedOpenWeb = UserDefaults.standard.object(forKey: openWebKey)
        UserDefaults.standard.removeObject(forKey: openWebKey)
        serverWasRunning = server.isRunning
        BrowserTestWindow.host(browser.webView)
        server.stop()   // so the tool starts it on THIS test's workspace
    }

    override func tearDown() async throws {
        server.stop()
        browser.setRequestedSize(width: nil, height: nil)
        _ = await browser.setZoom(1)
        browser.clearConsole()
        if let savedOpenWeb { UserDefaults.standard.set(savedOpenWeb, forKey: openWebKey) } else { UserDefaults.standard.removeObject(forKey: openWebKey) }
        try await super.tearDown()
    }

    private let page = """
    <!doctype html><html><head><meta charset=utf-8><title>zq Page</title></head><body>
    <h1>Welcome zq</h1>
    <button id=go onclick="document.getElementById('out').textContent='clicked'">go</button>
    <input id=name><select id=pick><option value=a>A</option><option value=b>B</option></select>
    <p id=out>idle</p>
    <script>console.log('page booted');</script>
    </body></html>
    """

    func testBrowserOpenServesAWorkspaceFileAndReportsTheTitle() async throws {
        try put("page.html", page)
        let out = try await run("browser_open", ["url": "page.html"])
        XCTAssertTrue(out.hasPrefix("Loaded http://127.0.0.1:"), out)
        XCTAssertTrue(out.hasSuffix("/page.html — title: zq Page"), out)
        XCTAssertTrue(server.isRunning, "the loopback server was started on demand")
        XCTAssertEqual(browser.currentURL, "http://127.0.0.1:\(server.boundPort)/page.html")

        let text = try await run("browser_get_page_text")
        XCTAssertTrue(text.contains("Welcome zq") && text.contains("idle"), text)

        let info = try await run("browser_info")
        XCTAssertTrue(info.contains("\"title\":\"zq Page\""), info)

        try await expectRun("browser_eval", ["js": "6 * 7"], "42")
        try await expectRun("browser_eval", ["js": "undefined"], "(no return value)")
    }

    func testFileURLsInsideTheWorkspaceAreServedAndThoseOutsideAreRefused() async throws {
        try put("sub/inner.html", "<title>inner zq</title><p>inner</p>")
        let inside = try await run("browser_open", ["url": workspace.appendingPathComponent("sub/inner.html").absoluteString])
        XCTAssertTrue(inside.hasSuffix("/sub/inner.html — title: inner zq"), inside)

        let outside = try await run("browser_open", ["url": "file:///etc/hosts"])
        XCTAssertTrue(outside.contains("rejected") || outside.hasPrefix("Loaded http://127.0.0.1:"),
                      "a file URL outside the workspace is either refused or mapped under the workspace root, never read from disk: \(outside)")
        XCTAssertFalse(outside.contains("localhost\t"), "/etc/hosts content must not appear")
    }

    func testPublicURLsAreRejectedByPolicyWithAnExplanation() async throws {
        try put("a.html", "<p>a</p>")
        let out = try await run("browser_open", ["url": "https://example.com/page"])
        XCTAssertTrue(out.hasPrefix("[browser_open] rejected: https://example.com/page."), out)
        XCTAssertTrue(out.contains("Open Web is off"), out)
        XCTAssertEqual(browser.lastBlockedURL, "https://example.com/page")

        let plain = try await run("browser_open", ["url": "http://example.com"])
        XCTAssertTrue(plain.contains("HTTP public sites blocked"), plain)
    }

    func testBrowserOpenWithoutAWorkspaceExplainsHowToFix() async throws {
        install([])
        let out = try await run("browser_open", ["url": "index.html"])
        XCTAssertTrue(out.hasPrefix("[browser_open] could not start the loopback server. Add a workspace first"), out)
    }

    /// The hint browser_click and browser_type append when nothing matched, spelled
    /// out rather than referenced so rewording it fails here instead of silently.
    private static let refHint =
        " (refs come from browser_read_page / browser_find and reset when the page navigates)"

    func testInteractionToolsActOnTheLoadedPage() async throws {
        try put("page.html", page)
        _ = try await run("browser_open", ["url": "/page.html"])

        try await expectRun("browser_click", ["selector": "#go"], "Clicked #go")
        try await expectRun("browser_eval", ["js": "document.getElementById('out').textContent"], "clicked")
        try await expectRun("browser_click", ["selector": "#missing"], "[browser_click] No element matched #missing\(Self.refHint)")

        try await expectRun("browser_type", ["selector": "#name", "text": "Ari"], "Typed into #name")
        try await expectRun("browser_eval", ["js": "document.getElementById('name').value"], "Ari")
        try await expectRun("browser_type", ["selector": "#nope", "text": "x"], "[browser_type] No element matched #nope\(Self.refHint)")
        try await expectRun("browser_type", ["selector": "#out", "text": "x"],
                            "[browser_type] #out is not an input, textarea or contenteditable — try browser_form_input or browser_click")

        try await expectRun("browser_select", ["selector": "#pick", "value": "b"], "SELECTED:b")
        try await expectRun("browser_scroll", ["direction": "down"], "scrolled:down:600")
        try await expectRun("browser_scroll", ["selector": "top", "amount": "100"], "scrolled:top")
        try await expectRun("browser_wait", ["selector": "#out", "timeout": "5"], "ready:selector:#out")
        try await expectRun("browser_wait", ["text": "clicked", "timeout": "5"], "ready:text")
    }

    func testSelectNeedsAValueOrLabelAndOtherToolsNeedTheirParameters() async throws {
        await runExpectingError("browser_select", ["selector": "#pick"], contains: "value or label")
        await runExpectingError("browser_eval", [:], contains: "js")
        await runExpectingError("browser_zoom", ["scale": "abc"], contains: "scale")
        await runExpectingError("browser_click", [:], contains: "selector")
        await runExpectingError("browser_type", ["selector": "#x"], contains: "text")
        await runExpectingError("browser_scroll", [:], contains: "direction")
    }

    private func expectRun(_ tool: String, _ params: [String: String] = [:], _ expected: String,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let out = try await run(tool, params)
        XCTAssertEqual(out, expected, file: file, line: line)
    }

    private func expectRun(_ tool: String, _ expected: String,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        try await expectRun(tool, [:], expected, file: file, line: line)
    }

    private func runExpectingError(_ tool: String, _ params: [String: String], contains needle: String,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await run(tool, params); XCTFail("\(tool) should have thrown", file: file, line: line) }
        catch { XCTAssertTrue(error.localizedDescription.contains(needle), "\(tool): \(error)", file: file, line: line) }
    }

    func testZoomResizeAndConsoleTools() async throws {
        try put("page.html", page)
        _ = try await run("browser_open", ["url": "page.html"])

        try await expectRun("browser_zoom", ["scale": "1.5"], "Zoom: 150% (1.5)")
        try await expectRun("browser_zoom", ["scale": "50"], "Zoom: 500% (5.0)")

        try await expectRun("browser_resize", ["width": "640", "height": "480"], "Resized browser to 640 × 480.")
        try await expectRun("browser_resize", ["width": "10", "height": "10"], "Resized browser to 200 × 150.")
        try await expectRun("browser_resize", ["reset": "true"], "Reset browser size to user-controlled (drag handle).")
        try await expectRun("browser_resize", "Reset browser size to user-controlled (drag handle).")

        _ = try await run("browser_eval", ["js": "console.warn('careful'); console.error('broken'); 1"])
        var logs = ""
        for _ in 0..<50 where !(logs.contains("careful") && logs.contains("broken")) {
            logs = try await run("browser_console_logs")
            await Task.yield()
        }
        XCTAssertTrue(logs.contains("[warn] careful") && logs.contains("[error] broken"), logs)
        let errorsOnly = try await run("browser_console_logs", ["level": "error", "clear": "true"])
        XCTAssertTrue(errorsOnly.contains("[error] broken") && !errorsOnly.contains("careful"), errorsOnly)
        try await expectRun("browser_console_logs", "(no console messages)")
    }

    func testBackAndForwardWalkTheHistory() async throws {
        try put("one.html", "<title>one zq</title><p>1</p>")
        try put("two.html", "<title>two zq</title><p>2</p>")
        _ = try await run("browser_open", ["url": "one.html"])
        _ = try await run("browser_open", ["url": "two.html"])

        let back = try await run("browser_back")
        XCTAssertTrue(back.hasPrefix("Back → http://127.0.0.1:") && back.hasSuffix("/one.html"), back)
        let forward = try await run("browser_forward")
        XCTAssertTrue(forward.hasPrefix("Forward → http://127.0.0.1:") && forward.hasSuffix("/two.html"), forward)
        try await expectRun("browser_forward", "[browser_forward] nothing to go forward to")
    }

    func testEmptyPageTextIsExplained() async throws {
        try put("blank.html", "<title>blank zq</title>")
        _ = try await run("browser_open", ["url": "blank.html"])
        let text = try await run("browser_get_page_text")
        XCTAssertTrue(text.hasPrefix("[browser_get_page_text] empty"), text)
    }
}
