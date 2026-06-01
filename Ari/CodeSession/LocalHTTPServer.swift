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

#if os(macOS)

@MainActor
final class LocalHTTPServer: ObservableObject {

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
                    }
                case .failed(let error):
                    self.isRunning = false
                    self.lastError = error.localizedDescription
                    listener.cancel()
                case .cancelled:
                    self.isRunning = false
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
    }

    deinit {
        listener?.cancel()
    }

    // MARK: - Connection handling

    private nonisolated func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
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
        let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            send(status: 400, contentType: "text/plain", body: Data("Bad Request".utf8), on: conn)
            return
        }
        let method = parts[0]
        let rawPath = parts[1]

        // Only GET + HEAD; everything else is 405. No write endpoints — keeps
        // the AI tools from accidentally exposing destructive workspace ops.
        guard method == "GET" || method == "HEAD" else {
            send(status: 405, contentType: "text/plain", body: Data("Method Not Allowed".utf8), on: conn,
                 extraHeaders: ["Allow": "GET, HEAD"])
            return
        }

        // Strip query string / fragment.
        let path = String(rawPath.split(separator: "?").first ?? Substring(rawPath))
            .split(separator: "#").first.map(String.init) ?? ""

        Task { @MainActor in self.serve(path: path, headOnly: method == "HEAD", conn: conn) }
    }

    @MainActor
    private func serve(path: String, headOnly: Bool, conn: NWConnection) {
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
            candidate.appendPathComponent(String(segment))
        }
        let standardized = candidate.standardizedFileURL
        guard standardized.path.hasPrefix(root.path) else {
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
                serveFile(at: index, headOnly: headOnly, conn: conn)
            } else {
                let html = directoryListing(at: standardized, requestPath: path)
                send(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), on: conn,
                     headOnly: headOnly)
            }
        } else {
            serveFile(at: standardized, headOnly: headOnly, conn: conn)
        }
    }

    @MainActor
    private func serveFile(at url: URL, headOnly: Bool, conn: NWConnection) {
        guard let data = try? Data(contentsOf: url) else {
            send(status: 500, contentType: "text/plain", body: Data("Read failed".utf8), on: conn)
            return
        }
        let mime = mimeType(for: url.pathExtension.lowercased())
        send(status: 200, contentType: mime, body: data, on: conn, headOnly: headOnly,
             extraHeaders: ["Cache-Control": "no-store"])
    }

    private func directoryListing(at dir: URL, requestPath: String) -> String {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let rows = items.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url -> String in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let name = url.lastPathComponent + (isDir ? "/" : "")
            let href = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            return "<li><a href=\"\(href)\">\(name)</a></li>"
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
        let reason = ["200": "OK", "400": "Bad Request", "403": "Forbidden", "404": "Not Found",
                      "405": "Method Not Allowed", "500": "Internal Server Error",
                      "503": "Service Unavailable"][String(status)] ?? "OK"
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
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "wasm": return "application/wasm"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "xml": return "application/xml; charset=utf-8"
        case "pdf": return "application/pdf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "application/octet-stream"
        }
    }
}

#endif
