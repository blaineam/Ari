//
//  LocalHTTPServer.swift
//  Ari
//
//  Tiny, loopback-only HTTP/1.1 file server backed by Network.framework.
//  Serves files from a single root directory. Binds to 127.0.0.1 + a chosen
//  port so the in-app sandboxed browser can render workspace artifacts
//  (static sites, generated reports, etc.) without granting actual internet
//  access.
//
//  Deliberately minimal — no chunked encoding, no compression, no range
//  requests. If the workspace needs those, the user can run a real server
//  via run_command and point the browser at it (still loopback-only).
//

import Foundation
import Network

// Cross-platform: Network framework's NWListener is iOS 12+ / macOS 10.14+.
// Loopback-only bind works identically on both. iOS code session embeds the
// same server + sandboxed browser as the macOS UI.
@MainActor
final class LocalHTTPServer: ObservableObject {

    /// Process-wide shared instance. Lets the agentic browser tools auto-start
    /// the server without needing a view-owned handle, and lets both the
    /// macOS code-session UI and the iOS one observe the same state.
    static let shared = LocalHTTPServer()

    /// Whether the listener is currently accepting connections.
    @Published private(set) var isRunning: Bool = false

    /// The port the listener actually bound to. Useful when caller passed 0.
    @Published private(set) var boundPort: UInt16 = 0

    /// Root directory served. Read-only — clients never mutate the filesystem
    /// through this server. Path validation rejects `..` segments before
    /// touching disk.
    @Published private(set) var rootDirectory: URL?

    /// Most recent server error (e.g. port already in use). Cleared on next start.
    @Published var lastError: String?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ari.local-http-server", qos: .utility)

    // MARK: - Lifecycle

    /// Start the listener and wait for it to reach `.ready` (NWListener's
    /// state transition is asynchronous). Returns the bound port, or nil
    /// if the listener didn't become ready within `timeoutSeconds`.
    /// Use this from agentic tool paths so the very first browser_open
    /// after auto-start actually finds a live server.
    func startAndWaitForReady(
        port: UInt16 = 0,
        servingRoot root: URL,
        timeoutSeconds: Double = 2.0
    ) async -> UInt16? {
        if isRunning { return boundPort }
        do {
            try start(port: port, servingRoot: root)
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if isRunning { return boundPort }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isRunning ? boundPort : nil
    }

    /// Bind a loopback listener on `port`. Pass 0 to let the OS pick a free port.
    /// Throws on bind failure. Calling start() while running is a no-op.
    func start(port: UInt16 = 0, servingRoot root: URL) throws {
        guard !isRunning else { return }
        rootDirectory = root.standardizedFileURL
        lastError = nil

        let params = NWParameters.tcp
        // Force loopback only — Apple's `NWParameters` exposes
        // `acceptLocalOnly` through the IP-level options.
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        params.requiredInterfaceType = .loopback
        params.prohibitedInterfaceTypes = [.cellular, .wifi, .wiredEthernet, .other]
        // Disable IPv6 too — keeps the surface tiny. Browser will resolve
        // 127.0.0.1 directly.
        params.includePeerToPeer = false

        let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
        let listener = try NWListener(using: params, on: endpointPort)
        self.listener = listener

        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            Task { @MainActor in
                switch state {
                case .ready:
                    self.isRunning = true
                    if let p = listener.port?.rawValue {
                        self.boundPort = p
                        LoopbackPorts.setServed(Int(p))
                    }
                case .failed(let error):
                    self.isRunning = false
                    LoopbackPorts.setServed(0)
                    self.lastError = error.localizedDescription
                    listener.cancel()
                case .cancelled:
                    self.isRunning = false
                    LoopbackPorts.setServed(0)
                default:
                    break
                }
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            guard let self = self else { conn.cancel(); return }
            self.handleConnection(conn)
        }

        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        boundPort = 0
        LoopbackPorts.setServed(0)
    }

    deinit {
        listener?.cancel()
    }

    // MARK: - Connection handling

    /// A browser opens a handful of connections at a time; a peer that holds hundreds open
    /// without finishing a request (or never sends one) must not starve the rest.
    nonisolated static let maxConnections = 64
    /// A request that has not arrived by then is dropped.
    nonisolated static let requestDeadline: TimeInterval = 15
    private let connectionLock = NSLock()
    private nonisolated(unsafe) var openConnections = 0

    private nonisolated func takeSlot() -> Bool {
        connectionLock.lock(); defer { connectionLock.unlock() }
        guard openConnections < Self.maxConnections else { return false }
        openConnections += 1
        return true
    }

    private nonisolated func releaseSlot() {
        connectionLock.lock(); defer { connectionLock.unlock() }
        openConnections = max(0, openConnections - 1)
    }

    private nonisolated func handleConnection(_ conn: NWConnection) {
        guard takeSlot() else { conn.cancel(); return }
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.releaseSlot()
            default: break
            }
        }
        conn.start(queue: queue)
        // One request per connection (`Connection: close`): whatever has not been answered
        // when the deadline passes is a stalled peer.
        queue.asyncAfter(deadline: .now() + Self.requestDeadline) { [weak conn] in
            conn?.cancel()
        }
        receive(on: conn)
    }

    private nonisolated func receive(on conn: NWConnection) {
        // Read the request bytes — small request lines and headers are fine to
        // buffer; this server doesn't accept request bodies.
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if let error = error {
                Task { @MainActor in self.lastError = error.localizedDescription }
                conn.cancel()
                return
            }
            guard let data = data, !data.isEmpty else {
                if isComplete { conn.cancel() }
                return
            }
            self.respond(to: data, on: conn)
        }
    }

    private nonisolated func respond(to data: Data, on conn: NWConnection) {
        guard let request = String(data: data, encoding: .utf8) else {
            send(status: 400, contentType: "text/plain", body: Data("Bad Request".utf8), on: conn)
            return
        }
        // Parse request line: "GET /path HTTP/1.1\r\n..."
        let lines = request.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let parts = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            send(status: 400, contentType: "text/plain", body: Data("Bad Request".utf8), on: conn)
            return
        }
        let method = parts[0]
        let rawPath = parts[1]

        // Only GET + HEAD; everything else is 405.
        guard method == "GET" || method == "HEAD" else {
            send(status: 405, contentType: "text/plain", body: Data("Method Not Allowed".utf8), on: conn,
                 extraHeaders: ["Allow": "GET, HEAD"])
            return
        }

        // Pull out the Range and Host headers. Case-insensitive lookup per
        // RFC 7230.
        var rangeHeader: String?
        var hostHeader: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colonIdx = line.firstIndex(of: ":") {
                let name = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                if name == "range", rangeHeader == nil { rangeHeader = value }
                if name == "host", hostHeader == nil { hostHeader = value }
            }
        }

        // DNS-rebinding guard. A web page on attacker.example can re-point its
        // name at 127.0.0.1 and then read this server same-origin; the request
        // still carries the attacker's name in Host. Only the loopback names
        // the in-app browser actually uses are served.
        guard Self.isLoopbackHostHeader(hostHeader) else {
            send(status: 421, contentType: "text/plain", body: Data("Misdirected Request".utf8), on: conn)
            return
        }

        // Strip query string / fragment.
        let path = String(rawPath.split(separator: "?").first ?? Substring(rawPath))
            .split(separator: "#").first.map(String.init) ?? ""

        Task { @MainActor in
            self.serve(path: path, headOnly: method == "HEAD", rangeHeader: rangeHeader, conn: conn)
        }
    }

    /// Whether a `Host` header names this machine's loopback address.
    nonisolated static func isLoopbackHostHeader(_ value: String?) -> Bool {
        guard var host = value?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            let rest = host[host.index(after: close)...]
            guard rest.isEmpty || (rest.hasPrefix(":") && rest.dropFirst().allSatisfy(\.isNumber)) else { return false }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if let colon = host.firstIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            host = String(host[..<colon])
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// Workspace files a page served from here must never be able to read:
    /// repository internals and credential files sit beside the site's own
    /// files, and a hidden-file listing is skipped but a direct request is not.
    nonisolated static func isProtectedSegment(_ segment: String) -> Bool {
        let s = segment.lowercased()
        // A NUL ends the name for the C file APIs: `secret.pem%00.txt` would pass the
        // suffix test below and open `secret.pem`.
        if s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) { return true }
        return s == ".git" || s == ".ssh" || s == ".aws" || s == ".npmrc" || s == ".netrc"
            || s == ".pypirc" || s == ".docker" || s == ".gnupg" || s == ".kube" || s == ".git-credentials"
            || s.hasPrefix(".env")
            || s.hasSuffix(".pem") || s.hasSuffix(".p12") || s.hasSuffix(".pfx") || s.hasSuffix(".key")
            || s.hasSuffix(".jks") || s.hasSuffix(".keystore") || s.hasSuffix(".p8") || s.hasSuffix(".mobileprovision")
            || s == "id_rsa" || s == "id_ed25519" || s == "id_ecdsa" || s == "credentials.json" || s == "secrets.json"
    }

    /// Whole-path protection for a root-relative path (`/.config/gh/hosts.yml`).
    nonisolated static func isProtectedPath(_ rel: String) -> Bool {
        let p = rel.hasPrefix("/") ? rel : "/" + rel
        if ToolSafetyVerifier.isSensitiveCredentialPath(p) || ToolSafetyVerifier.isSensitiveCredentialPath(p + "/") { return true }
        let parts = p.split(separator: "/").map(String.init)
        if parts.contains(where: { isProtectedSegment($0) }) { return true }
        // Hidden folders (`.config`, `.cache`, `.vscode`): never part of a site, often holding settings and tokens.
        return parts.dropLast().contains { $0.hasPrefix(".") && $0 != ".well-known" }
    }

    @MainActor
    private func serve(path: String, headOnly: Bool, rangeHeader: String?, conn: NWConnection) {
        guard let root = rootDirectory else {
            send(status: 503, contentType: "text/plain", body: Data("Server not configured".utf8), on: conn)
            return
        }

        // Resolve & validate. URL.appendingPathComponent doesn't normalize, so
        // we standardize then verify the result is still inside the root.
        let decoded = (path.removingPercentEncoding ?? path)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var candidate = root
        for segment in decoded.split(separator: "/") {
            if segment == "." || segment == ".." {
                send(status: 400, contentType: "text/plain", body: Data("Bad path".utf8), on: conn); return
            }
            if Self.isProtectedSegment(String(segment)) {
                send(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), on: conn); return
            }
            candidate.appendPathComponent(String(segment))
        }
        let standardized = candidate.standardizedFileURL
        // Confine on the REAL path: a symlink inside the root (or a sibling
        // like /site-evil sharing the /site prefix) must not be served.
        let realRoot = root.resolvingSymlinksInPath().path
        let realPath = standardized.resolvingSymlinksInPath().path
        guard realPath == realRoot || realPath.hasPrefix(realRoot + "/") else {
            send(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), on: conn)
            return
        }
        // The same protected names, on the path as it really resolves: a symlink
        // `site/data -> .git` or `x.txt -> ../.ssh/id_rsa` inside the root is
        // not a protected NAME in the request.
        if realPath.count > realRoot.count,
           realPath.dropFirst(realRoot.count).split(separator: "/").contains(where: { Self.isProtectedSegment(String($0)) }) {
            send(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), on: conn)
            return
        }

        // The credential-path rules the file tools use (full path, not a leaf name): `.config/gh/hosts.yml`,
        // `.config/gcloud/*`, `service-account-prod.json`, `.htpasswd`, `*.kdbx`. Applied to the request and to
        // where it really resolves, independent of the env-protection toggle; a hidden folder is never served.
        let requestedRel = "/" + decoded
        let realRel = "/" + String(realPath.dropFirst(realRoot.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if Self.isProtectedPath(requestedRel) || Self.isProtectedPath(realRel) {
            send(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), on: conn)
            return
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            send(status: 404, contentType: "text/plain", body: Data("Not Found".utf8), on: conn)
            return
        }

        if isDir.boolValue {
            // Try index.html, then directory listing.
            let index = standardized.appendingPathComponent("index.html")
            if FileManager.default.fileExists(atPath: index.path) {
                serveFile(at: index, headOnly: headOnly, rangeHeader: rangeHeader, conn: conn)
            } else {
                let html = directoryListing(at: standardized, requestPath: path)
                send(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), on: conn,
                     headOnly: headOnly,
                     extraHeaders: ["Accept-Ranges": "bytes"])
            }
        } else {
            serveFile(at: standardized, headOnly: headOnly, rangeHeader: rangeHeader, conn: conn)
        }
    }

    @MainActor
    private func serveFile(at url: URL, headOnly: Bool, rangeHeader: String?, conn: NWConnection) {
        // Get the file size up front — we need it for both Content-Length
        // and (more importantly) clamping/satisfying Range requests without
        // ever loading the whole file into memory for big videos.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value else {
            send(status: 500, contentType: "text/plain", body: Data("Stat failed".utf8), on: conn)
            return
        }
        let mime = mimeType(for: url.pathExtension.lowercased())
        let baseHeaders: [String: String] = [
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store"
        ]

        // No Range → 200 with the whole file (still advertise Accept-Ranges so
        // browsers know they CAN re-request with Range for seeking).
        guard let rangeHeader = rangeHeader else {
            // A whole large file is not read into memory on the main actor: past the cap the client gets the first
            // slice as 206 and asks for the rest with Range (browsers and <video> do).
            if totalSize > Self.maxResponseBytes {
                serveRange(url: url, start: 0, end: Self.maxResponseBytes - 1, totalSize: totalSize, mime: mime, headOnly: headOnly, baseHeaders: baseHeaders, conn: conn)
                return
            }
            guard let data = try? Data(contentsOf: url) else {
                send(status: 500, contentType: "text/plain", body: Data("Read failed".utf8), on: conn)
                return
            }
            send(status: 200, contentType: mime, body: data, on: conn,
                 headOnly: headOnly, extraHeaders: baseHeaders)
            return
        }

        // Parse RFC 7233 byte-range. We honor exactly one range spec
        // (`Range: bytes=START-END` / `bytes=START-` / `bytes=-SUFFIX`) — the
        // common case for video seeking. Multipart ranges would require
        // multipart/byteranges responses which video tags don't actually need.
        guard rangeHeader.lowercased().hasPrefix("bytes=") else {
            sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn)
            return
        }
        let spec = String(rangeHeader.dropFirst("bytes=".count))
        guard let dashIdx = spec.firstIndex(of: "-") else {
            sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn)
            return
        }
        let startStr = String(spec[..<dashIdx])
        let endStr = String(spec[spec.index(after: dashIdx)...])
            .split(separator: ",").first.map(String.init) ?? ""

        var start: Int64 = 0
        var end: Int64 = totalSize - 1

        if !startStr.isEmpty, !endStr.isEmpty {
            // "bytes=START-END"
            guard let s = Int64(startStr), let e = Int64(endStr) else {
                sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn); return
            }
            start = s
            end = min(e, totalSize - 1)
        } else if !startStr.isEmpty, endStr.isEmpty {
            // "bytes=START-"
            guard let s = Int64(startStr) else {
                sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn); return
            }
            start = s
            end = totalSize - 1
        } else if startStr.isEmpty, !endStr.isEmpty {
            // "bytes=-SUFFIX" — last N bytes
            guard let suffix = Int64(endStr), suffix > 0 else {
                sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn); return
            }
            start = max(0, totalSize - suffix)
            end = totalSize - 1
        } else {
            sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn); return
        }

        if start < 0 || end < start || start >= totalSize {
            sendRangeNotSatisfiable(totalSize: totalSize, mime: mime, on: conn); return
        }

        serveRange(url: url, start: start, end: min(end, start + Self.maxResponseBytes - 1), totalSize: totalSize, mime: mime,
                   headOnly: headOnly, baseHeaders: baseHeaders, conn: conn)
    }

    /// Largest body one response carries (`Range: bytes=0-` on a multi-GB file is answered with this much and a 206).
    nonisolated static let maxResponseBytes: Int64 = 8 * 1024 * 1024

    @MainActor
    private func serveRange(url: URL, start: Int64, end: Int64, totalSize: Int64, mime: String, headOnly: Bool,
                            baseHeaders: [String: String], conn: NWConnection) {
        let length = end - start + 1
        // Stream the slice via FileHandle so a 5 GB MP4 doesn't allocate 5 GB
        // of RAM just to send the requested 256 KB chunk.
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            send(status: 500, contentType: "text/plain", body: Data("Open failed".utf8), on: conn)
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(start))
        } catch {
            send(status: 500, contentType: "text/plain", body: Data("Seek failed".utf8), on: conn)
            return
        }
        let data = handle.readData(ofLength: Int(length))

        var headers = baseHeaders
        headers["Content-Range"] = "bytes \(start)-\(end)/\(totalSize)"
        send(status: 206, contentType: mime, body: data, on: conn,
             headOnly: headOnly, extraHeaders: headers)
    }

    /// RFC 7233 §4.4: 416 with Content-Range: bytes */<total> so the client
    /// can recover with a valid range.
    @MainActor
    private func sendRangeNotSatisfiable(totalSize: Int64, mime: String, on conn: NWConnection) {
        send(status: 416, contentType: "text/plain",
             body: Data("Requested Range Not Satisfiable".utf8), on: conn,
             extraHeaders: [
                "Content-Range": "bytes */\(totalSize)",
                "Accept-Ranges": "bytes"
             ])
    }

    /// File and folder names come from the workspace (possibly a cloned repo),
    /// so they are data, never markup.
    nonisolated static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func directoryListing(at dir: URL, requestPath: String) -> String {
        let requestPath = Self.escapeHTML(requestPath)
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let rows = items.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url -> String in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let name = url.lastPathComponent + (isDir ? "/" : "")
            let href = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            return "<li><a href=\"\(Self.escapeHTML(href))\">\(Self.escapeHTML(name))</a></li>"
        }.joined(separator: "\n")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(requestPath)</title>
        <style>body{font:14px -apple-system,monospace;padding:1rem}a{text-decoration:none}</style>
        </head><body><h1>Index of \(requestPath.isEmpty ? "/" : requestPath)</h1><ul>\(rows)</ul></body></html>
        """
    }

    // MARK: - Response writer

    private nonisolated func send(
        status: Int,
        contentType: String,
        body: Data,
        on conn: NWConnection,
        headOnly: Bool = false,
        extraHeaders: [String: String] = [:]
    ) {
        let reason = ["200": "OK", "206": "Partial Content",
                      "400": "Bad Request", "403": "Forbidden", "404": "Not Found",
                      "405": "Method Not Allowed", "421": "Misdirected Request", "416": "Range Not Satisfiable",
                      "500": "Internal Server Error", "503": "Service Unavailable"][String(status)] ?? "OK"
        var headers = """
        HTTP/1.1 \(status) \(reason)\r
        Content-Type: \(contentType)\r
        Content-Length: \(body.count)\r
        Connection: close\r
        Server: Ari-Local/1.0\r

        """
        for (k, v) in extraHeaders { headers += "\(k): \(v)\r\n" }
        headers += "\r\n"
        var out = Data(headers.utf8)
        if !headOnly { out.append(body) }
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private nonisolated func mimeType(for ext: String) -> String {
        switch ext {
        // HTML + text
        case "html", "htm", "xhtml": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs", "jsx": return "application/javascript; charset=utf-8"
        case "ts", "tsx": return "application/typescript; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"  // .map = source maps
        case "jsonld": return "application/ld+json; charset=utf-8"
        case "webmanifest", "manifest": return "application/manifest+json; charset=utf-8"
        case "txt", "md", "markdown": return "text/plain; charset=utf-8"
        case "xml", "xsd", "xsl", "xslt": return "application/xml; charset=utf-8"
        case "csv": return "text/csv; charset=utf-8"
        case "tsv": return "text/tab-separated-values; charset=utf-8"
        case "yaml", "yml": return "application/yaml; charset=utf-8"
        case "toml": return "application/toml; charset=utf-8"
        case "ics": return "text/calendar; charset=utf-8"
        case "vtt": return "text/vtt; charset=utf-8"        // WebVTT captions
        case "srt": return "application/x-subrip"          // SubRip subtitles

        // Images (raster + vector + modern container formats)
        case "svg", "svgz": return "image/svg+xml"
        case "png", "apng": return "image/apng"
        case "jpg", "jpeg", "jfif", "pjpeg", "pjp": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "heif": return "image/heif"
        case "heifs": return "image/heif-sequence"
        case "heic": return "image/heic"
        case "heics": return "image/heic-sequence"
        case "jxl": return "image/jxl"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "ico", "cur": return "image/x-icon"

        // Wasm + binary
        case "wasm": return "application/wasm"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "gz", "gzip": return "application/gzip"
        case "br": return "application/brotli"

        // Fonts
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "eot": return "application/vnd.ms-fontobject"

        // Video — what Range requests are really for.
        case "mp4", "m4v": return "video/mp4"
        case "mov", "qt": return "video/quicktime"
        case "webm": return "video/webm"
        case "ogv", "ogm": return "video/ogg"
        case "mkv": return "video/x-matroska"
        case "m2ts", "mts": return "video/mp2t"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "mpd": return "application/dash+xml"
        case "avi": return "video/x-msvideo"
        case "mpg", "mpeg": return "video/mpeg"
        case "3gp": return "video/3gpp"
        case "3g2": return "video/3gpp2"
        case "flv": return "video/x-flv"

        // Audio — same Accept-Ranges story for streaming + seeking.
        case "mp3": return "audio/mpeg"
        case "m4a", "mp4a": return "audio/mp4"
        case "ogg", "oga": return "audio/ogg"
        case "opus": return "audio/opus"
        case "weba": return "audio/webm"
        case "wav", "wave": return "audio/wav"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        case "mid", "midi": return "audio/midi"
        case "m3u": return "audio/x-mpegurl"

        default: return "application/octet-stream"
        }
    }
}
