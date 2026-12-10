import Foundation
import Network
import Security

/// Round 20: DNS pinning. Resolve a name ONCE, vet every address, and connect to the vetted address itself, so an answer that changes between the
/// check and the connection (DNS rebinding) cannot reach loopback, the LAN or a metadata endpoint.
///
///  * `PinnedHTTPClient` is `web_fetch`'s transport: it resolves, vets, then opens the TCP connection to the vetted IP literal (TLS is validated
///    against the ORIGINAL host name, SNI is the original name). Redirects are followed by hand and every hop is resolved, vetted and pinned again.
///  * `PinningProxy` is a loopback-only CONNECT proxy the browser's web views are configured to use (`WKWebsiteDataStore.proxyConfigurations`): the
///    page's own connections, subresources and redirects included, resolve once, vet, and connect to the vetted address. TLS stays end to end between
///    WebKit and the site.
enum PinnedDNS {
    enum Refusal: Error, LocalizedError, Equatable {
        case notPublic(host: String, address: String)
        case unresolvable(String)
        case notAHost(String)
        var errorDescription: String? {
            switch self {
            case .notPublic(let h, let a): return "Refusing to connect to \(h): it resolves to a loopback, private or local-network address (\(a))."
            case .unresolvable(let h): return "Could not resolve \(h)."
            case .notAHost(let h): return "Refusing \(h): not a public host name."
            }
        }
    }

    // MARK: Address classification (pure)

    /// True only for an address that is routable on the public internet. IPv4-mapped, NAT64 and 6to4 addresses are judged by the IPv4 address inside.
    static func isPublicAddress(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let pct = t.firstIndex(of: "%") { t = String(t[..<pct]) }   // zone id
        var v4 = in_addr()
        if inet_pton(AF_INET, t, &v4) == 1 { return isPublicIPv4(UInt32(bigEndian: v4.s_addr)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, t, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            return isPublicIPv6(b)
        }
        return false
    }

    static func isPublicIPv4(_ a: UInt32) -> Bool {
        let o1 = a >> 24, o2 = (a >> 16) & 255, o3 = (a >> 8) & 255
        if o1 == 0 || o1 == 10 || o1 == 127 || o1 >= 224 { return false }
        if o1 == 100 && (64...127).contains(o2) { return false }            // CGNAT
        if o1 == 169 && o2 == 254 { return false }                          // link-local
        if o1 == 172 && (16...31).contains(o2) { return false }
        if o1 == 192 && o2 == 0 && (o3 == 0 || o3 == 2) { return false }    // 192.0.0.0/24, TEST-NET-1
        if o1 == 192 && o2 == 88 && o3 == 99 { return false }               // 6to4 relay anycast
        if o1 == 192 && o2 == 168 { return false }
        if o1 == 198 && (o2 == 18 || o2 == 19) { return false }
        if o1 == 198 && o2 == 51 && o3 == 100 { return false }
        if o1 == 203 && o2 == 0 && o3 == 113 { return false }
        return true
    }

    static func isPublicIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        func v4(_ i: Int) -> UInt32 { (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3]) }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return isPublicIPv4(v4(12)) }       // ::ffff:a.b.c.d
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..<12].allSatisfy({ $0 == 0 }) { return isPublicIPv4(v4(12)) }   // 64:ff9b::/96
        if b[0] == 0x20 && b[1] == 0x02 { return isPublicIPv4(v4(2)) }                                                // 2002::/16 (6to4)
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00 { return false }                              // Teredo
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return false }                              // documentation
        // Only global unicast 2000::/3 is public.
        return (b[0] & 0xe0) == 0x20
    }

    // MARK: Resolution

    /// The addresses `getaddrinfo` returns, in order, as numeric strings. Blocking: call off the main actor.
    static func systemResolve(_ host: String) -> [String] {
        var hints = addrinfo(); hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(res) }
        var out: [String] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let n = node {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(n.pointee.ai_addr, n.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: buf)
                if !out.contains(s) { out.append(s) }
            }
            node = n.pointee.ai_next
        }
        return out
    }

    /// Resolve ONCE and vet: every address must be public (one private answer refuses the host, so a mixed answer cannot be used to pick the private one
    /// later). `allowLoopback` lets the names `localhost`, `*.localhost` and the loopback literals through to loopback only (a local preview server).
    static let systemResolver: @Sendable (String) -> [String] = { systemResolve($0) }

    static func vet(host rawHost: String, allowLoopback: Bool = false, resolver: (String) -> [String] = PinnedDNS.systemResolve,
                    isPublic: (String) -> Bool = PinnedDNS.isPublicAddress) -> Result<[String], Refusal> {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return .failure(.notAHost(rawHost)) }
        var v4 = in_addr(), v6 = in6_addr()
        let isLiteral = inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
        if isLiteral {
            if isPublicAddress(host) { return .success([host]) }
            if allowLoopback, isLoopbackAddress(host) { return .success([host]) }
            return .failure(.notPublic(host: host, address: host))
        }
        if host == "localhost" || host.hasSuffix(".localhost") {
            return allowLoopback ? .success(["127.0.0.1", "::1"]) : .failure(.notPublic(host: host, address: "loopback"))
        }
        // A bare single-label name resolves through the local search domain or mDNS, never the public DNS; mDNS and private-suffix names likewise.
        if !host.contains(".") { return .failure(.notAHost(host)) }
        for suffix in [".local", ".internal", ".lan", ".home.arpa", ".intranet", ".corp", ".private", ".ts.net"] where host.hasSuffix(suffix) { return .failure(.notAHost(host)) }
        let addresses = resolver(host)
        guard !addresses.isEmpty else { return .failure(.unresolvable(host)) }
        for a in addresses where !isPublic(a) { return .failure(.notPublic(host: host, address: a)) }
        return .success(addresses)
    }

    static func isLoopbackAddress(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr(); var v6 = in6_addr()
        if inet_pton(AF_INET, t, &v4) == 1 { return (UInt32(bigEndian: v4.s_addr) >> 24) == 127 }
        if inet_pton(AF_INET6, t, &v6) == 1 { let b = withUnsafeBytes(of: &v6) { Array($0) }; return b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1 }
        return false
    }
}

// MARK: - Async connection over a vetted address

/// One TCP (optionally TLS) connection to an IP LITERAL. The TLS name (SNI and certificate check) is the original host.
final class PinnedConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ari.pinned-connection")
    let address: String

    /// An already-accepted connection (the proxy's client side).
    init(accepted: NWConnection) { connection = accepted; address = "client" }

    init(address: String, port: UInt16, tlsServerName: String?) {
        self.address = address
        let params: NWParameters
        if let name = tlsServerName {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            // Trust is evaluated against the NAME, not the address we dialled.
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let ref = sec_trust_copy_ref(trust).takeRetainedValue()
                SecTrustSetPolicies(ref, SecPolicyCreateSSL(true, name as CFString))
                var error: CFError?
                complete(SecTrustEvaluateWithError(ref, &error))
            }, queue)
            params = NWParameters(tls: tls)
        } else {
            params = NWParameters.tcp
        }
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port) ?? 443, using: params)
    }

    enum ConnError: Error, LocalizedError { case failed(String), timedOut, closed
        var errorDescription: String? { switch self { case .failed(let s): return "Connection failed: \(s)"; case .timedOut: return "The connection timed out."; case .closed: return "The connection closed." } }
    }

    func connect(timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = Once()
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready: if once.fire() { cont.resume() }
                case .failed(let e): if once.fire() { cont.resume(throwing: ConnError.failed("\(e)")) }
                case .waiting(let e): if once.fire() { connection.cancel(); cont.resume(throwing: ConnError.failed("\(e)")) }
                case .cancelled: if once.fire() { cont.resume(throwing: ConnError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in if once.fire() { connection.cancel(); cont.resume(throwing: ConnError.timedOut) } }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { e in if let e { cont.resume(throwing: ConnError.failed("\(e)")) } else { cont.resume() } })
        }
    }

    /// nil at end of stream.
    func receive(max: Int = 65_536) async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, error in
                if let error { cont.resume(throwing: ConnError.failed("\(error)")) }
                else if let data, !data.isEmpty { cont.resume(returning: data) }
                else if isComplete { cont.resume(returning: nil) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    /// Start an accepted connection and wait until it is ready.
    func start(timeout: TimeInterval) async throws { try await connect(timeout: timeout) }

    func cancel() { connection.cancel() }

    final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func fire() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}

// MARK: - HTTP/1.1 response parser (pure)

/// Incremental HTTP/1.1 response parser: status line, headers, then a body framed by Content-Length, chunked encoding, or end of stream. Keeps at most
/// `keepBytes` of body, counts (and discards) up to `drainLimit`, then reports `isComplete` with `truncated`.
struct HTTP1ResponseParser {
    private(set) var status = 0
    private(set) var headers: [String: String] = [:]
    private(set) var body = Data()
    private(set) var isComplete = false
    private(set) var truncated = false
    private(set) var failure: String?
    let keepBytes: Int, drainLimit: Int
    private var buffer = Data()
    private var headersDone = false
    private var contentLength: Int?
    private var chunked = false
    private var read = 0
    private var interimHeads = 0
    private var chunkRemaining = -1   // -1: expecting a size line
    private var inTrailers = false
    static let maxHeaderBytes = 64 * 1024

    init(keepBytes: Int, drainLimit: Int) { self.keepBytes = keepBytes; self.drainLimit = drainLimit }

    private mutating func take(_ n: Int) {
        read += n
        if body.count < keepBytes { body.append(buffer.prefix(min(n, keepBytes - body.count))) }
        buffer.removeFirst(n)
        if read >= drainLimit { truncated = true; isComplete = true }
    }

    mutating func feed(_ data: Data) {
        guard !isComplete, failure == nil else { return }
        buffer.append(data)
        while !headersDone {
            guard let r = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > Self.maxHeaderBytes { failure = "response headers too large" }
                return
            }
            let head = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex..<r.upperBound)
            var lines = head.components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ", maxSplits: 2).map(String.init)
            guard first.count >= 2, first[0].hasPrefix("HTTP/1."), let code = Int(first[1]), (100...599).contains(code) else { failure = "bad status line"; return }
            status = code
            for l in lines { if let c = l.firstIndex(of: ":") { headers[l[..<c].lowercased().trimmingCharacters(in: .whitespaces)] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
            // Interim responses (100 Continue, 103 Early Hints) are not the answer: drop them and parse the next head. 101 switches protocol: final.
            // A loop, not a recursion, and bounded: a server cannot overflow the stack with a read full of them.
            if (100...199).contains(code), code != 101 {
                interimHeads += 1
                if interimHeads > 8 { failure = "too many interim responses"; return }
                status = 0; headers = [:]; continue
            }
            headersDone = true
            if (100...199).contains(code) || code == 204 || code == 304 { isComplete = true; return }
            if (headers["transfer-encoding"] ?? "").lowercased().contains("chunked") { chunked = true }
            else if let cl = headers["content-length"] {
                guard let n = Int(cl), n >= 0 else { failure = "bad content-length"; return }
                contentLength = n
                if n == 0 { isComplete = true; return }
            }
        }
        if chunked { parseChunks() }
        else if let cl = contentLength {
            take(min(buffer.count, cl - read))
            if read >= cl { isComplete = true }
        } else { take(buffer.count) }
    }

    private mutating func parseChunks() {
        while !isComplete, failure == nil {
            if inTrailers {
                guard let r = buffer.range(of: Data("\r\n".utf8)) else { return }
                let empty = r.lowerBound == buffer.startIndex
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                if empty { isComplete = true }
                continue
            }
            if chunkRemaining < 0 {
                guard let r = buffer.range(of: Data("\r\n".utf8)) else { if buffer.count > 1024 { failure = "bad chunk size" }; return }
                let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                let hex = line.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard let n = Int(hex, radix: 16), n >= 0 else { failure = "bad chunk size"; return }
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                if n == 0 { inTrailers = true } else { chunkRemaining = n }
                continue
            }
            if chunkRemaining > 0 {
                guard !buffer.isEmpty else { return }
                let n = min(buffer.count, chunkRemaining)
                take(n); chunkRemaining -= n
                if isComplete { return }
                if chunkRemaining > 0 { return }
            }
            // chunk data done: the CRLF after it
            guard buffer.count >= 2 else { return }
            guard buffer.prefix(2) == Data("\r\n".utf8) else { failure = "bad chunk framing"; return }
            buffer.removeFirst(2); chunkRemaining = -1
        }
    }

    /// The peer closed. A body with no framing ends here; a framed body that ends early is cut short.
    mutating func finish() {
        guard !isComplete else { return }
        if headersDone, contentLength == nil, !chunked { isComplete = true } else { failure = failure ?? "connection closed before the response was complete" }
    }
}

// MARK: - Pinned HTTP client (web_fetch)

struct PinnedHTTPResponse { var status: Int; var headers: [String: String]; var body: Data; var url: URL; var truncated: Bool; var connectedAddress: String }

enum PinnedHTTPClient {
    enum FetchError: Error, LocalizedError { case refused(PinnedDNS.Refusal), unsupported(String), tooManyRedirects, protocolError(String)
        var errorDescription: String? {
            switch self {
            case .refused(let r): return r.errorDescription
            case .unsupported(let s): return s
            case .tooManyRedirects: return "Too many redirects."
            case .protocolError(let s): return "Bad response: \(s)"
            }
        }
    }

    private static func authorityHasPort(_ absolute: String) -> Bool {
        guard let schemeEnd = absolute.range(of: "://") else { return false }
        let rest = absolute[schemeEnd.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let hostPart = authority.split(separator: "@").last.map(String.init) ?? String(authority)
        if hostPart.hasPrefix("[") { return hostPart.contains("]:") }
        guard let colon = hostPart.lastIndex(of: ":") else { return false }
        return hostPart.index(after: colon) != hostPart.endIndex   // a bare trailing colon means the default port
    }

    /// GET `url`. The host is resolved once per hop, vetted, and the connection goes to the vetted address. `resolver` is injectable for tests.
    static func get(_ url: URL, userAgent: String, keepBytes: Int, drainLimit: Int, maxRedirects: Int = 5, timeout: TimeInterval = 30,
                    allowLoopback: Bool = false, resolver: @escaping @Sendable (String) -> [String] = PinnedDNS.systemResolver,
                    isPublic: @escaping @Sendable (String) -> Bool = { PinnedDNS.isPublicAddress($0) }) async throws -> PinnedHTTPResponse {
        var current = url
        for _ in 0...maxRedirects {
            let r = try await once(current, userAgent: userAgent, keepBytes: keepBytes, drainLimit: drainLimit, timeout: timeout, allowLoopback: allowLoopback, resolver: resolver, isPublic: isPublic)
            if [301, 302, 303, 307, 308].contains(r.status), let loc = r.headers["location"], let next = URL(string: loc, relativeTo: current)?.absoluteURL { current = next; continue }
            return r
        }
        throw FetchError.tooManyRedirects
    }

    static func once(_ url: URL, userAgent: String, keepBytes: Int, drainLimit: Int, timeout: TimeInterval, allowLoopback: Bool,
                     resolver: @escaping @Sendable (String) -> [String], isPublic: @escaping @Sendable (String) -> Bool) async throws -> PinnedHTTPResponse {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { throw FetchError.unsupported("Only http(s) URLs can be fetched") }
        guard let host = url.host, !host.isEmpty else { throw FetchError.unsupported("URL has no host") }
        guard url.user == nil, url.password == nil else { throw FetchError.unsupported("URLs with embedded credentials are not fetched") }
        // A port that does not fit (`:99999999999999999999` parses with `url.port == nil`) is refused, not turned into port 80.
        if let authority = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedHost.map({ _ in url.absoluteString }),
           url.port == nil, Self.authorityHasPort(authority) { throw FetchError.unsupported("Invalid port.") }
        guard let port = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)), port != 0 else { throw FetchError.unsupported("Invalid port.") }
        let addresses: [String]
        switch await Task.detached(priority: .userInitiated, operation: { PinnedDNS.vet(host: host, allowLoopback: allowLoopback, resolver: resolver, isPublic: isPublic) }).value {
        case .failure(let r): throw FetchError.refused(r)
        case .success(let a): addresses = a
        }
        var lastError: Error = FetchError.unsupported("no address")
        for address in addresses.prefix(4) {
            let conn = PinnedConnection(address: address, port: port, tlsServerName: scheme == "https" ? host : nil)
            defer { conn.cancel() }
            do {
                try await conn.connect(timeout: min(timeout, 15))
                // Percent-encoded forms: `url.path` decodes (a `%0d%0a` would become raw CRLF in the request line) and drops a trailing slash.
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                var target = (comps?.percentEncodedPath).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
                if let q = comps?.percentEncodedQuery { target += "?" + q }
                let bareHost = host.contains(":") ? "[\(host)]" : host
                let hostHeader = url.port.map { "\(bareHost):\($0)" } ?? bareHost
                let request = "GET \(target) HTTP/1.1\r\nHost: \(hostHeader)\r\nUser-Agent: \(userAgent)\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
                try await conn.send(Data(request.utf8))
                // A server that stalls after the headers must not hang the agent: cancelling the connection fails the pending receive.
                let stall = DispatchWorkItem { conn.cancel() }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stall)
                defer { stall.cancel() }
                var parser = HTTP1ResponseParser(keepBytes: keepBytes, drainLimit: drainLimit)
                let deadline = Date().addingTimeInterval(timeout)
                while !parser.isComplete, parser.failure == nil {
                    if Date() > deadline { throw PinnedConnection.ConnError.timedOut }
                    guard let chunk = try await conn.receive() else { parser.finish(); break }
                    parser.feed(chunk)
                }
                if let f = parser.failure { throw FetchError.protocolError(f) }
                return PinnedHTTPResponse(status: parser.status, headers: parser.headers, body: parser.body, url: url, truncated: parser.truncated, connectedAddress: address)
            } catch { lastError = error; continue }
        }
        throw lastError
    }
}


// MARK: - Loopback CONNECT proxy for web views

/// A CONNECT proxy on 127.0.0.1 (loopback interface only) that connects ONLY to addresses it resolved and vetted itself, once per connection. The
/// browser's web views use it (see `SandboxedBrowserManager`), so DNS rebinding cannot steer the page's own connections, subresources or redirects to a
/// private address. Loopback targets are reachable only by the literal names `localhost`, `*.localhost` and loopback addresses (a local preview
/// server); a public name that answers with a loopback address is refused. TLS is end to end between WebKit and the site; the proxy sees bytes only.
final class PinningProxy: @unchecked Sendable {
    static let shared = PinningProxy()
    static let maxConnections = 256
    static let maxHeadBytes = 8 * 1024
    static let idleSeconds: TimeInterval = 120

    private let queue = DispatchQueue(label: "ari.pinning-proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16?
    private var live = 0
    private let lookups = DispatchSemaphore(value: 8)
    /// Tests inject a resolver and a policy; the app uses the system resolver and allows loopback literals.
    var resolver: @Sendable (String) -> [String] = PinnedDNS.systemResolver
    var allowLoopback = true

    /// Start (once) and return the loopback port, or nil when the listener could not start in time. Blocking for at most `timeout`.
    func start(timeout: TimeInterval = 3) -> UInt16? {
        lock.lock()
        if let p = port { lock.unlock(); return p }
        lock.unlock()
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.acceptLocalOnly = true
        guard let l = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            if case .ready = state, let p = l.port?.rawValue { self.lock.lock(); self.port = p; self.lock.unlock(); ready.signal() }
            if case .failed = state { self.lock.lock(); self.port = nil; self.listener = nil; self.lock.unlock(); ready.signal() }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        lock.lock(); listener = l; lock.unlock()
        _ = ready.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return port
    }

    func stop() { lock.lock(); listener?.cancel(); listener = nil; port = nil; lock.unlock() }

    private func admit() -> Bool { lock.lock(); defer { lock.unlock() }; if live >= Self.maxConnections { return false }; live += 1; return true }
    private func release() { lock.lock(); live -= 1; lock.unlock() }

    private func accept(_ raw: NWConnection) {
        let client = PinnedConnection(accepted: raw)
        guard admit() else { raw.cancel(); return }
        Task.detached { [self] in
            defer { release(); client.cancel() }
            await handle(client)
        }
    }

    /// Parse `CONNECT host:port HTTP/1.1`. Nil for anything else (the proxy answers nothing but CONNECT).
    static func parseConnect(_ head: String) -> (host: String, port: UInt16)? {
        guard let line = head.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "CONNECT", parts[2].hasPrefix("HTTP/1.") else { return nil }
        let target = String(parts[1])
        var host = target, portText = "443"
        if target.hasPrefix("["), let close = target.firstIndex(of: "]") {
            host = String(target[target.index(after: target.startIndex)..<close])
            let rest = target[target.index(after: close)...]
            if rest.hasPrefix(":") { portText = String(rest.dropFirst()) } else if !rest.isEmpty { return nil }
        } else if let colon = target.lastIndex(of: ":"), target.firstIndex(of: ":") == colon {
            host = String(target[..<colon]); portText = String(target[target.index(after: colon)...])
        } else if target.contains(":") { return nil }
        guard !host.isEmpty, let port = UInt16(portText), port != 0 else { return nil }
        return (host, port)
    }

    /// At most 8 blocking lookups at a time (a page with many hosts must not occupy every thread).
    private func vetBounded(_ host: String) -> Result<[String], PinnedDNS.Refusal> {
        lookups.wait(); defer { lookups.signal() }
        return PinnedDNS.vet(host: host, allowLoopback: allowLoopback, resolver: resolver)
    }

    private func refuse(_ client: PinnedConnection, _ status: String) async { try? await client.send(Data("HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)) }

    private func handle(_ client: PinnedConnection) async {
        do { try await client.start(timeout: 10) } catch { return }
        var head = Data()
        let deadline = Date().addingTimeInterval(10)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            if head.count > Self.maxHeadBytes || Date() > deadline { await refuse(client, "431 Request Header Fields Too Large"); return }
            guard let chunk = try? await client.receive(), !chunk.isEmpty else { return }
            head.append(chunk)
        }
        guard let end = head.range(of: Data("\r\n\r\n".utf8)), let target = Self.parseConnect(String(decoding: head[head.startIndex..<end.lowerBound], as: UTF8.self)) else {
            await refuse(client, "405 Method Not Allowed"); return
        }
        let leftover = head[end.upperBound...]
        let vetted = await Task.detached(priority: .userInitiated) { [self] in vetBounded(target.host) }.value
        guard case .success(let addresses) = vetted else { await refuse(client, "403 Forbidden"); return }
        for address in addresses.prefix(4) {
            let upstream = PinnedConnection(address: address, port: target.port, tlsServerName: nil)
            do { try await upstream.connect(timeout: 15) } catch { upstream.cancel(); continue }
            defer { upstream.cancel() }
            do {
                try await client.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
                if !leftover.isEmpty { try await upstream.send(Data(leftover)) }
            } catch { return }
            await relay(client, upstream)
            return
        }
        await refuse(client, "502 Bad Gateway")
    }

    private func relay(_ a: PinnedConnection, _ b: PinnedConnection) async {
        let activity = Activity()
        async let one: Void = pump(a, b, activity)
        async let two: Void = pump(b, a, activity)
        async let watchdog: Void = {
            while !activity.isDone {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if activity.idleSeconds > Self.idleSeconds { a.cancel(); b.cancel(); break }
            }
        }()
        _ = await (one, two)
        activity.finish(); a.cancel(); b.cancel()
        await watchdog
    }

    private func pump(_ from: PinnedConnection, _ to: PinnedConnection, _ activity: Activity) async {
        while let chunk = try? await from.receive() {
            if chunk.isEmpty { continue }
            activity.touch()
            do { try await to.send(chunk) } catch { break }
        }
        from.cancel(); to.cancel()
    }

    final class Activity: @unchecked Sendable {
        private let lock = NSLock(); private var last = Date(); private var done = false
        func touch() { lock.lock(); last = Date(); lock.unlock() }
        func finish() { lock.lock(); done = true; lock.unlock() }
        var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
        var idleSeconds: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(last) }
    }
}
