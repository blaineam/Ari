//
//  SandboxedBrowserManagerTests.swift
//  AriTests
//
//  The Code Session browser: the URL allow-list (loopback, trusted CDNs, Open Web
//  HTTPS, private-network and dangerous-scheme blocks), the rejection messages
//  the agent reads, and the agent actions (click / type / select / scroll / wait /
//  page info / console capture) run against real HTML in a private WKWebView.
//  Pages are loaded from strings; nothing touches the network.
//

import XCTest
import Combine
import WebKit
import UIKit
@testable import Ari

final class BrowserPolicyTests: XCTestCase {

    private func url(_ s: String) -> URL { URL(string: s)! }
    private func allowed(_ s: String, open: Bool = false) -> Bool {
        SandboxedBrowserManager.isAllowed(url(s), openWebEnabled: open)
    }

    private let cdnKey = "ari.browser.userTrustedCDNHosts"
    private var savedCDN: Any?

    override func setUp() {
        super.setUp()
        savedCDN = UserDefaults.standard.object(forKey: cdnKey)
        UserDefaults.standard.removeObject(forKey: cdnKey)
    }

    override func tearDown() {
        if let savedCDN { UserDefaults.standard.set(savedCDN, forKey: cdnKey) } else { UserDefaults.standard.removeObject(forKey: cdnKey) }
        super.tearDown()
    }

    func testLoopbackIsAlwaysAllowed() {
        for s in ["http://127.0.0.1:8080/x", "http://localhost:3000", "https://localhost/", "http://[::1]:9000/"] {
            XCTAssertTrue(allowed(s), s)
            XCTAssertTrue(SandboxedBrowserManager.isLoopback(url(s)), s)
        }
        XCTAssertFalse(SandboxedBrowserManager.isLoopback(url("ftp://localhost/")))
        XCTAssertFalse(SandboxedBrowserManager.isLoopback(url("http://127.0.0.2/")), "only the canonical loopback names")
        XCTAssertTrue(allowed("about:blank"))
        XCTAssertTrue(allowed("about:srcdoc"))
    }

    func testPublicSitesNeedOpenWebAndHTTPS() {
        XCTAssertFalse(allowed("https://example.com/"))
        XCTAssertTrue(allowed("https://example.com/", open: true))
        XCTAssertFalse(allowed("http://example.com/", open: true), "http is loopback-only")
        XCTAssertFalse(allowed("https://user:pw@example.com/", open: true), "credentials in the URL are refused")
        XCTAssertFalse(allowed("https://192.168.1.10/admin", open: true))
        XCTAssertFalse(allowed("https://printer.local/", open: true))
    }

    func testDangerousSchemesAreNeverAllowed() {
        for s in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "blob:https://x/abc", "ftp://example.com", "ws://example.com", "wss://example.com"] {  // nosemgrep: detect-insecure-websocket (checks that it is refused)
            XCTAssertFalse(allowed(s, open: true), s)
        }
    }

    func testTrustedCDNsMatchHostAndSubdomainsOnly() {
        XCTAssertTrue(SandboxedBrowserManager.isTrustedCDN(url("https://cdn.jsdelivr.net/npm/x")))
        XCTAssertTrue(SandboxedBrowserManager.isTrustedCDN(url("https://a.b.unpkg.com/x")), "subdomains match")
        XCTAssertFalse(SandboxedBrowserManager.isTrustedCDN(url("https://evilunpkg.com/x")), "suffix without a dot boundary does not match")
        XCTAssertFalse(SandboxedBrowserManager.isTrustedCDN(url("https://unpkg.com.evil.test/x")))
        XCTAssertFalse(SandboxedBrowserManager.isTrustedCDN(url("file:///unpkg.com")))
        XCTAssertTrue(allowed("https://cdnjs.cloudflare.com/ajax/libs/x.js"), "allowed even with Open Web off")
    }

    @MainActor
    func testUserTrustedHostsAreNormalisedPersistedAndHonoured() {
        XCTAssertEqual(SandboxedBrowserManager.userTrustedCDNHosts(), [])
        XCTAssertFalse(allowed("https://assets.mycdn.test/app.js"))
        SandboxedBrowserManager.setUserTrustedCDNHosts(["  Assets.MyCDN.test ", "", "   "])
        XCTAssertEqual(SandboxedBrowserManager.userTrustedCDNHosts(), ["assets.mycdn.test"])
        XCTAssertTrue(allowed("https://assets.mycdn.test/app.js"))
        XCTAssertTrue(allowed("https://x.assets.mycdn.test/app.js"))
    }

    func testPrivateAndLocalHostClassification() {
        for h in ["localhost", "127.0.0.1", "::1", "[::1]", "box.local", "10.1.2.3", "127.9.9.9", "0.0.0.0", "169.254.1.1",
                  "172.16.0.1", "172.31.255.255", "192.168.0.1", "100.64.0.1", "100.127.0.1", "224.0.0.1", "255.255.255.255",
                  "fe80::1", "fc00::1", "fd12::1", "::"] {
            XCTAssertTrue(SandboxedBrowserManager.isPrivateOrLocalNetworkHost(h), h)
        }
        for h in ["8.8.8.8", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "example.com", "2001:db8::1", "999.1.1.1"] {
            XCTAssertFalse(SandboxedBrowserManager.isPrivateOrLocalNetworkHost(h), h)
        }
    }

    func testNumericAndWrappedAddressSpellingsAreClassifiedByWhatTheyResolveTo() {
        // Every spelling below reaches 127.0.0.1 or a LAN host through the system resolver.
        for h in ["2130706433", "0x7f000001", "0177.0.0.1", "127.1", "3232235777", "0xa.1", "10.1",
                  "::ffff:10.0.0.1", "::ffff:a00:1", "0:0:0:0:0:0:0:1", "[fe80::1%en0]", "2002:c0a8:101::1",
                  "64:ff9b::a00:1", "localhost.", "app.localhost", "router", "nas.internal", "printer.lan", "fec0::1", "ff02::1"] {
            XCTAssertTrue(SandboxedBrowserManager.isPrivateOrLocalNetworkHost(h), h)
        }
        for h in ["::ffff:8.8.8.8", "2606:4700::1111", "1e.de", "dead.beef", "1password.com", "example.org."] {
            XCTAssertFalse(SandboxedBrowserManager.isPrivateOrLocalNetworkHost(h), h)
        }
        XCTAssertFalse(SandboxedBrowserManager.isSafePublicHTTPSURL(url("https://2130706433/")))
        XCTAssertFalse(SandboxedBrowserManager.isSafePublicHTTPSURL(url("https://[::ffff:192.168.1.1]/")))
    }

    func testWebFetchRefusalCoversSchemesCredentialsAndPrivateHosts() {
        func why(_ s: String) -> String? { SandboxedBrowserManager.webFetchRefusal(for: url(s)) }
        XCTAssertNotNil(why("ftp://example.com/x"))
        XCTAssertNotNil(why("https://user:pw@example.com/"))
        XCTAssertNotNil(why("http://127.0.0.1:8765/v1/models"))
        XCTAssertNotNil(why("http://169.254.169.254/latest/meta-data/"))
        XCTAssertNotNil(why("http://localhost:11434/"))
        XCTAssertNotNil(why("https://2130706433/"))
        XCTAssertNotNil(why("http://192.168.0.1/"))
    }

    @MainActor
    func testSubresourcePolicyBlocksEverythingThenUnblocksLoopbackAndCDNsOnly() async throws {
        let json = SandboxedBrowserManager.subresourcePolicyRulesJSON(userHosts: ["Assets.MyCDN.test", "bad host!", "x/../y", ""], loopbackPorts: [49321])
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        func filter(_ r: [String: Any]) -> String { ((r["trigger"] as? [String: Any])?["url-filter"] as? String) ?? "" }
        func action(_ r: [String: Any]) -> String { ((r["action"] as? [String: Any])?["type"] as? String) ?? "" }
        XCTAssertEqual(rules.prefix(2).map(action), ["block", "block"])
        XCTAssertEqual(rules.prefix(2).map(filter), ["^https?://", "^wss?://"])
        XCTAssertTrue(rules.dropFirst(2).allSatisfy { action($0) == "ignore-previous-rules" })
        let filters = rules.map(filter)
        // Loopback is un-blocked only on the trusted port (round 7): never `:[0-9]+` for every service.
        XCTAssertTrue(filters.contains("^https?://127\\.0\\.0\\.1:49321[/?#]"))
        XCTAssertTrue(filters.contains("^wss?://localhost:49321$"))
        XCTAssertFalse(filters.contains { $0.contains("[0-9]+") }, "no rule may open every loopback port")
        XCTAssertFalse(filters.contains("^https?://localhost$"), "portless loopback is port 80")
        XCTAssertTrue(filters.contains("^https?://assets\\.mycdn\\.test[/?#]"))
        XCTAssertTrue(filters.contains("^https?://[^/@?#:]*\\.unpkg\\.com$"))
        XCTAssertFalse(filters.contains { $0.contains("bad") || $0.contains("..") })
        // No allow rule may match a bare prefix of a longer hostname or smuggle one in userinfo.
        for f in filters.dropFirst(2) { XCTAssertTrue(f.hasSuffix("$") || f.hasSuffix("[/?#]"), f) }
        // WebKit must accept the rule list (no alternation/grouping in url-filter).
        let compiled = try await WKContentRuleListStore.default()
            .compileContentRuleList(forIdentifier: "ari.tests.subresourcePolicy", encodedContentRuleList: json)
        XCTAssertNotNil(compiled)
    }

    @MainActor
    func testOpenWebStillBlocksLoopbackAndLANSubresources() throws {
        let json = SandboxedBrowserManager.subresourcePolicyRulesJSON(userHosts: [], loopbackPorts: [49321], openWeb: true)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        func filter(_ r: [String: Any]) -> String { ((r["trigger"] as? [String: Any])?["url-filter"] as? String) ?? "" }
        func action(_ r: [String: Any]) -> String { ((r["action"] as? [String: Any])?["type"] as? String) ?? "" }
        let blocked = rules.filter { action($0) == "block" }.map(filter)
        XCTAssertFalse(blocked.contains("^https?://"), "Open Web must not block the public web")
        XCTAssertTrue(blocked.contains("^https?://127\\.0\\.0\\.1"))
        XCTAssertTrue(blocked.contains("^wss?://localhost"))
        XCTAssertTrue(blocked.contains("^https?://192\\.168\\."))
        XCTAssertTrue(rules.map(filter).contains("^https?://127\\.0\\.0\\.1:49321[/?#]"))
    }

    func testSafePublicHTTPSURL() {
        XCTAssertTrue(SandboxedBrowserManager.isSafePublicHTTPSURL(url("https://example.com/a?b=1")))
        XCTAssertFalse(SandboxedBrowserManager.isSafePublicHTTPSURL(url("http://example.com")))
        XCTAssertFalse(SandboxedBrowserManager.isSafePublicHTTPSURL(url("https://10.0.0.1")))
        XCTAssertFalse(SandboxedBrowserManager.isSafePublicHTTPSURL(url("https://u@example.com")))
    }

    func testRejectionReasonsTellTheAgentWhatToDo() {
        func why(_ s: String, open: Bool) -> String { SandboxedBrowserManager.rejectionReason(for: s, openWebEnabled: open) }
        XCTAssertEqual(why("http://127.0.0.1:1/", open: false), "Allowed")
        XCTAssertEqual(why("file:///etc/passwd", open: true), "Scheme 'file' is never allowed")
        XCTAssertEqual(why("javascript:alert(1)", open: false), "Scheme 'javascript' is never allowed")
        XCTAssertTrue(why("http://example.com", open: false).hasPrefix("HTTP public sites blocked"))
        XCTAssertTrue(why("http://example.com", open: true).hasPrefix("Open Web is HTTPS-only"))
        XCTAssertEqual(why("https://192.168.1.1/", open: true), "Private/LAN host '192.168.1.1' is blocked (prevents browsing the local network)")
        XCTAssertTrue(why("https://example.com", open: false).hasPrefix("Open Web is off"))
        XCTAssertEqual(why("ws://example.com", open: true), "URL not allowed by browser policy")  // nosemgrep: detect-insecure-websocket (checks that it is refused)
        XCTAssertEqual(why("https://exa mple.com", open: true), "Invalid URL")
    }
}

// MARK: - Live web view

/// An unhosted WKWebView never finishes a navigation, so tests give theirs a real (offscreen) window.
@MainActor
enum BrowserTestWindow {
    private static var windows: [UIWindow] = []

    static func host(_ web: WKWebView) {
        guard web.window == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.windowLevel = .normal - 1
        window.isUserInteractionEnabled = false
        window.isHidden = false
        web.frame = window.bounds
        window.addSubview(web)
        windows.append(window)
    }
}

@MainActor
final class BrowserActionTests: XCTestCase {

    private var browser: SandboxedBrowserManager!
    private let openWebKey = "ari.browser.openWebBrowsingEnabled"
    private var savedOpenWeb: Any?
    private var bag = Set<AnyCancellable>()

    override func setUp() async throws {
        try await super.setUp()
        savedOpenWeb = UserDefaults.standard.object(forKey: openWebKey)
        UserDefaults.standard.removeObject(forKey: openWebKey)
        browser = SandboxedBrowserManager(secondaryTab: true)
        BrowserTestWindow.host(browser.webView)
    }

    override func tearDown() async throws {
        bag.removeAll()
        browser = nil
        if let savedOpenWeb { UserDefaults.standard.set(savedOpenWeb, forKey: openWebKey) } else { UserDefaults.standard.removeObject(forKey: openWebKey) }
        try await super.tearDown()
    }

    /// Load `body` and return once WebKit reports that exact document finished (keyed on a unique <title>).
    @discardableResult
    private func page(_ body: String, title: String = UUID().uuidString) async -> String {
        let done = expectation(description: "page \(title) loaded")
        done.assertForOverFulfill = false
        browser.$pageTitle.sink { if $0 == title { done.fulfill() } }.store(in: &bag)
        browser.webView.loadHTMLString("<!doctype html><html><head><meta charset=utf-8><title>\(title)</title></head><body>\(body)</body></html>", baseURL: nil)
        await fulfillment(of: [done], timeout: 20)
        return title
    }

    func testPageInfoReportsTitleAndNavigationState() async throws {
        let title = await page("<p>hi</p>")
        let info = await browser.pageInfo()
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(info.utf8)) as? [String: Any], info)
        XCTAssertEqual(obj["title"] as? String, title)
        XCTAssertEqual(obj["readyState"] as? String, "complete")
        XCTAssertNotNil(obj["canGoBack"] as? Bool)
        XCTAssertNotNil(obj["canGoForward"] as? Bool)
        XCTAssertEqual(obj["scrollY"] as? Int, 0)
        let text = await browser.pageText()
        XCTAssertEqual(text, "hi")
    }

    func testClickDispatchesRealEventsAndReportsMissingElements() async {
        await page("<button id=b onclick=\"document.title='clicked'\">go</button>")
        let hit = await browser.click(selector: "#b")
        XCTAssertEqual(hit, "CLICKED")
        let title = await browser.eval("document.title")
        XCTAssertEqual(title, "clicked")
        let miss = await browser.click(selector: "#nope")
        XCTAssertEqual(miss, "NOT_FOUND")
    }

    func testTypeFillsInputsTextareasAndEditableElements() async {
        await page("""
        <form id=f onsubmit="document.title='submitted:'+document.getElementById('q').value; return false;">
          <input id=q><textarea id=t></textarea></form>
        <div id=ce contenteditable=true>abc</div><span id=plain>x</span>
        """)
        var r = await browser.type(selector: "#q", text: "he said \"hi\" 'ok'")
        XCTAssertEqual(r, "TYPED")
        var v = await browser.eval("document.getElementById('q').value")
        XCTAssertEqual(v, "he said \"hi\" 'ok'", "quotes survive JS escaping")

        r = await browser.type(selector: "#t", text: "multi\nline")
        XCTAssertEqual(r, "TYPED")
        v = await browser.eval("document.getElementById('t').value")
        XCTAssertEqual(v, "multi\nline", "newlines survive JS escaping in a textarea")

        r = await browser.type(selector: "#q", text: "go", submit: true)
        XCTAssertEqual(r, "TYPED")
        v = await browser.eval("document.title")
        XCTAssertEqual(v, "submitted:go", "submit:true submits the enclosing form")

        r = await browser.type(selector: "#ce", text: "def")
        XCTAssertEqual(r, "TYPED")
        v = await browser.eval("document.getElementById('ce').textContent")
        XCTAssertEqual(v, "abcdef", "typing appends at the caret end")

        r = await browser.type(selector: "#plain", text: "z")
        XCTAssertEqual(r, "NOT_TYPABLE")
        r = await browser.type(selector: "#missing", text: "z")
        XCTAssertEqual(r, "NOT_FOUND")
    }

    func testSelectOptionByValueOrLabel() async {
        await page("""
        <select id=s onchange="document.title='changed:'+this.value">
          <option value=a>Alpha</option><option value=b>Beta</option></select><p id=notselect>x</p>
        """)
        var r = await browser.selectOption(selector: "#s", value: "b", label: nil)
        XCTAssertEqual(r, "SELECTED:b")
        var t = await browser.eval("document.title")
        XCTAssertEqual(t, "changed:b", "a change event fires")
        r = await browser.selectOption(selector: "#s", value: nil, label: "Alpha")
        XCTAssertEqual(r, "SELECTED:a")
        r = await browser.selectOption(selector: "#s", value: "zzz", label: nil)
        XCTAssertEqual(r, "OPTION_NOT_FOUND")
        r = await browser.selectOption(selector: "#notselect", value: "a", label: nil)
        XCTAssertEqual(r, "NOT_SELECT")
        t = await browser.eval("document.getElementById('s').value")
        XCTAssertEqual(t, "a")
    }

    func testScrollDirectionsAndSelectorTargets() async {
        await page("<div style='height:5000px'></div><p id=far>far</p><div style='height:3000px'></div>")
        var r = await browser.scroll(direction: "down", amount: 700)
        XCTAssertEqual(r, "scrolled:down:700")
        r = await browser.scroll(direction: "UP", amount: 10)
        XCTAssertEqual(r, "scrolled:up:50", "amount is clamped to at least 50px")
        r = await browser.scroll(direction: "down", amount: 99_999)
        XCTAssertEqual(r, "scrolled:down:5000", "and at most 5000px")
        r = await browser.scroll(direction: "bottom")
        XCTAssertEqual(r, "scrolled:bottom")
        r = await browser.scroll(direction: "top")
        XCTAssertEqual(r, "scrolled:top")
        let y0 = await browser.eval("Math.round(window.scrollY)")
        XCTAssertEqual(y0, "0")
        r = await browser.scroll(direction: "#far")
        // A selector (or a ref_N) routes to scrollTo, which now reports where the
        // element came to rest — "SCROLLED:<left>,<top> <width>x<height>" — instead
        // of a bare "scrolled:selector". The numbers depend on the viewport, so only
        // the shape is pinned here.
        XCTAssertNotNil(r.range(of: #"^SCROLLED:-?\d+,-?\d+ \d+x\d+$"#, options: .regularExpression), r)
        r = await browser.scroll(direction: "#absent")
        XCTAssertEqual(r, "NOT_FOUND")
    }

    func testWaitForSelectorTextAndTimeouts() async {
        await page("<p id=here>Hello waiting world</p>")
        var r = await browser.waitFor(selector: "#here", text: nil, timeoutSeconds: 5)
        XCTAssertEqual(r, "ready:selector:#here")
        r = await browser.waitFor(selector: nil, text: "waiting world", timeoutSeconds: 5)
        XCTAssertEqual(r, "ready:text")
        r = await browser.waitFor(selector: nil, text: nil, timeoutSeconds: 5)
        XCTAssertEqual(r, "ready:loaded")
        r = await browser.waitFor(selector: "#never", text: nil, timeoutSeconds: 0.1)
        XCTAssertEqual(r, "timeout after 0.1s", "the wait is bounded (floor 0.5s internally)")
    }

    func testEvalReportsJavaScriptErrorsAndEmptyResults() async {
        await page("<p>x</p>")
        let bad = await browser.eval("throw new Error('boom')")
        XCTAssertTrue(bad.hasPrefix("[JS error]"), bad)
        let empty = await browser.eval("undefined")
        XCTAssertEqual(empty, "")
        let sum = await browser.eval("1 + 2")
        XCTAssertEqual(sum, "3")
    }

    func testZoomAndRequestedSizeAreClamped() async {
        await page("<p>z</p>")
        let r = await browser.setZoom(99)
        XCTAssertEqual(browser.zoom, 5.0)
        XCTAssertEqual(r, "5.0")
        _ = await browser.setZoom(0.01)
        XCTAssertEqual(browser.zoom, 0.25)

        browser.setRequestedSize(width: 10, height: 10)
        XCTAssertEqual(browser.requestedSize, CGSize(width: 200, height: 150))
        browser.setRequestedSize(width: 99_999, height: 99_999)
        XCTAssertEqual(browser.requestedSize, CGSize(width: 2400, height: 2000))
        browser.setRequestedSize(width: 640, height: nil)
        XCTAssertEqual(browser.requestedSize, CGSize(width: 640, height: 360), "missing dimension defaults")
        browser.setRequestedSize(width: nil, height: nil)
        XCTAssertNil(browser.requestedSize)
    }

    func testLoadEnforcesThePolicyAndNormalisesBareDomains() {
        XCTAssertFalse(browser.load("https://example.com"))
        XCTAssertEqual(browser.lastBlockedURL, "https://example.com")
        XCTAssertTrue(browser.rejectionReason(for: "https://example.com").hasPrefix("Open Web is off"))
        XCTAssertFalse(browser.load("file:///etc/hosts"))
        XCTAssertFalse(browser.load("example.com"), "bare domains get https:// and are then judged by the same policy")

        browser.openWebBrowsingEnabled = true
        XCTAssertTrue(browser.isAllowed(URL(string: "https://example.com")!))
        XCTAssertTrue(browser.load("http://127.0.0.1:9/never-listening"))
        XCTAssertNil(browser.lastBlockedURL)
        XCTAssertEqual(browser.currentURL, "http://127.0.0.1:9/never-listening")
        browser.openWebBrowsingEnabled = false
        XCTAssertFalse(browser.openWebBrowsingEnabled)
    }

    func testConsoleOutputOfSecondaryTabsIsCaptured() async {
        await page("<script>console.log('hello from tab'); console.error('bad thing')</script>")
        let deadline = expectation(description: "console captured")
        deadline.assertForOverFulfill = false
        browser.$consoleLog.sink { if $0.contains(where: { $0.text == "bad thing" }) { deadline.fulfill() } }.store(in: &bag)
        await fulfillment(of: [deadline], timeout: 10)
        XCTAssertTrue(browser.consoleLog.contains { $0.level == "log" && $0.text == "hello from tab" })
        XCTAssertTrue(browser.consoleLog.contains { $0.level == "error" && $0.text == "bad thing" })
        browser.clearConsole()
        XCTAssertTrue(browser.consoleLog.isEmpty)
    }

    func testBackForwardAreNoOpsWithoutHistory() {
        let fresh = SandboxedBrowserManager(secondaryTab: true)
        fresh.goBack(); fresh.goForward(); fresh.reload(); fresh.stopLoading()
        XCTAssertFalse(fresh.webView.canGoBack)
        XCTAssertFalse(fresh.isPrimary)
    }
}
