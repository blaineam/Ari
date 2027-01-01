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
import Network
#if os(iOS)
import UIKit
#endif

/// Which loopback ports the agent's browser may open without asking. Anything
/// listening on this machine answers on loopback: Ollama, a database admin page,
/// a router bridge, Ari's own servers, a dev server with a debug endpoint. Only the
/// workspace preview server (`LocalHTTPServer`) is Ari's to show; any other port is
/// the person's decision, taken when they approve opening it or type it in the bar.
enum LoopbackPorts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var served = 0
    nonisolated(unsafe) private static var approved = Set<Int>()

    static let changed = Notification.Name("Ari.loopbackPortsChanged")

    static func setServed(_ port: Int) { lock.lock(); served = port; lock.unlock(); NotificationCenter.default.post(name: changed, object: nil) }
    static func approve(_ port: Int) { lock.lock(); approved.insert(port); lock.unlock(); NotificationCenter.default.post(name: changed, object: nil) }
    static func resetApproved() { lock.lock(); approved.removeAll(); lock.unlock(); NotificationCenter.default.post(name: changed, object: nil) }

    /// The loopback ports a page may reach: the preview server's and the ones the person opened.
    static var trustedPorts: [Int] {
        lock.lock(); defer { lock.unlock() }
        return (served != 0 ? [served] : []) + approved.sorted()
    }

    static func port(of url: URL) -> Int {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// Whether this loopback URL is on the preview server's port or one the
    /// person has opened on purpose.
    static func isTrusted(_ url: URL) -> Bool {
        let p = port(of: url)
        lock.lock(); defer { lock.unlock() }
        return (served != 0 && p == served) || approved.contains(p)
    }
}

@MainActor
final class SandboxedBrowserManager: NSObject, ObservableObject {
    /// Primary instance used by agent browser_* tools and default UI.
    static let shared = SandboxedBrowserManager(isPrimary: true)

    /// The tab the agent's browser_* tools currently drive. Defaults to the
    /// primary tab; `browser_tabs select/create` repoints it so the agent can
    /// keep a dev server and a docs page open at once. Reset to `shared` by
    /// BrowserTabStore when the targeted tab is closed.
    static var agentTarget: SandboxedBrowserManager = shared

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

    /// One captured network exchange — from the injected fetch/XHR wrapper or
    /// from a WKNavigation response (documents, frames). Bodies are only kept
    /// for textual content types and capped at `networkBodyCap` bytes.
    struct NetworkEntry: Identifiable {
        let id: String
        let type: String        // fetch | xhr | document | frame
        let method: String
        let url: String
        let status: Int
        let contentType: String
        let size: Int           // bytes/chars, -1 when unknown
        let durationMs: Int
        let error: String?
        var body: String?
        let bodyTruncated: Bool
        let timestamp: Date
    }

    /// Recent network exchanges for browser_network_log / browser_network_body.
    @Published private(set) var networkLog: [NetworkEntry] = []
    nonisolated static let networkLogCap = 300
    nonisolated static let networkBodyCap = 65_536
    private var navigationResponseSeq = 0

    /// Clear the captured network buffer.
    func clearNetworkLog() { networkLog.removeAll() }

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
            applySubresourcePolicy()
        }
    }

    private let contentController: WKUserContentController
    private var policyList: WKContentRuleList?
    private let policyID = "ari.browser.subresourcePolicy"
    private var appliedPolicyJSON: String?
    /// Bumped by every `applySubresourcePolicy` that changes the list; a compile task that is not the newest never installs (round 12).
    private var policyGeneration = 0

    /// Installs (or removes) the subresource allow-list. With Open Web off, a page
    /// may only load from loopback and trusted CDNs; with it on, the person has
    /// chosen to browse the public web and navigation policy alone applies.
    /// A failed compile leaves the navigation policy as the only control.
    func applySubresourcePolicy() {
        // Always installed: with Open Web on, public pages load but loopback/LAN services stay blocked.
        let json: String? = Self.subresourcePolicyRulesJSON(userHosts: Self.userTrustedCDNHosts(),
                                                           loopbackPorts: LoopbackPorts.trustedPorts, openWeb: openWebBrowsingEnabled)
        guard json != appliedPolicyJSON else { return }
        appliedPolicyJSON = json
        policyGeneration += 1
        let generation = policyGeneration
        guard let json else {
            if let old = policyList { contentController.remove(old); policyList = nil }
            return
        }
        // Round 11: compile the new list FIRST and swap afterwards. The old list used to be removed before the new one compiled, so subresource
        // loads ran with no private-range or loopback block while a compile was pending, or for good when it failed. A compile that fails now
        // installs a block-everything list (the page does not load its subresources) instead of leaving the gap.
        Task { @MainActor [weak self] in
            guard let id = self?.policyID else { return }
            let store = WKContentRuleListStore.default()
            var list = try? await store?.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
            if list == nil {
                // Round 12: block SUBRESOURCES only (the main document still loads, so a persistent compile failure does not brick all browsing).
                let blockAll = #"[{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","raw","svg-document","media"]},"action":{"type":"block"}}]"#
                list = try? await store?.compileContentRuleList(forIdentifier: id, encodedContentRuleList: blockAll)
                // Retry the real list at the next call, but only when this task is still the newest: a stale failure used to reset the applied
                // JSON of a newer list that had compiled, and then installed its block-all list over the good one.
                if self?.policyGeneration == generation { self?.appliedPolicyJSON = nil }
            }
            guard let self, let list, self.policyGeneration == generation else { return }
            if let old = self.policyList { self.contentController.remove(old) }
            self.contentController.add(list)
            self.policyList = list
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
        // Round 20: DNS pinning for the page itself. Every connection the web view makes (navigations, redirects, subresources, iframes) goes through a
        // loopback CONNECT proxy that resolves the name once, vets every address and dials the vetted address, so DNS rebinding cannot steer the page
        // to a private address. If the proxy cannot start, the web view is pointed at a dead loopback port: it loads nothing (fail closed).
        Self.applyPinningProxy(to: config.websiteDataStore)
        // Disable JS-driven navigation to non-loopback URLs at the data-detector layer too.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        self.webView = WKWebView(frame: .zero, configuration: config)
        self.contentController = userContent
        super.init()
        applySubresourcePolicy()
        // The trusted loopback ports change when the preview server (re)starts or a port is opened.
        NotificationCenter.default.addObserver(forName: LoopbackPorts.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySubresourcePolicy() }
        }

        // WebKit can report didFinish a beat before it publishes the document
        // title, so pageTitle read there is empty for fast pages. Track the
        // title itself rather than sampling it at one moment.
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] web, _ in
            Task { @MainActor [weak self] in self?.pageTitle = web.title ?? "" }
        }

        // Web Inspector — debug builds only. An attached inspector reads the page's
        // cookies, storage and network traffic, including a signed-in site the agent
        // drives; a shipped build leaves `isInspectable` at its default (false).
        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) {
            self.webView.isInspectable = true
        }
        #endif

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
        // Network capture: wrap fetch + XMLHttpRequest so browser_network_log
        // can list what the page requested (documents/frames are recorded
        // from WKNavigation responses in the navigation delegate).
        let networkHandler = isPrimary ? "ariNetwork" : "ariNetwork_\(ObjectIdentifier(self).hashValue)"
        userContent.add(self, name: networkHandler)
        userContent.addUserScript(WKUserScript(source: Self.networkCaptureScript(handler: networkHandler),
                                               injectionTime: .atDocumentStart,
                                               forMainFrameOnly: false))
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Show a friendly placeholder until the user navigates.
        loadPlaceholder()
    }

    /// JS that records fetch/XHR exchanges and posts them to `handler`.
    nonisolated private static func networkCaptureScript(handler: String) -> String {
        #"""
        (function() {
          if (window.__ariNetInstalled) return;
          window.__ariNetInstalled = true;
          var H = '\#(handler)';
          var seq = 0;
          var CAP = \#(networkBodyCap);
          function post(m) { try { window.webkit.messageHandlers[H].postMessage(m); } catch (_) {} }
          function abs(u) { try { return new URL(String(u), location.href).href; } catch (_) { return String(u); } }
          function textual(ct) {
            ct = (ct || '').toLowerCase();
            return ct.indexOf('text/') === 0 || ct.indexOf('json') >= 0 || ct.indexOf('xml') >= 0 ||
                   ct.indexOf('javascript') >= 0 || ct.indexOf('x-www-form-urlencoded') >= 0;
          }
          function nextId() { return 'n' + (++seq) + '_' + Date.now().toString(36); }
          var origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            window.fetch = function(input, init) {
              var id = nextId();
              var url = abs((typeof input === 'string') ? input : (input && input.url) || input);
              var method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
              var t0 = Date.now();
              return origFetch.apply(this, arguments).then(function(res) {
                var ct = '', cl = null;
                try { ct = res.headers.get('content-type') || ''; cl = res.headers.get('content-length'); } catch (_) {}
                var entry = { id: id, type: 'fetch', method: method, url: res.url || url, status: res.status,
                              contentType: ct, size: cl ? parseInt(cl, 10) : -1, ms: Date.now() - t0 };
                if (textual(ct)) {
                  try {
                    res.clone().text().then(function(b) {
                      if (entry.size < 0) entry.size = b.length;
                      entry.body = b.slice(0, CAP);
                      entry.bodyTruncated = b.length > CAP;
                      post(entry);
                    }, function() { post(entry); });
                  } catch (_) { post(entry); }
                } else {
                  post(entry);
                }
                return res;
              }, function(err) {
                post({ id: id, type: 'fetch', method: method, url: url, status: 0, error: String(err), ms: Date.now() - t0 });
                throw err;
              });
            };
          }
          var XP = XMLHttpRequest.prototype;
          var origOpen = XP.open, origSend = XP.send;
          XP.open = function(m, u) { this.__ariM = m; this.__ariU = u; return origOpen.apply(this, arguments); };
          XP.send = function() {
            var x = this, id = nextId(), t0 = Date.now();
            x.addEventListener('loadend', function() {
              var ct = '';
              try { ct = x.getResponseHeader('content-type') || ''; } catch (_) {}
              var entry = { id: id, type: 'xhr', method: String(x.__ariM || 'GET').toUpperCase(),
                            url: abs(x.__ariU || ''), status: x.status, contentType: ct, size: -1, ms: Date.now() - t0 };
              try {
                if ((x.responseType === '' || x.responseType === 'text') && typeof x.responseText === 'string') {
                  entry.size = x.responseText.length;
                  entry.body = x.responseText.slice(0, CAP);
                  entry.bodyTruncated = x.responseText.length > CAP;
                }
              } catch (_) {}
              post(entry);
            });
            return origSend.apply(this, arguments);
          };
        })();
        """#
    }

    fileprivate func recordNetwork(_ entry: NetworkEntry) {
        networkLog.append(entry)
        if networkLog.count > Self.networkLogCap {
            networkLog.removeFirst(networkLog.count - Self.networkLogCap)
        }
    }

    // MARK: - Public navigation API

    /// WebKit content-blocker rules that hold SUBRESOURCE loads (fetch, XHR, img,
    /// script, WebSocket) to the same allow-list navigations obey. The navigation
    /// delegate never sees those, so without this a page the agent wrote (or one
    /// from a CDN) could post workspace data to any host while "Open Web" is off.
    /// Block every http(s)/ws(s) URL, then un-block loopback and trusted CDNs.
    /// url-filter has no alternation or grouping, so one rule per host.
    nonisolated static func subresourcePolicyRulesJSON(userHosts: [String], loopbackPorts: [Int] = [], openWeb: Bool = false) -> String {
        func escape(_ host: String) -> String { host.replacingOccurrences(of: ".", with: "\\.") }
        func rule(_ filter: String, _ action: String) -> [String: Any] {
            ["trigger": ["url-filter": filter], "action": ["type": action]]
        }
        let loopbackHosts = ["127\\.0\\.0\\.1", "localhost", "\\[::1\\]"]
        var rules: [[String: Any]] = []
        if openWeb {
            // Open Web: public pages may load, but never the services on this machine or network.
            // A page the agent opens must not `fetch('http://127.0.0.1:11434/api/tags')` (Ollama allows
            // loopback origins) or open a WebSocket to a dev server or the Node inspector.
            for scheme in ["^https?://", "^wss?://"] {
                for host in loopbackHosts { rules.append(rule(scheme + host, "block")) }
                for prefix in ["10\\.", "192\\.168\\.", "169\\.254\\.", "0\\.0\\.0\\.0", "100\\.6[4-9]\\.", "100\\.[7-9][0-9]\\.", "100\\.1[0-2][0-9]\\."]
                    + (16...31).map({ "172\\.\($0)\\." }) {
                    rules.append(rule(scheme + prefix, "block"))
                }
                // Round 9: every other spelling of "inside the network". An IPv6 literal (`[fd00::1]`, `[fe80::1]`,
                // `[::ffff:10.0.0.1]`) is never a public subresource host; a name with no dot (`router`, `nas`) or only
                // digits (`2130706433`, `0x7f000001`) resolves locally; `127.1` is loopback; a userinfo section
                // (`https://x@10.0.0.1/`) hides the real host from a prefix rule; and the private name suffixes.
                // (Content-rule regexes have no alternation or groups: each spelling is its own rule, and a host that ends the
                // URL is a second rule with `$`.)
                rules.append(rule(scheme + "\\[", "block"))
                rules.append(rule(scheme + "127\\.", "block"))
                rules.append(rule(scheme + "[^/?#]*@", "block"))
                for tail in ["[/?#:]", "$"] {
                    rules.append(rule(scheme + "[^/?#.:@]+" + tail, "block"))
                    rules.append(rule(scheme + "[0-9]+" + tail, "block"))
                    rules.append(rule(scheme + "0x[0-9a-f]+" + tail, "block"))
                    for suffix in ["internal", "lan", "home\\.arpa", "intranet", "corp", "localhost", "private", "local", "ts\\.net"] {
                        rules.append(rule(scheme + "[^/?#]*\\." + suffix + tail, "block"))
                    }
                }
            }
        } else {
            rules = [rule("^https?://", "block"), rule("^wss?://", "block")]
        }
        // Loopback is reachable only on a trusted port: the preview server's own, or one the person opened.
        // (Every other port is a local service a page must not talk to.) WebSockets only on those ports too.
        // The host must END at a boundary (`/ ? #` or end of URL, a port only for loopback), so
        // `127.0.0.1.evil.com` and `unpkg.com:x@evil.com` stay blocked.
        for scheme in ["^https?://", "^wss?://"] {
            for host in loopbackHosts {
                for port in Set(loopbackPorts).sorted() where port > 0 && port < 65536 {
                    for tail in ["[/?#]", "$"] {
                        rules.append(rule("\(scheme)\(host):\(port)\(tail)", "ignore-previous-rules"))
                    }
                }
            }
        }
        if openWeb {
            let data = (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])) ?? Data("[]".utf8)
            return String(decoding: data, as: UTF8.self)
        }
        for host in builtinTrustedCDNHosts + userHosts {
            let h = host.lowercased().trimmingCharacters(in: .whitespaces)
            // Hosts come from user settings: only plain hostnames become rules.
            guard !h.isEmpty, h.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { continue }
            for tail in ["[/?#]", "$"] {
                rules.append(rule("^https?://" + escape(h) + tail, "ignore-previous-rules"))
                // Any subdomain (the dot before the host is required; `@` is excluded
                // so a userinfo section cannot impersonate the host).
                rules.append(rule("^https?://[^/@?#:]*\\." + escape(h) + tail, "ignore-previous-rules"))
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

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
        Task { @MainActor in shared.applySubresourcePolicy() }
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
        var h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // `localhost.` and `10.0.0.1.` are the same hosts as without the dot.
        while h.hasSuffix(".") { h.removeLast() }
        if h.isEmpty { return true }
        // Zone id on a link-local literal (fe80::1%en0).
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }

        // IPv6 literal: parse it rather than guessing from a prefix, so
        // `::ffff:10.0.0.1`, `0:0:0:0:0:0:0:1` and 6to4/NAT64 wrappers of a
        // private IPv4 are all caught.
        if h.contains(":") {
            var addr = in6_addr()
            guard inet_pton(AF_INET6, h, &addr) == 1 else { return true } // unparseable: never "public"
            let b = withUnsafeBytes(of: &addr) { Array($0) }
            if b.allSatisfy({ $0 == 0 }) { return true }                              // ::
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }       // ::1
            if b[0] & 0xfe == 0xfc { return true }                                    // fc00::/7 ULA
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return true }                    // fe80::/10
            if b[0] == 0xfe && b[1] & 0xc0 == 0xc0 { return true }                    // fec0::/10 site-local
            if b[0] == 0xff { return true }                                           // multicast
            // ::ffff:a.b.c.d (mapped) and ::a.b.c.d (compatible)
            if b[0..<10].allSatisfy({ $0 == 0 }) && ((b[10] == 0xff && b[11] == 0xff) || (b[10] == 0 && b[11] == 0)) {
                return isPrivateIPv4(b[12], b[13], b[14], b[15])
            }
            // 64:ff9b::/96 (NAT64)
            if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..<12].allSatisfy({ $0 == 0 }) {
                return isPrivateIPv4(b[12], b[13], b[14], b[15])
            }
            // 2002::/16 (6to4) embeds the IPv4 in bytes 2...5
            if b[0] == 0x20 && b[1] == 0x02 { return isPrivateIPv4(b[2], b[3], b[4], b[5]) }
            return false
        }

        // IPv4 in any spelling the system resolver accepts: 2130706433,
        // 0x7f000001, 0177.0.0.1, 127.1. inet_aton understands them all, and
        // an attacker URL can use any of them to name 127.0.0.1 or a LAN host.
        if h.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == "x" }),
           h.first?.isNumber == true {
            var v4 = in_addr()
            if inet_aton(h, &v4) != 0 {
                let n = UInt32(bigEndian: v4.s_addr)
                return isPrivateIPv4(UInt8(n >> 24), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff))
            }
            // Looks numeric but is not a valid address ("999.1.1.1"): not a host.
            if h.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        }

        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") || h.hasSuffix(".internal")
            || h.hasSuffix(".lan") || h.hasSuffix(".home.arpa") || h.hasSuffix(".intranet") || h.hasSuffix(".corp")
            || h.hasSuffix(".ts.net") || h.hasSuffix(".private") || h.hasSuffix(".test") || h.hasSuffix(".example") || h == "ts.net" {
            return true
        }
        // A bare single-label name ("router", "nas") resolves through the
        // local search domain or mDNS, never the public DNS.
        if !h.contains(".") { return true }
        return false
    }

    nonisolated private static func isPrivateIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        if a == 10 || a == 127 || a == 0 { return true }
        if a == 169 && b == 254 { return true }              // link-local
        if a == 172 && (16...31).contains(b) { return true } // 172.16/12
        if a == 192 && b == 168 { return true }              // 192.168/16
        if a == 192 && b == 0 && c == 0 { return true }      // 192.0.0.0/24
        if a == 198 && (b == 18 || b == 19) { return true }  // benchmarking
        if a == 100 && (64...127).contains(b) { return true } // CGNAT
        if a >= 224 { return true }                          // multicast / reserved
        return false
    }

    /// Whether the name resolves (via the system resolver) to any private,
    /// loopback or link-local address. Catches public hostnames that point at
    /// the LAN (`10.0.0.1.nip.io`, `localtest.me`). Blocking: call off the main
    /// actor. An unresolvable name is reported as not private; the request
    /// itself will fail.
    nonisolated static func resolvesToPrivateAddress(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let n = node {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(n.pointee.ai_addr, n.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0,
               isPrivateOrLocalNetworkHost(String(cString: buf)) {
                return true
            }
            node = n.pointee.ai_next
        }
        return false
    }

    /// Why the agent's `web_fetch` may not request this URL, or nil when it may.
    /// The tool is auto-approved as read-only, so it must not be a way to reach
    /// loopback services, the user's LAN or cloud metadata endpoints, or to
    /// smuggle data out to a non-web scheme. Blocking (DNS): call off the main actor.
    /// `webFetchRefusal` for a page navigation, through the bounded gate (dedicated queue, concurrency and backlog caps, 60 s cache
    /// per host, 3 s timeout). A literal address or an unresolvable name needs no lookup and is judged at once.
    nonisolated static func navigationRefusal(for url: URL) async -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else { return webFetchRefusal(for: url) }
        NavigationDNSGate.shared.setResolver { h in
            guard let u = URL(string: "https://\(h.contains(":") ? "[\(h)]" : h)/") else { return "Invalid address" }
            return SandboxedBrowserManager.webFetchRefusal(for: u)
        }
        return await NavigationDNSGate.shared.check(host: host)
    }

    nonisolated static func webFetchRefusal(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return "Only http(s) URLs can be fetched"
        }
        guard let host = url.host, !host.isEmpty else { return "URL has no host" }
        if url.user != nil || url.password != nil { return "URLs with embedded credentials are not fetched" }
        if isPrivateOrLocalNetworkHost(host) || resolvesToPrivateAddress(host) {
            return "Refusing to fetch a loopback, private or local-network address (\(host)). Use run_command or the browser for local services."
        }
        return nil
    }

    /// Route a web view's data store through `PinningProxy` (round 20). Main-actor: `WKWebsiteDataStore` is.
    static func applyPinningProxy(to store: WKWebsiteDataStore) {
        let port = PinningProxy.shared.start() ?? 1   // port 1: nothing listens, every load fails
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port) ?? 1)
        store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: endpoint)]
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
        // An address the person (or an approved tool call) asked for is the only way
        // another loopback port becomes reachable; a page cannot navigate there itself.
        if Self.isLoopback(url) { LoopbackPorts.approve(LoopbackPorts.port(of: url)) }
        // Flip the flag now, not when WebKit later reports didStartProvisionalNavigation:
        // browser_open calls waitForPageLoad() straight after load(), and a flag that is
        // still false makes it return before the navigation has even started.
        isLoading = true
        // The last page's title says nothing about this one, should this one be slow to arrive.
        pageTitle = ""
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
        await screenshotPNGBase64(rect: nil, scale: 1)
    }

    /// Snapshot a sub-rectangle of the viewport (CSS px, origin top-left),
    /// optionally upscaled so small UI can be inspected. `rect` nil = whole view.
    func screenshotPNGBase64(rect: CGRect?, scale: Double) async -> String? {
        ensureHosted()
        if let shot = await snapshot(afterScreenUpdates: true, timeout: 4, rect: rect, scale: scale) { return shot }
        return await snapshot(afterScreenUpdates: false, timeout: 4, rect: rect, scale: scale)
    }

    private func snapshot(afterScreenUpdates: Bool, timeout: TimeInterval,
                          rect: CGRect? = nil, scale: Double = 1) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                await self.rawSnapshot(afterScreenUpdates: afterScreenUpdates, rect: rect, scale: scale)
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

    private func rawSnapshot(afterScreenUpdates: Bool, rect: CGRect? = nil, scale: Double = 1) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = afterScreenUpdates
            if let rect, rect.width > 0, rect.height > 0 {
                // Clamp to the visible bounds so a bad rectangle can't yield an empty image.
                let bounds = webView.bounds
                let clamped = rect.intersection(bounds)
                if clamped.isNull || clamped.width < 1 || clamped.height < 1 {
                    continuation.resume(returning: nil); return
                }
                config.rect = clamped
                let s = max(0.5, min(scale, 4))
                config.snapshotWidth = NSNumber(value: Double(clamped.width) * s)
            }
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
            // Treat as CSS selector (or a ref_N from browser_read_page)
            return await scrollTo(direction.hasPrefix("ref_") ? .ref(direction) : .selector(direction))
        }
    }

    /// Scroll an element (by selector or ref) into the middle of the viewport.
    func scrollTo(_ target: ElementTarget) async -> String {
        let js = """
        (() => {
            const el = \(lookupJS(target));
            if (!el) return 'NOT_FOUND';
            el.scrollIntoView({block:'center', behavior:'instant'});
            const r = el.getBoundingClientRect();
            return 'SCROLLED:' + Math.round(r.left) + ',' + Math.round(r.top) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height);
        })();
        """
        return await eval(js)
    }

    // MARK: - Element targets (CSS selector or ref_N)

    /// How agent tools address an element: a CSS selector, or a `ref_N` id that
    /// browser_read_page / browser_find stamped onto the element as
    /// `data-ari-ref` (stable until the page is replaced).
    enum ElementTarget {
        case selector(String)
        case ref(String)

        var label: String {
            switch self {
            case .selector(let s): return s
            case .ref(let r): return r
            }
        }

        /// Build from tool parameters; `ref` wins when both are present.
        static func from(selector: String?, ref: String?) -> ElementTarget? {
            if let r = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty { return .ref(r) }
            if let s = selector?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s.range(of: #"^ref_\d+$"#, options: .regularExpression) != nil ? .ref(s) : .selector(s)
            }
            return nil
        }
    }

    /// JS expression that evaluates to the targeted element (or null).
    private func lookupJS(_ target: ElementTarget) -> String {
        switch target {
        case .selector(let s):
            return "document.querySelector(\(jsEscape(s)))"
        case .ref(let r):
            let clean = r.filter { $0.isLetter || $0.isNumber || $0 == "_" }
            return "document.querySelector('[data-ari-ref=\"\(clean)\"]')"
        }
    }

    // MARK: - Accessibility tree (browser_read_page / browser_find)

    /// Installs `window.__ariA11y` once per page: a DOM walker that emits a
    /// YAML-ish accessibility tree and stamps interactive elements with a
    /// `data-ari-ref="ref_N"` attribute so later click/type/hover calls can
    /// address them without a selector.
    nonisolated private static let a11yHelperJS: String = #"""
    (function() {
      if (window.__ariA11y) return;
      var INTER_ROLES = {button:1,link:1,checkbox:1,radio:1,tab:1,menuitem:1,menuitemcheckbox:1,menuitemradio:1,
                         option:1,switch:1,textbox:1,combobox:1,slider:1,spinbutton:1,searchbox:1,listbox:1,treeitem:1};
      var TAG_ROLE = {NAV:'navigation',MAIN:'main',HEADER:'banner',FOOTER:'contentinfo',ASIDE:'complementary',
                      FORM:'form',SECTION:'region',ARTICLE:'article',TABLE:'table',UL:'list',OL:'list',LI:'listitem',
                      IMG:'img',DIALOG:'dialog',FIELDSET:'group',TR:'row',TD:'cell',TH:'columnheader',P:'paragraph',
                      BLOCKQUOTE:'blockquote',CODE:'code',PRE:'pre',LABEL:'label',H1:'heading',H2:'heading',H3:'heading',
                      H4:'heading',H5:'heading',H6:'heading',VIDEO:'video',AUDIO:'audio',CANVAS:'canvas',svg:'img',
                      IFRAME:'iframe',DETAILS:'group',LEGEND:'label',CAPTION:'caption',HR:'separator'};
      var SKIP = {SCRIPT:1,STYLE:1,NOSCRIPT:1,TEMPLATE:1,HEAD:1,META:1,LINK:1,TITLE:1,BR:1};
      function q(s) { return JSON.stringify(String(s)); }
      function squash(t, max) {
        t = String(t || '').replace(/\s+/g, ' ').trim();
        if (t.length > max) t = t.slice(0, max - 1) + '…';
        return t;
      }
      function visible(el) {
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') return false;
        var cs = getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') return false;
        if (el.tagName !== 'OPTION' && el.getClientRects().length === 0) return false;
        return true;
      }
      function inputRole(el) {
        var t = (el.getAttribute('type') || 'text').toLowerCase();
        if (t === 'checkbox') return 'checkbox';
        if (t === 'radio') return 'radio';
        if (t === 'submit' || t === 'button' || t === 'reset' || t === 'image' || t === 'file' || t === 'color') return 'button';
        if (t === 'range') return 'slider';
        if (t === 'number') return 'spinbutton';
        if (t === 'search') return 'searchbox';
        if (t === 'hidden') return null;
        return 'textbox';
      }
      function role(el) {
        var r = el.getAttribute('role');
        if (r) return r.split(/\s+/)[0];
        var tag = el.tagName;
        if (tag === 'A') return el.hasAttribute('href') ? 'link' : null;
        if (tag === 'INPUT') return inputRole(el);
        if (tag === 'SELECT') return el.multiple ? 'listbox' : 'combobox';
        if (tag === 'TEXTAREA') return 'textbox';
        if (tag === 'BUTTON' || tag === 'SUMMARY') return 'button';
        if (tag === 'OPTION') return 'option';
        if (el.isContentEditable && el.getAttribute('contenteditable') != null) return 'textbox';
        return TAG_ROLE[tag] || null;
      }
      function interactive(el, r) {
        var tag = el.tagName;
        if (tag === 'OPTION') return false;
        if (tag === 'A') return el.hasAttribute('href');
        if (tag === 'INPUT') return (el.getAttribute('type') || '').toLowerCase() !== 'hidden';
        if (tag === 'BUTTON' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'SUMMARY') return true;
        if (r && INTER_ROLES[r]) return true;
        if (el.isContentEditable && el.getAttribute('contenteditable') != null) return true;
        if (el.hasAttribute('onclick')) return true;
        var ti = el.getAttribute('tabindex');
        if (ti != null && parseInt(ti, 10) >= 0) return true;
        return false;
      }
      function directText(el) {
        var s = '';
        for (var c = el.firstChild; c; c = c.nextSibling) if (c.nodeType === 3) s += c.nodeValue;
        return squash(s, 120);
      }
      function hasElementChildren(el) {
        for (var c = el.firstElementChild; c; c = c.nextElementSibling) if (!SKIP[c.tagName]) return true;
        return false;
      }
      function name(el, r, inter) {
        var v = el.getAttribute('aria-label');
        if (v) return squash(v, 100);
        var lb = el.getAttribute('aria-labelledby');
        if (lb) {
          var parts = [];
          lb.split(/\s+/).forEach(function(id) { var n = document.getElementById(id); if (n) parts.push(squash(n.innerText || n.textContent, 80)); });
          if (parts.length) return parts.join(' ');
        }
        var tag = el.tagName;
        if (tag === 'IMG' || tag === 'AREA') return squash(el.getAttribute('alt') || el.getAttribute('title') || '', 100);
        if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
          if (el.labels && el.labels.length) return squash(el.labels[0].innerText || el.labels[0].textContent, 80);
          var t = (el.getAttribute('type') || '').toLowerCase();
          if (tag === 'INPUT' && (t === 'submit' || t === 'button' || t === 'reset')) return squash(el.value, 80) || (t === 'submit' ? 'Submit' : '');
          return squash(el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || el.id || '', 80);
        }
        if (tag === 'IFRAME') return squash(el.getAttribute('title') || el.getAttribute('src') || '', 100);
        if (inter || !hasElementChildren(el)) return squash(el.innerText != null ? el.innerText : el.textContent, inter ? 80 : 160);
        return squash(el.getAttribute('title') || '', 80);
      }
      function attrs(el, r) {
        var out = [], tag = el.tagName;
        if (tag === 'A' && el.hasAttribute('href')) out.push('href=' + q(squash(el.getAttribute('href'), 120)));
        if (tag === 'INPUT') {
          var t = (el.getAttribute('type') || 'text').toLowerCase();
          if (t === 'checkbox' || t === 'radio') out.push('checked=' + !!el.checked);
          else if (t !== 'password' && t !== 'submit' && t !== 'button' && t !== 'reset' && el.value) out.push('value=' + q(squash(el.value, 60)));
          if (t !== 'text' && t !== 'submit' && t !== 'button') out.push('type=' + t);
        }
        if (tag === 'TEXTAREA' && el.value) out.push('value=' + q(squash(el.value, 60)));
        if (tag === 'SELECT') {
          var o = el.options[el.selectedIndex];
          if (o) out.push('value=' + q(o.value) + ' selected=' + q(squash(o.textContent, 40)));
          out.push('options=' + el.options.length);
        }
        if (r === 'heading') {
          var m = /^H(\d)$/.exec(tag);
          if (m) out.push('level=' + m[1]);
          else if (el.getAttribute('aria-level')) out.push('level=' + el.getAttribute('aria-level'));
        }
        if (el.disabled || el.getAttribute('aria-disabled') === 'true') out.push('disabled');
        var ex = el.getAttribute('aria-expanded'); if (ex != null) out.push('expanded=' + ex);
        var se = el.getAttribute('aria-selected'); if (se != null) out.push('selected=' + se);
        var ch = el.getAttribute('aria-checked'); if (ch != null && tag !== 'INPUT') out.push('checked=' + ch);
        if (el.required) out.push('required');
        if (document.activeElement === el) out.push('focused');
        return out;
      }
      function ref(el) {
        var r = el.getAttribute('data-ari-ref');
        if (!r) {
          window.__ariRefCounter = (window.__ariRefCounter || 0) + 1;
          r = 'ref_' + window.__ariRefCounter;
          el.setAttribute('data-ari-ref', r);
        }
        return r;
      }
      // Collect {el, role, inter, name, depth} entries for the whole page.
      function collect(mode) {
        var entries = [], LIMIT = 6000;
        function walk(el, depth) {
          if (entries.length >= LIMIT) return;
          if (SKIP[el.tagName] || !visible(el)) return;
          var r = role(el), inter = interactive(el, r), emit = false, nm = null;
          if (mode === 'interactive') {
            emit = inter;
          } else {
            emit = inter || !!r;
            if (!emit) {
              var dt = directText(el);
              if (dt) { emit = true; r = 'text'; nm = dt; }
            }
          }
          if (emit) {
            if (nm == null) nm = name(el, r, inter);
            entries.push({ el: el, role: r || el.tagName.toLowerCase(), inter: inter, name: nm, depth: depth });
          }
          // Don't descend into leaf controls; do descend into containers (even role=button divs).
          var tag = el.tagName;
          if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'IMG' || tag === 'svg' || tag === 'IFRAME') return;
          if (inter && (tag === 'A' || tag === 'BUTTON') && mode === 'interactive') return;
          var childDepth = emit ? depth + 1 : depth;
          for (var c = el.firstElementChild; c; c = c.nextElementSibling) walk(c, childDepth);
          if (el.shadowRoot) for (var s = el.shadowRoot.firstElementChild; s; s = s.nextElementSibling) walk(s, childDepth);
        }
        if (document.body) walk(document.body, 0);
        return entries;
      }
      function line(e, mode, forceRef) {
        var indent = mode === 'interactive' ? '' : new Array(e.depth + 1).join('  ');
        var s = indent + '- ' + e.role;
        if (e.name) s += ' ' + q(e.name);
        if (e.inter || forceRef) s += ' [' + ref(e.el) + ']';
        var a = attrs(e.el, e.role);
        if (a.length) s += ' ' + a.join(' ');
        return s;
      }
      window.__ariA11y = {
        readPage: function(mode, maxChars) {
          mode = mode === 'interactive' ? 'interactive' : 'all';
          maxChars = Math.max(500, maxChars || 50000);
          var entries = collect(mode), lines = [], used = 0, truncated = false, refs = 0;
          for (var i = 0; i < entries.length; i++) {
            var l = line(entries[i], mode, false);
            if (entries[i].inter) refs++;
            if (used + l.length + 1 > maxChars) { truncated = true; break; }
            lines.push(l); used += l.length + 1;
          }
          return JSON.stringify({ url: location.href, title: document.title || '', mode: mode,
                                  nodes: entries.length, shown: lines.length, refs: refs,
                                  truncated: truncated, tree: lines.join('\n') });
        },
        find: function(query, max) {
          var qq = String(query || '').toLowerCase(), out = [];
          if (!qq) return JSON.stringify({ query: query, matches: [] });
          var entries = collect('all');
          for (var i = 0; i < entries.length && out.length < (max || 20); i++) {
            var e = entries[i];
            var hay = (e.role + ' ' + (e.name || '') + ' ' + attrs(e.el, e.role).join(' ')).toLowerCase();
            if (hay.indexOf(qq) >= 0) {
              var r = ref(e.el);
              out.push({ ref: r, line: line(e, 'interactive', true).replace(/^- /, '') });
            }
          }
          return JSON.stringify({ query: query, total: entries.length, matches: out });
        }
      };
    })();
    """#

    /// YAML-style accessibility tree with `[ref_N]` tags on interactive elements.
    func readPage(filter: String, maxChars: Int) async -> String {
        let js = Self.a11yHelperJS + "\nwindow.__ariA11y.readPage(\(jsEscape(filter)), \(max(500, min(maxChars, 200_000))));"
        return await eval(js)
    }

    /// Case-insensitive search over the accessibility tree; returns JSON matches with refs.
    func findElements(query: String, limit: Int = 20) async -> String {
        let js = Self.a11yHelperJS + "\nwindow.__ariA11y.find(\(jsEscape(query)), \(max(1, min(limit, 50))));"
        return await eval(js)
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
        await selectOption(.selector(selector), value: value, label: label)
    }

    func selectOption(_ target: ElementTarget, value: String?, label: String?) async -> String {
        let safeVal = jsEscape(value ?? "")
        let safeLabel = jsEscape(label ?? "")
        let js = """
        (() => {
            const el = \(lookupJS(target));
            if (!el) return 'NOT_FOUND';
            if (el.tagName !== 'SELECT') return 'NOT_SELECT';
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
    func click(selector: String) async -> String { await click(.selector(selector)) }

    func click(_ target: ElementTarget) async -> String {
        let js = """
        (() => {
            const el = \(lookupJS(target));
            if (!el) return 'NOT_FOUND';
            el.scrollIntoView({block:'center'});
            const rect = el.getBoundingClientRect();
            const init = {
                bubbles: true, cancelable: true, view: window, composed: true,
                clientX: rect.left + rect.width/2,
                clientY: rect.top + rect.height/2
            };
            try { el.dispatchEvent(new PointerEvent('pointerdown', init)); } catch (_) {}
            el.dispatchEvent(new MouseEvent('mousedown', init));
            try { if (typeof el.focus === 'function') el.focus({preventScroll: true}); } catch (_) {}
            try { el.dispatchEvent(new PointerEvent('pointerup', init)); } catch (_) {}
            el.dispatchEvent(new MouseEvent('mouseup', init));
            const ev = new MouseEvent('click', init);
            el.dispatchEvent(ev);
            return 'CLICKED';
        })();
        """
        return await eval(js)
    }

    /// Move the pointer over an element: dispatches pointer/mouse over+enter+move
    /// so hover menus, tooltips, and :hover-driven JS react. Read-only-ish.
    func hover(_ target: ElementTarget) async -> String {
        let js = """
        (() => {
            const el = \(lookupJS(target));
            if (!el) return 'NOT_FOUND';
            el.scrollIntoView({block:'center'});
            const rect = el.getBoundingClientRect();
            const init = {
                bubbles: true, cancelable: true, view: window, composed: true,
                clientX: rect.left + rect.width/2,
                clientY: rect.top + rect.height/2
            };
            ['pointerover','pointerenter','pointermove'].forEach(t => { try { el.dispatchEvent(new PointerEvent(t, init)); } catch (_) {} });
            ['mouseover','mouseenter','mousemove'].forEach(t => el.dispatchEvent(new MouseEvent(t, init)));
            return 'HOVERED:' + Math.round(init.clientX) + ',' + Math.round(init.clientY);
        })();
        """
        return await eval(js)
    }

    /// Set a form control's value directly (input/textarea/select/checkbox/radio/
    /// contenteditable), firing input + change so frameworks pick it up.
    func formInput(_ target: ElementTarget, value: String) async -> String {
        let js = """
        (() => {
            const el = \(lookupJS(target));
            if (!el) return 'NOT_FOUND';
            const value = \(jsEscape(value));
            const tag = el.tagName;
            const t = (el.getAttribute('type') || 'text').toLowerCase();
            const fire = () => {
                el.dispatchEvent(new Event('input', {bubbles: true}));
                el.dispatchEvent(new Event('change', {bubbles: true}));
            };
            const setNative = (proto, v) => {
                const d = Object.getOwnPropertyDescriptor(proto, 'value');
                if (d && d.set) d.set.call(el, v); else el.value = v;
            };
            if (tag === 'INPUT' && (t === 'checkbox' || t === 'radio')) {
                const lv = value.trim().toLowerCase();
                const want = ['true','1','on','yes','checked'].includes(lv);
                if (el.checked !== want) el.click();   // native click toggles + fires input/change
                return 'SET:checked=' + el.checked;
            }
            if (tag === 'INPUT' && t === 'file') return 'UNSUPPORTED:file inputs cannot be set from script';
            if (tag === 'INPUT') { el.focus(); setNative(HTMLInputElement.prototype, value); fire(); return 'SET:value=' + JSON.stringify(el.value.slice(0, 80)); }
            if (tag === 'TEXTAREA') { el.focus(); setNative(HTMLTextAreaElement.prototype, value); fire(); return 'SET:value=' + JSON.stringify(el.value.slice(0, 80)); }
            if (tag === 'SELECT') {
                let wanted = [value];
                if (el.multiple) {
                    try { const p = JSON.parse(value); if (Array.isArray(p)) wanted = p.map(String); } catch (_) { wanted = value.split(',').map(s => s.trim()); }
                }
                let matched = 0;
                for (const opt of Array.from(el.options)) {
                    const txt = (opt.textContent || '').trim();
                    const hit = wanted.includes(opt.value) || wanted.includes(txt);
                    if (el.multiple) { opt.selected = hit; if (hit) matched++; }
                    else if (hit && !matched) { el.value = opt.value; matched++; }
                }
                if (!matched) return 'OPTION_NOT_FOUND:' + Array.from(el.options).slice(0, 20).map(o => o.value + '=' + (o.textContent || '').trim()).join(' | ');
                fire();
                return 'SET:value=' + JSON.stringify(el.multiple ? Array.from(el.selectedOptions).map(o => o.value) : el.value);
            }
            if (el.isContentEditable) {
                el.focus();
                const sel = window.getSelection();
                const range = document.createRange();
                range.selectNodeContents(el);
                sel.removeAllRanges(); sel.addRange(range);
                let ok = false;
                try { ok = document.execCommand('insertText', false, value); } catch (_) { ok = false; }
                if (!ok) { el.textContent = value; el.dispatchEvent(new InputEvent('input', {bubbles: true, data: value, inputType: 'insertText'})); }
                return 'SET:text=' + JSON.stringify((el.innerText || '').slice(0, 80));
            }
            return 'NOT_FORM_ELEMENT:' + tag.toLowerCase();
        })();
        """
        return await eval(js)
    }

    /// Press one or more keys / chords ("Enter", "cmd+a", "shift+Tab", "a b c")
    /// on the focused element. Synthetic KeyboardEvents don't trigger browser
    /// default actions, so the common ones are emulated when no listener
    /// called preventDefault: Enter submits/activates, Tab moves focus,
    /// Backspace deletes, printable keys insert text, cmd/ctrl+a selects all.
    func pressKeys(_ chords: [String]) async -> String {
        let listJSON = jsEscapeArray(chords)
        let js = #"""
        (() => {
            const KEYMAP = {enter:'Enter', return:'Enter', tab:'Tab', escape:'Escape', esc:'Escape', space:' ',
                            backspace:'Backspace', delete:'Delete', del:'Delete', up:'ArrowUp', down:'ArrowDown',
                            left:'ArrowLeft', right:'ArrowRight', arrowup:'ArrowUp', arrowdown:'ArrowDown',
                            arrowleft:'ArrowLeft', arrowright:'ArrowRight', home:'Home', end:'End',
                            pageup:'PageUp', pagedown:'PageDown', f1:'F1', f2:'F2', f3:'F3', f4:'F4', f5:'F5'};
            const FOCUSABLE = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[tabindex]:not([tabindex="-1"]),[contenteditable=true]';
            const results = [];
            const describe = (el) => el ? (el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + (el.getAttribute('data-ari-ref') ? ' [' + el.getAttribute('data-ari-ref') + ']' : '')) : 'none';
            const insertText = (el, text) => {
                const tag = el.tagName;
                if (tag === 'INPUT' || tag === 'TEXTAREA') {
                    const proto = tag === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                    const d = Object.getOwnPropertyDescriptor(proto, 'value');
                    let s = el.selectionStart, e = el.selectionEnd;
                    const v = el.value;
                    if (s == null || e == null) { s = e = v.length; }
                    const nv = v.slice(0, s) + text + v.slice(e);
                    if (d && d.set) d.set.call(el, nv); else el.value = nv;
                    try { el.setSelectionRange(s + text.length, s + text.length); } catch (_) {}
                    el.dispatchEvent(new InputEvent('input', {bubbles: true, data: text, inputType: 'insertText'}));
                    return true;
                }
                if (el.isContentEditable) { try { return document.execCommand('insertText', false, text); } catch (_) { return false; } }
                return false;
            };
            const deleteBack = (el) => {
                const tag = el.tagName;
                if (tag === 'INPUT' || tag === 'TEXTAREA') {
                    const proto = tag === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                    const d = Object.getOwnPropertyDescriptor(proto, 'value');
                    let s = el.selectionStart, e = el.selectionEnd;
                    const v = el.value;
                    if (s == null || e == null) { s = e = v.length; }
                    if (s === e && s > 0) s -= 1;
                    const nv = v.slice(0, s) + v.slice(e);
                    if (d && d.set) d.set.call(el, nv); else el.value = nv;
                    try { el.setSelectionRange(s, s); } catch (_) {}
                    el.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'deleteContentBackward'}));
                    return true;
                }
                if (el.isContentEditable) { try { return document.execCommand('delete'); } catch (_) { return false; } }
                return false;
            };
            const moveFocus = (el, backwards) => {
                const all = Array.from(document.querySelectorAll(FOCUSABLE)).filter(n => !n.disabled && n.getClientRects().length > 0);
                if (!all.length) return false;
                let i = all.indexOf(el);
                let next = backwards ? (i <= 0 ? all[all.length - 1] : all[i - 1]) : (i < 0 || i === all.length - 1 ? all[0] : all[i + 1]);
                next.focus();
                return document.activeElement === next;
            };
            const defaultAction = (el, key, mods) => {
                const tag = el.tagName;
                const editable = tag === 'INPUT' || tag === 'TEXTAREA' || el.isContentEditable;
                if ((mods.metaKey || mods.ctrlKey) && key.toLowerCase() === 'a') {
                    if (tag === 'INPUT' || tag === 'TEXTAREA') { el.select(); return 'select-all'; }
                    try { document.execCommand('selectAll'); } catch (_) {}
                    return 'select-all';
                }
                if (mods.metaKey || mods.ctrlKey || mods.altKey) return '';
                if (key === 'Enter') {
                    if (tag === 'TEXTAREA' || (el.isContentEditable && tag !== 'INPUT')) { insertText(el, '\n'); return 'newline'; }
                    if (tag === 'INPUT' && el.form) { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); return 'submit'; }
                    if (tag === 'BUTTON' || tag === 'A' || tag === 'SUMMARY' || el.getAttribute('role') === 'button') { el.click(); return 'activate'; }
                    return '';
                }
                if (key === 'Tab') return moveFocus(el, !!mods.shiftKey) ? 'focus-moved' : '';
                if (key === 'Backspace') return editable && deleteBack(el) ? 'deleted' : '';
                if (key === ' ') {
                    if (tag === 'BUTTON' || (tag === 'INPUT' && ['checkbox','radio','button','submit'].includes((el.type || '').toLowerCase()))) { el.click(); return 'activate'; }
                    return editable && insertText(el, ' ') ? 'inserted' : '';
                }
                if (key.length === 1) return editable && insertText(el, key) ? 'inserted' : '';
                return '';
            };
            const chords = \#(listJSON);
            let el = document.activeElement || document.body;
            for (const chord of chords) {
                const parts = String(chord).split('+');
                let key = parts.pop();
                const mods = {};
                for (let m of parts) {
                    m = m.toLowerCase();
                    if (m === 'cmd' || m === 'meta' || m === 'command' || m === 'super') mods.metaKey = true;
                    else if (m === 'ctrl' || m === 'control') mods.ctrlKey = true;
                    else if (m === 'shift') mods.shiftKey = true;
                    else if (m === 'alt' || m === 'option') mods.altKey = true;
                }
                let k = KEYMAP[key.toLowerCase()] || key;
                if (k.length === 1 && mods.shiftKey) k = k.toUpperCase();
                const code = k.length === 1 ? (/[a-z]/i.test(k) ? 'Key' + k.toUpperCase() : (/[0-9]/.test(k) ? 'Digit' + k : (k === ' ' ? 'Space' : ''))) : k;
                el = document.activeElement || document.body;
                const init = Object.assign({key: k, code: code, bubbles: true, cancelable: true, composed: true}, mods);
                let prevented = !el.dispatchEvent(new KeyboardEvent('keydown', init));
                if (!prevented && k.length === 1) prevented = !el.dispatchEvent(new KeyboardEvent('keypress', init));
                let did = '';
                if (!prevented) did = defaultAction(el, k, mods);
                el.dispatchEvent(new KeyboardEvent('keyup', init));
                results.push(chord + (prevented ? '(handled by page)' : (did ? '(' + did + ')' : '')));
            }
            return 'KEYS:' + results.join(' ') + ' | focus=' + describe(document.activeElement);
        })();
        """#
        return await eval(js)
    }

    /// Escape a Swift string array as a JS array literal.
    private func jsEscapeArray(_ items: [String]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: items, options: []),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "[]"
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
        await type(.selector(selector), text: text, submit: submit)
    }

    func type(_ target: ElementTarget, text: String, submit: Bool = false) async -> String {
        let safeText = jsEscape(text)
        let submitClause = submit
            ? "if (el.form) { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); }"
            : ""
        let js = """
        (() => {
            const el = \(lookupJS(target));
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
            // A page (the agent's own, or one it fetched) may not steer the browser to
            // some other service on this machine: `location = "http://127.0.0.1:11434/"`
            // would let the agent read it with browser_get_page_text.
            if Self.isLoopback(url), !LoopbackPorts.isTrusted(url) {
                if navigationAction.targetFrame?.isMainFrame != false { lastBlockedURL = url.absoluteString }
                decisionHandler(.cancel); return
            }
            if Self.isAllowed(url, openWebEnabled: openWebBrowsingEnabled) {
                // A public-looking name can point inside the network (`10.0.0.10.nip.io`, `localtest.me`, a tailnet host
                // behind a public CNAME). Every main-frame and iframe navigation and redirect under Open Web is resolved first,
                // with the same check web_fetch uses (round 9). The address the connection really uses is not pinned, so a name
                // that answers differently on the second lookup is a residual (DNS rebinding).
                if url.scheme?.lowercased() == "https", !Self.isLoopback(url), !Self.isTrustedCDN(url) {
                    let isMain = navigationAction.targetFrame?.isMainFrame != false
                    Task { @MainActor [weak self] in
                        // Not on the cooperative pool: a page with many iframes at slow-DNS names must not stall the app (round 10).
                        let refusal = await SandboxedBrowserManager.navigationRefusal(for: url)
                        if refusal != nil {
                            if isMain { self?.lastBlockedURL = url.absoluteString }
                            decisionHandler(.cancel)
                        } else {
                            decisionHandler(.allow)
                        }
                    }
                    return
                }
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
            navigationResponseSeq += 1
            recordNetwork(NetworkEntry(
                id: "d\(navigationResponseSeq)",
                type: navigationResponse.isForMainFrame ? "document" : "frame",
                method: "GET",
                url: response.url?.absoluteString ?? "",
                status: response.statusCode,
                contentType: response.mimeType ?? (response.value(forHTTPHeaderField: "Content-Type") ?? ""),
                size: response.expectedContentLength < 0 ? -1 : Int(response.expectedContentLength),
                durationMs: 0,
                error: nil,
                body: nil,
                bodyTruncated: false,
                timestamp: Date()
            ))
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
        if message.name.hasPrefix("ariNetwork") {
            guard let dict = message.body as? [String: Any],
                  let id = dict["id"] as? String,
                  let url = dict["url"] as? String else { return }
            let bodyText = dict["body"] as? String
            recordNetwork(NetworkEntry(
                id: id,
                type: dict["type"] as? String ?? "fetch",
                method: dict["method"] as? String ?? "GET",
                url: url,
                status: (dict["status"] as? NSNumber)?.intValue ?? 0,
                contentType: dict["contentType"] as? String ?? "",
                size: (dict["size"] as? NSNumber)?.intValue ?? -1,
                durationMs: (dict["ms"] as? NSNumber)?.intValue ?? 0,
                error: dict["error"] as? String,
                body: bodyText.map { String($0.prefix(Self.networkBodyCap)) },
                bodyTruncated: (dict["bodyTruncated"] as? Bool) ?? false,
                timestamp: Date()
            ))
            return
        }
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

/// URLSession delegate for the agent's `web_fetch` / `web_search`: a redirect
/// may not take a public request to a loopback, private or non-web target
/// (an open redirect on a public site would otherwise reach the LAN).
final class PublicWebRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, SandboxedBrowserManager.webFetchRefusal(for: url) == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Per-request delegate for `web_fetch`. Besides the redirect check it looks at
/// the address the connection actually reached: the name was resolved once to
/// vet it and again to connect, and a DNS answer that flips from a public
/// address to `127.0.0.1` / the LAN in between (rebinding) passes the first
/// check. The body of such a response is never handed to the model. (The GET
/// itself has been sent by then; the read-back, which is what leaks, is refused.)
final class PublicWebFetchMonitor: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var _privateAddress: String?

    /// A loopback, private or link-local address a transaction connected to.
    var privateAddress: String? {
        lock.lock(); defer { lock.unlock() }
        return _privateAddress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, SandboxedBrowserManager.webFetchRefusal(for: url) == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        for transaction in metrics.transactionMetrics {
            // Through a proxy the peer is the proxy, which says nothing about the target.
            if transaction.isProxyConnection { continue }
            guard let address = transaction.remoteAddress else { continue }
            if SandboxedBrowserManager.isPrivateOrLocalNetworkHost(address) {
                lock.lock(); _privateAddress = address; lock.unlock()
            }
        }
    }
}
