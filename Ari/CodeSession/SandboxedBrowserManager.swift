//
//  SandboxedBrowserManager.swift
//  Ari
//
//  Singleton wrapper around a WKWebView used by Code Session browser_* tools.
//
//  Default navigation policy (safe): loopback (127.0.0.1 / localhost / ::1)
//  plus a trusted package-CDN allow-list — for previewing workspace artifacts
//  and dev servers without open-internet access.
//
//  Optional Open Web mode (user opt-in): HTTPS sites on the public internet
//  are allowed. Still blocked: private/LAN hosts (SSRF), non-HTTPS public
//  URLs, file://, javascript:, and hard-blocked patterns. Mutating agent
//  actions (click/type/eval) stay behind Smart Auto approval.
//

import Foundation
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

@MainActor
final class SandboxedBrowserManager: NSObject, ObservableObject {
    /// Primary instance used by agent browser_* tools and default UI.
    static let shared = SandboxedBrowserManager(isPrimary: true)

    /// The WKWebView for this browser tab. Hosted by SandboxedBrowserView.
    let webView: WKWebView
    /// Whether this is the agent-facing primary instance.
    let isPrimary: Bool

    @Published var currentURL: String = ""
    @Published var isLoading: Bool = false
    @Published var pageTitle: String = ""
    @Published var lastBlockedURL: String?

    /// AI-requested pixel size for the WebView. nil = let the host SwiftUI
    /// layout decide (default). When set, SandboxedBrowserView clamps to
    /// these dimensions so the AI can simulate viewport tests / responsive
    /// breakpoint checks without the user resizing manually.
    @Published var requestedSize: CGSize?

    /// True while the iOS browser sheet is on screen and hosting the web view.
    ///
    /// `SandboxedBrowserView` vends the single shared `webView`, so exactly one
    /// SwiftUI host may claim it at a time. Nothing reads this to decide
    /// whether to render any more — `ensureHosted()` keeps the view in a window
    /// regardless — but the sheet still records its state so the offscreen host
    /// is only re-attached once the sheet has actually let go.
    @Published var isPresentedInSheet = false

    /// Current zoom factor (1.0 = native). 0.25–5.0 clamp range.
    @Published var zoom: Double = 1.0

    /// Tail of recent `console.log/warn/error` messages emitted by the page.
    /// Captured via a WKUserScript that re-posts to a WKScriptMessageHandler.
    @Published private(set) var consoleLog: [ConsoleEntry] = []

    struct ConsoleEntry: Identifiable {
        let id = UUID()
        let level: String   // "log" | "warn" | "error"
        let text: String
        let timestamp: Date
    }

    private static let openWebBrowsingKey = "ari.browser.openWebBrowsingEnabled"

    /// When true, the browser may load public HTTPS websites (not just loopback/CDN).
    /// Off by default. Private/LAN hosts and non-HTTPS public URLs stay blocked.
    var openWebBrowsingEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.openWebBrowsingKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.openWebBrowsingKey)
            objectWillChange.send()
            // Wipe ephemeral session state when leaving open web so cookies from
            // remote sites don't linger while the user thinks they're back on
            // loopback-only mode. nonPersistent data store still holds session
            // data until cleared.
            if !newValue {
                clearWebsiteData()
            }
        }
    }

    /// Extra browser tab (agent tools keep using `shared`).
    convenience init(secondaryTab: Bool) {
        self.init(isPrimary: false)
        _ = secondaryTab
    }

    init(isPrimary: Bool) {
        self.isPrimary = isPrimary
        // User content controller injects a tiny console-capture script so
        // browser_console_logs() can return what the page printed.
        let userContent = WKUserContentController()
        let captureScript = """
        (function() {
            if (window.__ariConsoleInstalled) return;
            window.__ariConsoleInstalled = true;
            var send = function(level, args) {
                try {
                    var text = Array.prototype.slice.call(args).map(function(a) {
                        if (typeof a === 'string') return a;
                        try { return JSON.stringify(a); } catch (_) { return String(a); }
                    }).join(' ');
                    window.webkit.messageHandlers.ariConsole.postMessage({level: level, text: text});
                } catch (_) {}
            };
            ['log','warn','error','info'].forEach(function(lvl) {
                var orig = console[lvl].bind(console);
                console[lvl] = function() { send(lvl, arguments); orig.apply(null, arguments); };
            });
            window.addEventListener('error', function(e) {
                send('error', [e.message + ' @ ' + e.filename + ':' + e.lineno]);
            });
        })();
        """
        let injectedScript = WKUserScript(source: captureScript,
                                          injectionTime: .atDocumentStart,
                                          forMainFrameOnly: false)
        userContent.addUserScript(injectedScript)

        let config = WKWebViewConfiguration()
        config.userContentController = userContent
        // Don't keep any persistent cookies / cache — feature is for live preview only.
        // Each tab gets its own non-persistent store so tabs don't share cookies.
        config.websiteDataStore = .nonPersistent()
        // Disable JS-driven navigation to non-loopback URLs at the data-detector layer too.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        // WebKit can report didFinish a beat before it publishes the document
        // title, so pageTitle read there is empty for fast pages. Track the
        // title itself rather than sampling it at one moment.
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] web, _ in
            Task { @MainActor [weak self] in self?.pageTitle = web.title ?? "" }
        }

        // Web Inspector — opt in so a developer can attach Safari's
        // Inspector to the sandboxed WebView (Safari → Develop →
        // [This Mac] → Ari → Ari Browser). Requires macOS 13.3+ / iOS 16.4+.
        // Defaults to false on releases for users who haven't enabled
        // Safari's Develop menu, but is a single bool flip so we always
        // enable it.
        if #available(macOS 13.3, iOS 16.4, *) {
            self.webView.isInspectable = true
        }

        // Unique handler name per instance so multi-tab message handlers don't clash.
        let handlerName = isPrimary ? "ariConsole" : "ariConsole_\(ObjectIdentifier(self).hashValue)"
        userContent.add(self, name: handlerName)
        // Primary keeps ariConsole for existing scripts; extra tabs inject a matching name.
        if !isPrimary {
            let retarget = """
            (function() {
              var n = '\(handlerName)';
              if (!window.webkit || !window.webkit.messageHandlers[n]) return;
              var send = function(level, args) {
                try {
                  var text = Array.prototype.slice.call(args).map(function(a) {
                    if (typeof a === 'string') return a;
                    try { return JSON.stringify(a); } catch (_) { return String(a); }
                  }).join(' ');
                  window.webkit.messageHandlers[n].postMessage({level: level, text: text});
                } catch (_) {}
              };
              ['log','warn','error','info'].forEach(function(lvl) {
                var orig = console[lvl].bind(console);
                console[lvl] = function() { send(lvl, arguments); orig.apply(null, arguments); };
              });
            })();
            """
            userContent.addUserScript(WKUserScript(source: retarget, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Show a friendly placeholder until the user navigates.
        loadPlaceholder()
    }

    // MARK: - Public navigation API

    /// Returns true if the URL string resolves to a loopback host.
    /// Used by the address bar before calling load(_:).
    nonisolated static func isLoopback(_ url: URL) -> Bool {
        guard url.scheme == "http" || url.scheme == "https" else { return false }
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    /// Trusted CDN allow-list — popular package CDNs whose top-level
    /// navigations and subresource loads (script / link / img) are
    /// permitted in addition to loopback. Goal: workspace pages can
    /// pull React/Vue/Tailwind/etc. without needing to vendor the
    /// scripts locally, while keeping the surface narrow enough that
    /// arbitrary outbound traffic is still blocked.
    ///
    /// The list mixes the highest-popularity package CDNs (jsDelivr,
    /// unpkg, cdnjs, esm.sh, Skypack) with widely-used framework
    /// scriptfile CDNs (Tailwind Play CDN, ajax.googleapis, jQuery,
    /// Bootstrap). Subdomains of these hosts are also matched.
    nonisolated static let builtinTrustedCDNHosts: [String] = [
        "cdn.jsdelivr.net",
        "fastly.jsdelivr.net",
        "unpkg.com",
        "cdnjs.cloudflare.com",
        "esm.sh",
        "cdn.skypack.dev",
        "ga.jspm.io",
        "jspm.dev",
        "cdn.tailwindcss.com",
        "code.jquery.com",
        "ajax.googleapis.com",
        "stackpath.bootstrapcdn.com",
        "maxcdn.bootstrapcdn.com",
        "fonts.googleapis.com",
        "fonts.gstatic.com"
    ]

    nonisolated private static let userCDNHostsDefaultsKey = "ari.browser.userTrustedCDNHosts"

    /// User-extended CDN allow-list. Persisted to UserDefaults. The
    /// browser allows hosts in builtinTrustedCDNHosts ∪ userTrustedCDNHosts.
    nonisolated static func userTrustedCDNHosts() -> [String] {
        (UserDefaults.standard.array(forKey: userCDNHostsDefaultsKey) as? [String])?
            .map { $0.lowercased() } ?? []
    }

    static func setUserTrustedCDNHosts(_ hosts: [String]) {
        let cleaned = hosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        UserDefaults.standard.set(cleaned, forKey: userCDNHostsDefaultsKey)
    }

    /// Returns true if the host is a trusted CDN (built-in or user-added).
    nonisolated static func isTrustedCDN(_ url: URL) -> Bool {
        guard url.scheme == "http" || url.scheme == "https" else { return false }
        guard let host = url.host?.lowercased() else { return false }
        // userTrustedCDNHosts reads UserDefaults — safe from any thread.
        let trusted = builtinTrustedCDNHosts + userTrustedCDNHosts()
        for entry in trusted {
            if host == entry || host.hasSuffix("." + entry) {
                return true
            }
        }
        return false
    }

    /// True when the host is a private, link-local, or otherwise non-public
    /// network address. Used to block open-web SSRF into the user's LAN.
    /// Loopback is handled separately and is always allowed.
    nonisolated static func isPrivateOrLocalNetworkHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "127.0.0.1" || h == "::1" || h.hasSuffix(".local") {
            // Loopback / Bonjour — not "open web"; classified elsewhere.
            return true
        }
        // IPv4 private / link-local / CGNAT
        if let ipv4 = parseIPv4(h) {
            let a = ipv4.0, b = ipv4.1
            if a == 10 { return true }                         // 10.0.0.0/8
            if a == 127 { return true }                        // loopback range
            if a == 0 { return true }
            if a == 169 && b == 254 { return true }             // link-local
            if a == 172 && (16...31).contains(b) { return true } // 172.16/12
            if a == 192 && b == 168 { return true }             // 192.168/16
            if a == 100 && (64...127).contains(b) { return true } // CGNAT
            if a >= 224 { return true }                        // multicast / reserved
            return false
        }
        // IPv6 ULA / link-local
        if h.contains(":") {
            if h.hasPrefix("fe80") || h.hasPrefix("fc") || h.hasPrefix("fd") || h == "::" {
                return true
            }
        }
        return false
    }

    nonisolated private static func parseIPv4(_ host: String) -> (Int, Int, Int, Int)? {
        let parts = host.split(separator: ".").map(String.init)
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]),
              let c = Int(parts[2]), let d = Int(parts[3]),
              (0...255).contains(a), (0...255).contains(b),
              (0...255).contains(c), (0...255).contains(d) else { return nil }
        return (a, b, c, d)
    }

    /// True for a public-internet HTTPS URL that Open Web mode may load.
    nonisolated static func isSafePublicHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        // No credentials in the URL (user:pass@host) — phishing / leak surface.
        if url.user != nil || url.password != nil { return false }
        if isPrivateOrLocalNetworkHost(host) { return false }
        return true
    }

    /// Whether this URL is currently permitted under the active policy.
    /// Prefer the overload that takes `openWebEnabled` when not on the main actor.
    func isAllowed(_ url: URL) -> Bool {
        Self.isAllowed(url, openWebEnabled: openWebBrowsingEnabled)
    }

    /// Pure policy check (testable without touching the singleton's published state).
    nonisolated static func isAllowed(_ url: URL, openWebEnabled: Bool) -> Bool {
        // about:blank / empty used internally
        if url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc" {
            return true
        }
        if isLoopback(url) { return true }
        if isTrustedCDN(url) { return true }

        // Reject dangerous schemes always
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "file" || scheme == "javascript" || scheme == "data"
            || scheme == "blob" || scheme == "ftp" || scheme == "ws" || scheme == "wss" {
            return false
        }

        guard openWebEnabled else { return false }
        return isSafePublicHTTPSURL(url)
    }

    /// Human-readable reason a URL was rejected (for tool errors / UI).
    /// Pass `openWebEnabled` explicitly when calling from a nonisolated context.
    nonisolated static func rejectionReason(for urlString: String, openWebEnabled: Bool) -> String {
        guard let url = URL(string: urlString) else {
            return "Invalid URL"
        }
        if isAllowed(url, openWebEnabled: openWebEnabled) { return "Allowed" }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "file" || scheme == "javascript" || scheme == "data" {
            return "Scheme '\(scheme)' is never allowed"
        }
        if scheme == "http", url.host != nil, !isLoopback(url) {
            return openWebEnabled
                ? "Open Web is HTTPS-only — use https:// for public sites (http is limited to loopback)"
                : "HTTP public sites blocked — enable Open Web and use HTTPS, or use loopback/CDN"
        }
        if let host = url.host, isPrivateOrLocalNetworkHost(host), !isLoopback(url) {
            return "Private/LAN host '\(host)' is blocked (prevents browsing the local network)"
        }
        if !openWebEnabled {
            return "Open Web is off — only loopback and trusted CDNs are allowed. Enable Open Web in the Browser panel to load public HTTPS sites."
        }
        return "URL not allowed by browser policy"
    }

    /// Convenience for main-actor UI that omits the openWeb flag.
    func rejectionReason(for urlString: String) -> String {
        Self.rejectionReason(for: urlString, openWebEnabled: openWebBrowsingEnabled)
    }

    /// Load a URL. Returns false (and records `lastBlockedURL`) if the URL
    /// fails the allow-list check. The WebView never sees a forbidden navigation.
    @discardableResult
    func load(_ urlString: String) -> Bool {
        // Normalize bare domains typed in the address bar (e.g. "example.com")
        var candidate = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.contains("://"),
           !candidate.hasPrefix("/"),
           candidate.contains("."),
           !candidate.contains(" ") {
            candidate = "https://\(candidate)"
        }
        guard let url = URL(string: candidate), Self.isAllowed(url, openWebEnabled: openWebBrowsingEnabled) else {
            lastBlockedURL = urlString
            return false
        }
        lastBlockedURL = nil
        // Flip the flag now, not when WebKit later reports didStartProvisionalNavigation:
        // browser_open calls waitForPageLoad() straight after load(), and a flag that is
        // still false makes it return before the navigation has even started.
        isLoading = true
        activeNavigation = webView.load(URLRequest(url: url))
        currentURL = url.absoluteString
        return true
    }

    /// Clear cookies / local storage for the non-persistent store (session wipe).
    func clearWebsiteData() {
        let store = webView.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            store.removeData(ofTypes: types, for: records) {
                // no-op
            }
        }
    }

    func reload() { track(webView.reload()) }

    /// History navigations start asynchronously; flag loading now so a caller that
    /// goes straight to waitForPageLoad() waits for the page it asked for instead of
    /// returning on the stale idle state (and reading the previous URL).
    private func track(_ navigation: WKNavigation?) {
        guard let navigation else { return }
        activeNavigation = navigation
        isLoading = true
    }

    /// Suspend until the page has finished loading OR `timeoutSeconds`
    /// elapses. Used by the agentic browser_screenshot tool so it doesn't
    /// fire while WebKit is still mid-render (which is why the AI was
    /// describing things that weren't actually visible in the capture).
    @MainActor
    func waitForPageLoad(timeoutSeconds: Double = 4.0) async {
        // Already idle? Done.
        if !isLoading { return }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while isLoading && Date() < deadline {
            try? await Task.sleep(nanoseconds: 80_000_000) // 80 ms
        }
        // Even after isLoading flips false, give a brief render budget so
        // late-painting CSS / web fonts / first-paint images settle.
        try? await Task.sleep(nanoseconds: 180_000_000)
    }
    /// The navigation whose callbacks own `isLoading`. A new load cancels the one
    /// before it, and WebKit still delivers that old navigation's didFinish /
    /// didFail afterwards; without this check those stale callbacks flipped
    /// `isLoading` false mid-load, so `waitForPageLoad` returned before the new
    /// page had finished and `pageTitle` was read empty.
    private var activeNavigation: WKNavigation?
    private var titleObservation: NSKeyValueObservation?

    /// True when a finish/fail callback belongs to a navigation that has been
    /// superseded and must not touch the loading state.
    private func isStale(_ navigation: WKNavigation?) -> Bool {
        guard let active = activeNavigation, let navigation else { return false }
        return active !== navigation
    }
    func stopLoading() { webView.stopLoading() }
    func goBack() { if webView.canGoBack { track(webView.goBack()) } }
    func goForward() { if webView.canGoForward { track(webView.goForward()) } }

    func loadPlaceholder() {
        let openWeb = openWebBrowsingEnabled
        let openWebLine = openWeb
            ? "<p style=\"color:#8f8\">Open Web is <b>on</b> — public HTTPS sites are allowed. Private/LAN hosts stay blocked.</p>"
            : "<p style=\"opacity:0.7\">Open Web is <b>off</b>. Enable it in the Browser panel to load public HTTPS sites safely.</p>"
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>Ari Browser</title>
        <style>
            body { font: 14px -apple-system; background: #1e1e1e; color: #ccc;
                   display: flex; align-items: center; justify-content: center;
                   height: 100vh; margin: 0; }
            .box { text-align: center; padding: 2rem; max-width: 36rem; }
            code { background: #333; padding: 2px 6px; border-radius: 3px; }
        </style></head><body><div class="box">
        <h2>Ari Browser</h2>
        <p>Always allowed: loopback + trusted package CDNs</p>
        <p><code>http://127.0.0.1:&lt;port&gt;</code> · <code>http://localhost:&lt;port&gt;</code></p>
        \(openWebLine)
        <p style="opacity:0.6">Start the local server, open a workspace file, or paste a URL above.</p>
        </div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    // MARK: - Offscreen host

    #if os(iOS)
    /// A window that keeps the web view rendering when no SwiftUI view hosts it.
    ///
    /// The browser used to be permanently embedded in code-session settings for
    /// exactly this reason. Now that it lives in a sheet the user opens and
    /// closes, that guarantee has to come from somewhere else: an unhosted
    /// WKWebView does not render, and `takeSnapshot(afterScreenUpdates: true)`
    /// on one can never call back. The window sits one level BELOW the app's
    /// own, is not hidden (a hidden window does not render) and takes no touches,
    /// so it is invisible but composited — which is what the snapshot needs.
    private var offscreenWindow: UIWindow?

    /// Put the web view back in a window if nothing else is showing it.
    func ensureHosted() {
        guard !isPresentedInSheet, webView.superview == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState != .background })
        else { return }

        let window = offscreenWindow ?? {
            let w = UIWindow(windowScene: scene)
            // Big enough that a screenshot is worth taking; the sheet resizes
            // the view itself when it takes over.
            w.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
            w.windowLevel = .normal - 1
            w.isUserInteractionEnabled = false
            w.isHidden = false
            offscreenWindow = w
            return w
        }()

        webView.frame = window.bounds
        window.addSubview(webView)
    }
    #else
    /// macOS keeps the browser in the always-present sidebar pane, so there is
    /// nothing to re-host.
    func ensureHosted() {}
    #endif

    // MARK: - Agentic capabilities used by browser_* tool calls

    /// Take a PNG screenshot of the entire visible WebView bounds.
    /// Returns base64-encoded PNG data, or nil on failure.
    ///
    /// `afterScreenUpdates = true` needs the web view to be in a window and
    /// rendering; with no host it can simply never call back, which used to
    /// hang the agentic loop on `browser_screenshot`. Two guards: the view is
    /// always in one (`ensureHosted`), and a snapshot that has not answered in
    /// a few seconds is retried without waiting for screen updates — a stale
    /// frame beats a wedged tool call.
    func screenshotPNGBase64() async -> String? {
        ensureHosted()
        if let shot = await snapshot(afterScreenUpdates: true, timeout: 4) { return shot }
        return await snapshot(afterScreenUpdates: false, timeout: 4)
    }

    private func snapshot(afterScreenUpdates: Bool, timeout: TimeInterval) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                await self.rawSnapshot(afterScreenUpdates: afterScreenUpdates)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func rawSnapshot(afterScreenUpdates: Bool) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = afterScreenUpdates
            webView.takeSnapshot(with: config) { image, _ in
                guard let image = image else { continuation.resume(returning: nil); return }
                #if os(macOS)
                guard let tiff = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff),
                      let png = bitmap.representation(using: .png, properties: [:]) else {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: png.base64EncodedString())
                #else
                // UIKit path — UIImage.pngData() handles the conversion directly.
                guard let png = image.pngData() else {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: png.base64EncodedString())
                #endif
            }
        }
    }

    /// Run an arbitrary JS snippet against the current page. Returns the
    /// stringified result (or an error message). The snippet runs in a fresh
    /// expression context — if the caller wants the page's globals, they need
    /// to reference them through `window`.
    func eval(_ js: String) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            webView.evaluateJavaScript(js) { value, error in
                if let error = error {
                    continuation.resume(returning: "[JS error] \(error.localizedDescription)")
                    return
                }
                if let value = value {
                    continuation.resume(returning: String(describing: value))
                } else {
                    continuation.resume(returning: "")
                }
            }
        }
    }

    /// Extract the visible text content of the page (rough `document.body.innerText`).
    func pageText() async -> String {
        await eval("document.body ? document.body.innerText : ''")
    }

    /// Clear the captured console buffer.
    func clearConsole() { consoleLog.removeAll() }

    /// Programmatic resize of the embedded WebView. Clamped to a sane range
    /// so an AI bug can't make the panel disappear or push the rest of the UI
    /// off-screen. Pass nil to release back to the SwiftUI host's preferred
    /// size (the user-resized height).
    func setRequestedSize(width: Double?, height: Double?) {
        if width == nil && height == nil {
            requestedSize = nil
            return
        }
        let w = max(200, min(width ?? 800, 2400))
        let h = max(150, min(height ?? 360, 2000))
        requestedSize = CGSize(width: w, height: h)
    }

    /// Set the page zoom factor. Applied via JS on the page so it works on
    /// both macOS and iOS (WKWebView's pageZoom is macOS-only). 1.0 = native.
    @discardableResult
    func setZoom(_ scale: Double) async -> String {
        let clamped = max(0.25, min(scale, 5.0))
        zoom = clamped
        return await eval("document.documentElement.style.zoom = '\(clamped)'; '\(clamped)'")
    }

    /// Current page snapshot for the agent (URL, title, readyState).
    func pageInfo() async -> String {
        let js = """
        (() => {
            return JSON.stringify({
                url: location.href,
                title: document.title || '',
                readyState: document.readyState,
                canGoBack: false,
                scrollY: window.scrollY || 0,
                scrollHeight: document.documentElement.scrollHeight || 0,
                innerHeight: window.innerHeight || 0
            });
        })();
        """
        var info = await eval(js)
        // Enrich with WebKit navigation state (not available from JS alone)
        let canBack = webView.canGoBack
        let canForward = webView.canGoForward
        if let data = info.data(using: .utf8),
           var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            obj["canGoBack"] = canBack
            obj["canGoForward"] = canForward
            if let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
               let s = String(data: out, encoding: .utf8) {
                info = s
            }
        }
        return info
    }

    /// Scroll the page. `direction` is up|down|top|bottom or a CSS selector to scroll into view.
    /// `amount` is optional pixel delta for up/down (default 600).
    func scroll(direction: String, amount: Double = 600) async -> String {
        let dir = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let px = max(50, min(amount, 5000))
        switch dir {
        case "top":
            return await eval("window.scrollTo({top:0,behavior:'instant'}); 'scrolled:top'")
        case "bottom":
            return await eval("window.scrollTo({top:document.documentElement.scrollHeight,behavior:'instant'}); 'scrolled:bottom'")
        case "up":
            return await eval("window.scrollBy({top:-\(px),behavior:'instant'}); 'scrolled:up:\(Int(px))'")
        case "down":
            return await eval("window.scrollBy({top:\(px),behavior:'instant'}); 'scrolled:down:\(Int(px))'")
        default:
            // Treat as CSS selector
            let safeSel = jsEscape(direction)
            let js = """
            (() => {
                const el = document.querySelector(\(safeSel));
                if (!el) return 'NOT_FOUND';
                el.scrollIntoView({block:'center', behavior:'instant'});
                return 'scrolled:selector';
            })();
            """
            return await eval(js)
        }
    }

    /// Wait until a CSS selector matches, optional text appears in body, or timeout.
    func waitFor(selector: String?, text: String?, timeoutSeconds: Double = 8.0) async -> String {
        let deadline = Date().addingTimeInterval(max(0.5, min(timeoutSeconds, 30)))
        let sel = selector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let needle = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        while Date() < deadline {
            if !sel.isEmpty {
                let safeSel = jsEscape(sel)
                let found = await eval("document.querySelector(\(safeSel)) ? 'YES' : 'NO'")
                if found.contains("YES") { return "ready:selector:\(sel)" }
            }
            if !needle.isEmpty {
                let safeText = jsEscape(needle)
                let found = await eval("(document.body && document.body.innerText.includes(\(safeText))) ? 'YES' : 'NO'")
                if found.contains("YES") { return "ready:text" }
            }
            if sel.isEmpty && needle.isEmpty {
                // Just wait for network idle-ish load
                if !isLoading { return "ready:loaded" }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return "timeout after \(timeoutSeconds)s"
    }

    /// Select an option in a <select> by value or visible text.
    func selectOption(selector: String, value: String?, label: String?) async -> String {
        let safeSel = jsEscape(selector)
        let safeVal = jsEscape(value ?? "")
        let safeLabel = jsEscape(label ?? "")
        let js = """
        (() => {
            const el = document.querySelector(\(safeSel));
            if (!el || el.tagName !== 'SELECT') return 'NOT_SELECT';
            const wantVal = \(safeVal);
            const wantLabel = \(safeLabel);
            let matched = false;
            for (const opt of Array.from(el.options)) {
                if ((wantVal && opt.value === wantVal) ||
                    (wantLabel && (opt.textContent || '').trim() === wantLabel)) {
                    el.value = opt.value;
                    matched = true;
                    break;
                }
            }
            if (!matched) return 'OPTION_NOT_FOUND';
            el.dispatchEvent(new Event('input', {bubbles:true}));
            el.dispatchEvent(new Event('change', {bubbles:true}));
            return 'SELECTED:' + el.value;
        })();
        """
        return await eval(js)
    }

    /// AI-driven click on a CSS selector. Reports whether the element was
    /// found + clicked; uses dispatchEvent so React/Vue listeners actually
    /// fire (raw .click() skips some synthetic event paths).
    func click(selector: String) async -> String {
        let safeSel = jsEscape(selector)
        let js = """
        (() => {
            const el = document.querySelector(\(safeSel));
            if (!el) return 'NOT_FOUND';
            el.scrollIntoView({block:'center'});
            const rect = el.getBoundingClientRect();
            const ev = new MouseEvent('click', {
                bubbles: true, cancelable: true, view: window,
                clientX: rect.left + rect.width/2,
                clientY: rect.top + rect.height/2
            });
            el.dispatchEvent(ev);
            return 'CLICKED';
        })();
        """
        return await eval(js)
    }

    /// AI-driven typing into a form field OR a contenteditable element.
    /// Three paths chosen by element type:
    ///   - <input> / <textarea>  → React-compatible prototype value setter +
    ///                              input/change events (catches framework
    ///                              state bindings)
    ///   - contenteditable / textbox role → Selection.collapseToEnd +
    ///                              execCommand('insertText') which fires the
    ///                              beforeinput + input events modern rich-text
    ///                              editors (Lexical / Slate / ProseMirror /
    ///                              the major LLM chat UIs) listen for
    ///   - anything else → 'NOT_TYPABLE'
    /// Always dispatches a synthetic keydown/keyup pair around the insertion
    /// for apps that listen for those (some editors gate enter-submit on
    /// keydown). Optional submit fires Form.requestSubmit() after typing.
    func type(selector: String, text: String, submit: Bool = false) async -> String {
        let safeSel = jsEscape(selector)
        let safeText = jsEscape(text)
        let submitClause = submit
            ? "if (el.form) { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }"
            : ""
        let js = """
        (() => {
            const el = document.querySelector(\(safeSel));
            if (!el) return 'NOT_FOUND';
            el.focus();

            // Fire keydown so apps that gate on it (e.g. submit-on-enter)
            // see real keyboard activity. We use a generic "a" key as a
            // placeholder — most apps don't read .key for bulk inserts.
            try {
                el.dispatchEvent(new KeyboardEvent('keydown', {bubbles:true, key:'a'}));
            } catch (_) {}

            const tag = el.tagName;
            if (tag === 'INPUT' || tag === 'TEXTAREA') {
                const proto = tag === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                const desc = Object.getOwnPropertyDescriptor(proto, 'value');
                if (desc && desc.set) {
                    desc.set.call(el, \(safeText));
                } else {
                    el.value = \(safeText);
                }
                el.dispatchEvent(new Event('input', {bubbles:true}));
                el.dispatchEvent(new Event('change', {bubbles:true}));
            } else if (el.isContentEditable || el.getAttribute('role') === 'textbox') {
                // Move caret to the end so successive types append.
                const range = document.createRange();
                range.selectNodeContents(el);
                range.collapse(false);
                const sel = window.getSelection();
                sel.removeAllRanges();
                sel.addRange(range);
                // execCommand fires beforeinput + input which is exactly
                // what Lexical / Slate / ProseMirror / Draft.js listen for.
                let ok = false;
                try { ok = document.execCommand('insertText', false, \(safeText)); } catch (_) { ok = false; }
                if (!ok) {
                    // Fallback: dispatch a real InputEvent with inputType.
                    try {
                        el.dispatchEvent(new InputEvent('beforeinput', {bubbles:true, data:\(safeText), inputType:'insertText'}));
                        const t = document.createTextNode(\(safeText));
                        range.insertNode(t);
                        range.setStartAfter(t);
                        range.setEndAfter(t);
                        sel.removeAllRanges(); sel.addRange(range);
                        el.dispatchEvent(new InputEvent('input', {bubbles:true, data:\(safeText), inputType:'insertText'}));
                    } catch (_) {}
                }
            } else {
                return 'NOT_TYPABLE';
            }

            try {
                el.dispatchEvent(new KeyboardEvent('keyup', {bubbles:true, key:'a'}));
            } catch (_) {}

            \(submitClause)
            return 'TYPED';
        })();
        """
        return await eval(js)
    }

    /// Escape a Swift string for embedding into JS as a quoted string literal.
    /// JSONSerialization yields a guaranteed-valid JSON string (which is also
    /// a valid JS string), no manual backslash/quote handling needed.
    private func jsEscape(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
           let arr = String(data: data, encoding: .utf8) {
            // arr is `["..."]` — drop the brackets
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }
}

// MARK: - WKNavigationDelegate (allow-list + Open Web policy)

extension SandboxedBrowserManager: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url {
            if Self.isAllowed(url, openWebEnabled: openWebBrowsingEnabled) {
                decisionHandler(.allow); return
            }
            // about:blank / about:srcdoc used internally and by some SPA shells
            let abs = url.absoluteString
            if abs == "about:blank" || abs.hasPrefix("about:srcdoc") {
                decisionHandler(.allow); return
            }
            // Only surface blocked main-frame navigations in the UI (subresource
            // noise would spam lastBlockedURL when Open Web is off).
            if navigationAction.targetFrame?.isMainFrame != false {
                lastBlockedURL = url.absoluteString
            }
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Block attachment downloads — agentic browsing is for viewing pages, not saving binaries.
        if navigationResponse.canShowMIMEType == false {
            decisionHandler(.cancel)
            return
        }
        if let response = navigationResponse.response as? HTTPURLResponse {
            let disposition = response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
            if disposition.contains("attachment") {
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        activeNavigation = navigation
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isStale(navigation) { return }
        activeNavigation = nil
        isLoading = false
        if let url = webView.url?.absoluteString { currentURL = url }
        pageTitle = webView.title ?? ""
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if isStale(navigation) { return }
        activeNavigation = nil
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if isStale(navigation) { return }
        activeNavigation = nil
        isLoading = false
    }
}

// MARK: - WKUIDelegate (suppress alerts; reject popups)

extension SandboxedBrowserManager: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Disallow `window.open(...)` — keeps the agentic surface narrow.
        return nil
    }
}

// MARK: - WKScriptMessageHandler (console capture)

extension SandboxedBrowserManager: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // WebKit posts these on the main thread; the class is @MainActor so we can
        // read message.name/body and mutate consoleLog directly.
        guard message.name.hasPrefix("ariConsole") else { return }
        guard let dict = message.body as? [String: Any],
              let level = dict["level"] as? String,
              let text = dict["text"] as? String else { return }
        // Cap at 200 entries so the log doesn't grow unbounded.
        consoleLog.append(ConsoleEntry(level: level, text: text, timestamp: Date()))
        if consoleLog.count > 200 {
            consoleLog.removeFirst(consoleLog.count - 200)
        }
    }
}

// MARK: - SwiftUI host

#if os(macOS)
struct SandboxedBrowserView: NSViewRepresentable {
    @ObservedObject var manager: SandboxedBrowserManager = .shared

    func makeNSView(context: Context) -> WKWebView {
        return manager.webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        // Manager owns the view; nothing to push.
    }
}
#else
struct SandboxedBrowserView: UIViewRepresentable {
    @ObservedObject var manager: SandboxedBrowserManager = .shared

    func makeUIView(context: Context) -> WKWebView {
        return manager.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Manager owns the view; nothing to push.
    }
}
#endif
