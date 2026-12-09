//
//  LocalHTTPServerTests.swift
//  AriTests
//
//  The loopback-only static file server behind the Code Session browser:
//  GET/HEAD, index.html + directory listings, byte ranges for media seeking,
//  path confinement (.., encoded .., symlinks), method / request validation
//  and MIME types. A private server instance binds an ephemeral 127.0.0.1
//  port per test and is stopped in tearDown. Also exercises the web_fetch
//  tool's HTML → Markdown / text conversion against that server, so no test
//  touches the internet.
//

import XCTest
import Network
@testable import Ari

@MainActor
final class LocalHTTPServerTests: XCTestCase {

    private var server: LocalHTTPServer!
    private var root: URL!
    private var site: URL!
    private var port: UInt16 = 0
    private let session = URLSession(configuration: .ephemeral)

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalHTTPServerTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        site = root.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        server = LocalHTTPServer()
        let bound = await server.startAndWaitForReady(port: 0, servingRoot: site, timeoutSeconds: 10)
        port = try XCTUnwrap(bound, "listener never became ready: \(server.lastError ?? "no error")")
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func put(_ rel: String, _ data: Data) throws {
        let url = site.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func request(_ path: String, method: String = "GET", headers: [String: String] = [:]) async throws -> (Int, [String: String], Data) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        var h: [String: String] = [:]
        for (k, v) in http.allHeaderFields { h[String(describing: k).lowercased()] = String(describing: v) }
        return (http.statusCode, h, data)
    }

    /// Collects a raw TCP response; resumes its continuation exactly once.
    private final class RawReader: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var continuation: CheckedContinuation<String, Error>?
        init(_ c: CheckedContinuation<String, Error>) { continuation = c }
        func append(_ d: Data) { lock.lock(); buffer.append(d); lock.unlock() }
        func finish(_ error: Error? = nil) {
            lock.lock()
            let c = continuation
            continuation = nil
            let text = String(decoding: buffer, as: UTF8.self)
            lock.unlock()
            if let error { c?.resume(throwing: error) } else { c?.resume(returning: text) }
        }
    }

    /// Send raw bytes on a fresh TCP connection and return everything the server writes back.
    private func raw(_ bytes: Data) async throws -> String {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { conn.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            let reader = RawReader(cont)
            @Sendable func readMore() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data { reader.append(data) }
                    if isComplete || error != nil { reader.finish() } else { readMore() }
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: conn.send(content: bytes, completion: .contentProcessed { _ in readMore() })
                case .failed(let e): reader.finish(e)
                default: break
                }
            }
            conn.start(queue: .global())
        }
    }

    // MARK: - Lifecycle

    func testLifecycleState() async throws {
        XCTAssertTrue(server.isRunning)
        XCTAssertEqual(server.boundPort, port)
        XCTAssertEqual(server.rootDirectory, site.standardizedFileURL)
        try server.start(port: 0, servingRoot: root)               // no-op while running
        XCTAssertEqual(server.rootDirectory, site.standardizedFileURL)
        let again = await server.startAndWaitForReady(servingRoot: root)
        XCTAssertEqual(again, port, "already running: returns the bound port")
        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertEqual(server.boundPort, 0)
    }

    // MARK: - Files, indexes, listings

    func testServesFilesWithHeadersAndStripsQueryStrings() async throws {
        try put("hello.txt", Data("hello world".utf8))
        let (status, headers, body) = try await request("/hello.txt?cache=1#frag")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "hello world")
        XCTAssertEqual(headers["content-type"], "text/plain; charset=utf-8")
        XCTAssertEqual(headers["accept-ranges"], "bytes")
        XCTAssertEqual(headers["cache-control"], "no-store")
        XCTAssertEqual(headers["server"], "Ari-Local/1.0")

        let (headStatus, headHeaders, headBody) = try await request("/hello.txt", method: "HEAD")
        XCTAssertEqual(headStatus, 200)
        XCTAssertEqual(headHeaders["content-length"], "11")
        XCTAssertTrue(headBody.isEmpty)

        try put("dir with space/a b.txt", Data("spaced".utf8))
        let (s2, _, b2) = try await request("/dir%20with%20space/a%20b.txt")
        XCTAssertEqual(s2, 200)
        XCTAssertEqual(String(decoding: b2, as: UTF8.self), "spaced")
    }

    func testDirectoriesServeIndexOrAListing() async throws {
        try put("app/index.html", Data("<h1>App</h1>".utf8))
        try put("docs/b.md", Data("b".utf8))
        try put("docs/a.md", Data("a".utf8))
        try put("docs/sub/c.md", Data("c".utf8))
        try put("docs/.secret", Data("s".utf8))

        let (s1, h1, b1) = try await request("/app/")
        XCTAssertEqual(s1, 200)
        XCTAssertEqual(h1["content-type"], "text/html; charset=utf-8")
        XCTAssertEqual(String(decoding: b1, as: UTF8.self), "<h1>App</h1>")

        let (s2, _, b2) = try await request("/docs")
        XCTAssertEqual(s2, 200)
        let html = String(decoding: b2, as: UTF8.self)
        XCTAssertTrue(html.contains("<h1>Index of /docs</h1>"))
        let a = try XCTUnwrap(html.range(of: "<li><a href=\"a.md\">a.md</a></li>"))
        let b = try XCTUnwrap(html.range(of: "<li><a href=\"b.md\">b.md</a></li>"))
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "sorted by name")
        XCTAssertTrue(html.contains("<a href=\"sub/\">sub/</a>"))
        XCTAssertFalse(html.contains(".secret"), "hidden files are not listed")

        let (s3, _, b3) = try await request("/")
        XCTAssertEqual(s3, 200)
        XCTAssertTrue(String(decoding: b3, as: UTF8.self).contains("<h1>Index of /</h1>"))

        let (s4, _, b4) = try await request("/missing.html")
        XCTAssertEqual(s4, 404)
        XCTAssertEqual(String(decoding: b4, as: UTF8.self), "Not Found")
    }

    // MARK: - Ranges

    func testByteRanges() async throws {
        try put("clip.mp4", Data("0123456789".utf8))
        func range(_ value: String) async throws -> (Int, String?, String) {
            let (s, h, b) = try await request("/clip.mp4", headers: ["Range": value])
            return (s, h["content-range"], String(decoding: b, as: UTF8.self))
        }
        var r = try await range("bytes=2-5")
        XCTAssertEqual(r.0, 206); XCTAssertEqual(r.1, "bytes 2-5/10"); XCTAssertEqual(r.2, "2345")
        r = try await range("bytes=7-")
        XCTAssertEqual(r.0, 206); XCTAssertEqual(r.1, "bytes 7-9/10"); XCTAssertEqual(r.2, "789")
        r = try await range("bytes=-3")
        XCTAssertEqual(r.0, 206); XCTAssertEqual(r.1, "bytes 7-9/10"); XCTAssertEqual(r.2, "789")
        r = try await range("bytes=8-100")
        XCTAssertEqual(r.0, 206); XCTAssertEqual(r.1, "bytes 8-9/10"); XCTAssertEqual(r.2, "89")
        r = try await range("bytes=0-1,4-5")
        XCTAssertEqual(r.0, 206); XCTAssertEqual(r.2, "01", "only the first range is honoured")

        for bad in ["bytes=20-30", "bytes=5-2", "items=0-1", "bytes=abc", "bytes=x-2", "bytes=1-y", "bytes=z-", "bytes=-0", "bytes=-"] {
            let (s, cr, _) = try await range(bad)
            XCTAssertEqual(s, 416, bad)
            XCTAssertEqual(cr, "bytes */10", bad)
        }

        let (hs, hh, hb) = try await request("/clip.mp4", method: "HEAD", headers: ["Range": "bytes=0-4"])
        XCTAssertEqual(hs, 206)
        XCTAssertEqual(hh["content-length"], "5")
        XCTAssertTrue(hb.isEmpty)
    }

    // MARK: - Confinement and validation

    func testPathTraversalIsRejected() async throws {
        try "outside".write(to: root.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try put("ok.txt", Data("ok".utf8))
        let (s1, _, _) = try await request("/x/%2E%2E/%2E%2E/secret.txt")
        XCTAssertEqual(s1, 400)
        let (s2, _, _) = try await request("/./ok.txt".replacingOccurrences(of: "/./", with: "/%2E/"))
        XCTAssertEqual(s2, 400)

        let rawTraversal = try await raw(Data("GET /../secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
        XCTAssertTrue(rawTraversal.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), rawTraversal)
    }

    func testSymlinksCannotEscapeTheServedRoot() async throws {
        try "top secret".write(to: root.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("leak.txt"),
                                                   withDestinationURL: root.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("up"), withDestinationURL: root)
        let (s1, _, b1) = try await request("/leak.txt")
        XCTAssertEqual(s1, 403)
        XCTAssertFalse(String(decoding: b1, as: UTF8.self).contains("top secret"))
        let (s2, _, _) = try await request("/up/secret.txt")
        XCTAssertEqual(s2, 403)

        // A symlink that stays inside the root is fine.
        try put("real/inner.txt", Data("inner".utf8))
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("alias"), withDestinationURL: site.appendingPathComponent("real"))
        let (s3, _, b3) = try await request("/alias/inner.txt")
        XCTAssertEqual(s3, 200)
        XCTAssertEqual(String(decoding: b3, as: UTF8.self), "inner")
    }

    func testSiblingDirectorySharingThePrefixIsNotServed() async throws {
        let sibling = root.appendingPathComponent("site-evil", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try "evil".write(to: sibling.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("evil"), withDestinationURL: sibling)
        let (s, _, _) = try await request("/evil/x.txt")
        XCTAssertEqual(s, 403, "/site-evil must not pass a /site prefix check")
    }

    func testHostHeaderMustBeLoopback() async throws {
        // DNS rebinding: a page on another origin re-pointed at 127.0.0.1 still
        // sends its own name in Host, and must get nothing.
        try put("a.txt", Data("a".utf8))
        let rebound = try await raw(Data("GET /a.txt HTTP/1.1\r\nHost: attacker.example:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(rebound.hasPrefix("HTTP/1.1 421 "), rebound)
        XCTAssertFalse(rebound.contains("\r\n\r\na"))
        let none = try await raw(Data("GET /a.txt HTTP/1.1\r\n\r\n".utf8))
        XCTAssertTrue(none.hasPrefix("HTTP/1.1 421 "), none)
        let ok = try await raw(Data("GET /a.txt HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\n".utf8))
        XCTAssertTrue(ok.hasPrefix("HTTP/1.1 200 "), ok)

        for good in ["127.0.0.1", "127.0.0.1:8080", "localhost", "LOCALHOST:3000", "[::1]", "[::1]:9"] {
            XCTAssertTrue(LocalHTTPServer.isLoopbackHostHeader(good), good)
        }
        for bad in [nil, "", "127.0.0.1.evil.com", "evil.com", "localhost.evil.com:80", "127.0.0.1:", "127.0.0.1:80x",
                    "10.0.0.1", "[::1", "[::1]x", "0.0.0.0"] as [String?] {
            XCTAssertFalse(LocalHTTPServer.isLoopbackHostHeader(bad), bad ?? "nil")
        }
    }

    func testRepositoryInternalsAndCredentialFilesAreNeverServed() async throws {
        try put(".git/config", Data("[remote]".utf8))
        try put(".env", Data("KEY=1".utf8))
        try put(".env.local", Data("KEY=2".utf8))
        try put("deploy/server.pem", Data("pem".utf8))
        try put("ok.txt", Data("ok".utf8))
        try put(".well-known/security.txt", Data("Contact".utf8))
        for path in ["/.git/config", "/.env", "/.env.local", "/deploy/server.pem", "/%2Egit/config", "/.GIT/config"] {
            let (status, _, body) = try await request(path)
            XCTAssertEqual(status, 403, path)
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("KEY="), path)
        }
        let (okStatus, _, _) = try await request("/ok.txt")
        XCTAssertEqual(okStatus, 200)
        let (wk, _, _) = try await request("/.well-known/security.txt")
        XCTAssertEqual(wk, 200)
    }

    /// A protected NAME in the request is not the only way to reach a protected file:
    /// a symlink inside the root that points at `.git`, and a NUL that ends the
    /// name early for the C file APIs (`secret.pem%00.txt` passes a `.pem` suffix test).
    func testProtectedFilesAreNotReachableThroughASymlinkOrANulByte() async throws {
        try put(".git/config", Data("[remote]".utf8))
        try put("deploy/server.pem", Data("pem-bytes".utf8))
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("repo"), withDestinationURL: site.appendingPathComponent(".git"))
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("cert.txt"), withDestinationURL: site.appendingPathComponent("deploy/server.pem"))
        for path in ["/repo/config", "/cert.txt", "/deploy/server.pem%00.txt", "/deploy/%00/../server.pem"] {
            let (status, _, body) = try await request(path)
            XCTAssertNotEqual(status, 200, path)
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("pem-bytes"), path)
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("[remote]"), path)
        }
        XCTAssertTrue(LocalHTTPServer.isProtectedSegment("a\u{0}.txt"))
        for name in ["app.key", "store.jks", "AuthKey.p8", ".gnupg", "credentials.json"] {
            XCTAssertTrue(LocalHTTPServer.isProtectedSegment(name), name)
        }
        XCTAssertFalse(LocalHTTPServer.isProtectedSegment("index.html"))
    }

    func testMethodAndRequestLineValidation() async throws {
        let (s, h, b) = try await request("/", method: "POST")
        XCTAssertEqual(s, 405)
        XCTAssertEqual(h["allow"], "GET, HEAD")
        XCTAssertEqual(String(decoding: b, as: UTF8.self), "Method Not Allowed")

        let malformed = try await raw(Data("NONSENSE\r\n\r\n".utf8))
        XCTAssertTrue(malformed.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), malformed)
        XCTAssertTrue(malformed.hasSuffix("\r\n\r\nBad Request"))

        let binary = try await raw(Data([0xFF, 0xFE, 0xFD, 0x0D, 0x0A]))
        XCTAssertTrue(binary.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), binary)
    }

    // MARK: - MIME types

    func testMimeTypes() async throws {
        let table: [(String, String)] = [
            ("a.html", "text/html; charset=utf-8"), ("a.css", "text/css; charset=utf-8"),
            ("a.mjs", "application/javascript; charset=utf-8"), ("a.ts", "application/typescript; charset=utf-8"),
            ("a.map", "application/json; charset=utf-8"), ("a.jsonld", "application/ld+json; charset=utf-8"),
            ("a.webmanifest", "application/manifest+json; charset=utf-8"), ("a.md", "text/plain; charset=utf-8"),
            ("a.xml", "application/xml; charset=utf-8"), ("a.csv", "text/csv; charset=utf-8"),
            ("a.tsv", "text/tab-separated-values; charset=utf-8"), ("a.yml", "application/yaml; charset=utf-8"),
            ("a.toml", "application/toml; charset=utf-8"), ("a.ics", "text/calendar; charset=utf-8"),
            ("a.vtt", "text/vtt; charset=utf-8"), ("a.srt", "application/x-subrip"),
            ("a.svg", "image/svg+xml"), ("a.png", "image/apng"), ("a.jpg", "image/jpeg"), ("a.gif", "image/gif"),
            ("a.webp", "image/webp"), ("a.avif", "image/avif"), ("a.heic", "image/heic"), ("a.ico", "image/x-icon"),
            ("a.wasm", "application/wasm"), ("a.pdf", "application/pdf"), ("a.zip", "application/zip"),
            ("a.woff2", "font/woff2"), ("a.ttf", "font/ttf"), ("a.mov", "video/quicktime"), ("a.webm", "video/webm"),
            ("a.m3u8", "application/vnd.apple.mpegurl"), ("a.mp3", "audio/mpeg"), ("a.m4a", "audio/mp4"),
            ("a.wav", "audio/wav"), ("a.flac", "audio/flac"), ("a.bin", "application/octet-stream"),
            ("A.JSON", "application/json; charset=utf-8"),
        ]
        for (name, _) in table { try put(name, Data("x".utf8)) }
        for (name, mime) in table {
            let (s, h, _) = try await request("/\(name)", method: "HEAD")
            XCTAssertEqual(s, 200, name)
            XCTAssertEqual(h["content-type"], mime, name)
        }
    }
}

// MARK: - web_fetch over loopback

final class CodeSessionWebFetchTests: CodeSessionManagerTestCase {

    private var server: LocalHTTPServer!
    private var site: URL!
    private var base = ""

    override func setUp() async throws {
        try await super.setUp()
        site = root.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        server = LocalHTTPServer()
        let port = await server.startAndWaitForReady(port: 0, servingRoot: site, timeoutSeconds: 10)
        base = "http://127.0.0.1:\(try XCTUnwrap(port))"
        CodeSessionManager.testAllowsLoopbackFetch = true
    }

    override func tearDown() async throws {
        CodeSessionManager.testAllowsLoopbackFetch = false
        server.stop()
        try await super.tearDown()
    }

    private let page = """
    <html><head><title>T</title><style>body{color:red}</style><script>alert(1)</script></head>
    <body><header>Site header</header><nav>Menu</nav>
    <h1>Main Title</h1><h2 class="x">Sub</h2><h3>Third</h3>
    <img src="logo.png" alt="logo"><blockquote>Quote</blockquote>
    <p>Some <strong>bold</strong> and <em>italic</em> and <b>b</b> <i>i</i> text with <a href="https://example.com/a">a link</a>.</p>
    <ul><li>One</li><li>Two</li></ul>
    <pre>let x = 1</pre><p>Use <code>git status</code>.</p>
    <div>Fish &amp; chips &lt;3 &quot;quoted&quot; it&#x27;s&nbsp;here&apos;s</div>line<br>break<br/>again<br />done
    <aside>Ads</aside><footer>Footer</footer><noscript>JS off</noscript>
    </body></html>
    """

    func testWebFetchConvertsHTMLToMarkdown() async throws {
        try page.write(to: site.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        let md = try await run("web_fetch", ["url": "\(base)/page.html"])
        XCTAssertTrue(md.contains("# Main Title"), md)
        XCTAssertTrue(md.contains("## Sub"))
        XCTAssertTrue(md.contains("### Third"))
        XCTAssertTrue(md.contains("Some **bold** and *italic* and **b** *i* text with [a link](https://example.com/a)."),
                      "<b>/<i> must not match <body>, <br>, <blockquote> or <img>: \(md)")
        XCTAssertTrue(md.contains("Quote"))
        XCTAssertFalse(md.hasPrefix("**"))
        XCTAssertTrue(md.contains("- One"))
        XCTAssertTrue(md.contains("- Two"))
        XCTAssertTrue(md.contains("```\nlet x = 1\n```"))
        XCTAssertTrue(md.contains("Use `git status`."))
        XCTAssertTrue(md.contains("Fish & chips <3 \"quoted\" it's here's"))
        XCTAssertTrue(md.contains("line\nbreak\nagain\ndone"))
        for gone in ["alert(1)", "color:red", "Site header", "Menu", "Ads", "Footer", "JS off", "<p>", "<div"] {
            XCTAssertFalse(md.contains(gone), gone)
        }
        XCTAssertFalse(md.contains("\n\n\n"))
    }

    func testWebFetchTextFormatStripsTagsAndDecodesEntities() async throws {
        try page.write(to: site.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        try "<p>caf&#233; &#169; 2026</p>".write(to: site.appendingPathComponent("num.html"), atomically: true, encoding: .utf8)
        let text = try await run("web_fetch", ["url": "\(base)/page.html", "format": "text"])
        XCTAssertTrue(text.contains("Main Title"))
        XCTAssertTrue(text.contains("Some bold and italic and b i text with a link."))
        XCTAssertFalse(text.contains("alert(1)"))
        XCTAssertFalse(text.contains("<p") || text.contains("</"), "no tags survive: \(text)")
        XCTAssertFalse(text.contains("\n\n\n"))
        let num = try await run("web_fetch", ["url": "\(base)/num.html", "format": "text"])
        XCTAssertEqual(num, "café © 2026")
    }

    func testWebFetchTruncatesHugePagesAndReportsHTTPErrors() async throws {
        try String(repeating: "word ", count: 5_000).write(to: site.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)
        let big = try await run("web_fetch", ["url": "\(base)/big.txt"])
        XCTAssertTrue(big.hasSuffix("[Content truncated at 12000 characters. Use web_search to find more specific pages.]"))
        XCTAssertEqual(big.count, 12_000 + "\n\n[Content truncated at 12000 characters. Use web_search to find more specific pages.]".count)

        let missing = await runError("web_fetch", ["url": "\(base)/nope.html"])
        XCTAssertEqual(missing?.localizedDescription, "Web error: HTTP 404")
    }

    func testWebFetchRefusesLoopbackAndLANWhenNotUnderTestSeam() async throws {
        CodeSessionManager.testAllowsLoopbackFetch = false
        for url in ["http://127.0.0.1:9/x", "http://localhost/x", "http://192.168.1.1/", "http://2130706433/",
                    "http://0x7f000001/", "http://[::ffff:10.0.0.1]/", "http://169.254.169.254/latest/meta-data/",
                    "file:///etc/passwd", "ftp://example.com/x"] {
            let error = await runError("web_fetch", ["url": url])
            XCTAssertNotNil(error, url)
        }
    }
}
