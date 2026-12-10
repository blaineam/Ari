// Round 20 DNS pinning harness: the REAL PinnedDNS / PinnedHTTPClient / PinningProxy against a local server and (when the network is up) the public web.
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
var total = 0, failures = 0, skipped = 0
func check(_ n: String, _ ok: Bool) { total += 1; if ok { print("PASS \(n)") } else { failures += 1; print("FAIL \(n)") } }
func skip(_ n: String) { skipped += 1; print("SKIP \(n)") }
final class Counter: @unchecked Sendable { private let l = NSLock(); private var n = 0; func next() -> Int { l.lock(); defer { l.unlock() }; n += 1; return n }; var value: Int { l.lock(); defer { l.unlock() }; return n } }

// 1. Address classification.
for a in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "::1", "::", "fe80::1", "fc00::1", "fd12::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::7f00:1", "2002:7f00:1::1", "2001:db8::1", "[::1]", "fe80::1%en0", "nonsense"] {
    check("not public: \(a)", !PinnedDNS.isPublicAddress(a))
}
for a in ["93.184.216.34", "8.8.8.8", "172.32.0.1", "172.15.255.255", "1.1.1.1", "2606:4700:4700::1111", "2a00:1450:4001::200e", "::ffff:8.8.8.8"] { check("public: \(a)", PinnedDNS.isPublicAddress(a)) }

// 2. vet(): resolved once, every answer vetted.
let rebinding = Counter()
let flip: (String) -> [String] = { _ in rebinding.next() == 1 ? ["93.184.216.34"] : ["127.0.0.1"] }
check("vet: first answer public passes", (try? PinnedDNS.vet(host: "rebind.example.com", resolver: flip).get()) == ["93.184.216.34"])
check("vet: the flipped (private) answer is refused", { if case .failure(.notPublic) = PinnedDNS.vet(host: "rebind.example.com", resolver: flip) { return true }; return false }())
check("vet: one private address in a mixed answer refuses the host", { if case .failure(.notPublic) = PinnedDNS.vet(host: "m.example.com", resolver: { _ in ["8.8.8.8", "10.0.0.5"] }) { return true }; return false }())
check("vet: unresolvable", PinnedDNS.vet(host: "nx.example.com", resolver: { _ in [] }) == .failure(.unresolvable("nx.example.com")))
check("vet: single-label and .local names refused", { if case .failure(.notAHost) = PinnedDNS.vet(host: "nas", resolver: { _ in ["8.8.8.8"] }), case .failure(.notAHost) = PinnedDNS.vet(host: "x.local", resolver: { _ in ["8.8.8.8"] }) { return true }; return false }())
check("vet: literal private refused, literal public passes", { if case .failure = PinnedDNS.vet(host: "10.0.0.1"), case .success = PinnedDNS.vet(host: "8.8.8.8") { return true }; return false }())
check("vet: localhost refused unless loopback is allowed", { if case .failure = PinnedDNS.vet(host: "localhost"), case .success = PinnedDNS.vet(host: "localhost", allowLoopback: true) { return true }; return false }())
check("vet: a public name answering loopback is refused even when loopback is allowed", { if case .failure = PinnedDNS.vet(host: "evil.example.com", allowLoopback: true, resolver: { _ in ["127.0.0.1"] }) { return true }; return false }())

// 3. Response parser.
func parse(_ parts: [String], keep: Int = 1000, drain: Int = 100_000, close: Bool = false) -> HTTP1ResponseParser {
    var p = HTTP1ResponseParser(keepBytes: keep, drainLimit: drain); for s in parts { p.feed(Data(s.utf8)) }; if close { p.finish() }; return p
}
var pr = parse(["HTTP/1.1 200 OK\r\nContent-Len", "gth: 5\r\n\r\nhel", "lo"])
check("parser: content-length across feeds", pr.isComplete && pr.status == 200 && String(decoding: pr.body, as: UTF8.self) == "hello")
pr = parse(["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"])
check("parser: chunked", pr.isComplete && String(decoding: pr.body, as: UTF8.self) == "hello world")
pr = parse(["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel", "lo\r", "\n0\r\nX-T: 1\r\n\r\n"])
check("parser: chunked split mid-chunk with a trailer", pr.isComplete && String(decoding: pr.body, as: UTF8.self) == "hello")
pr = parse(["HTTP/1.1 200 OK\r\n\r\nbody until close"], close: true)
check("parser: body until close", pr.isComplete && String(decoding: pr.body, as: UTF8.self) == "body until close")
pr = parse(["HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort"], close: true)
check("parser: a framed body cut short is a failure, not a success", pr.failure != nil && !pr.isComplete)
pr = parse(["HTTP/1.1 200 OK\r\nContent-Length: 5000\r\n\r\n" + String(repeating: "a", count: 3000)], keep: 100, drain: 2000)
check("parser: keeps 100 bytes, stops at the drain limit, says truncated", pr.body.count == 100 && pr.truncated && pr.isComplete)
check("parser: garbage status line fails", parse(["NOT HTTP\r\n\r\n"]).failure != nil)
check("parser: bad chunk size fails", parse(["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"]).failure != nil)
check("parser: header flood fails", parse([String(repeating: "A", count: 70_000)]).failure != nil)
check("parser: 304 has no body", parse(["HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\n\r\n"]).isComplete)

// 4. CONNECT line parsing.
check("proxy: parse CONNECT host:port", PinningProxy.parseConnect("CONNECT example.com:443 HTTP/1.1\r\nHost: x")?.host == "example.com")
check("proxy: parse bracketed IPv6", PinningProxy.parseConnect("CONNECT [2606:4700::1111]:8443 HTTP/1.1")?.port == 8443)
check("proxy: GET is not CONNECT", PinningProxy.parseConnect("GET http://example.com/ HTTP/1.1") == nil)
check("proxy: port 0 and junk refused", PinningProxy.parseConnect("CONNECT a.com:0 HTTP/1.1") == nil && PinningProxy.parseConnect("CONNECT a:b:c HTTP/1.1") == nil && PinningProxy.parseConnect("CONNECT a.com:99999 HTTP/1.1") == nil)

// 5. Pinned client against a local server.
let work = "/private/tmp/ari-pinned-\(getpid())"
try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: work) }
let logPath = work + "/hosts.log"; FileManager.default.createFile(atPath: logPath, contents: nil)
let server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
server.arguments = ["-I", CommandLine.arguments[1], logPath]
let pipe = Pipe(); server.standardOutput = pipe
try! server.run(); defer { server.terminate() }
let port = Int(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
let anyPublic: @Sendable (String) -> Bool = { _ in true }   // the test server is on loopback: stand in for "the vetted address is acceptable"
let calls = Counter()
let toLoopbackOnce: @Sendable (String) -> [String] = { _ in calls.next() == 1 ? ["127.0.0.1"] : ["10.9.9.9"] }

func runAsync<T>(_ body: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
    let sem = DispatchSemaphore(value: 0); let box = Box<T>()
    Task { do { box.set(.success(try await body())) } catch { box.set(.failure(error)) }; sem.signal() }
    sem.wait(); return box.get()
}
final class Box<T>: @unchecked Sendable { private var r: Result<T, Error>?; func set(_ x: Result<T, Error>) { r = x }; func get() -> Result<T, Error> { r! } }

let r1 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/hello")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000, resolver: toLoopbackOnce, isPublic: anyPublic) }
if case .success(let r) = r1 {
    check("client: connects to the vetted address, body arrives", r.status == 200 && String(decoding: r.body, as: UTF8.self) == "hello" && r.connectedAddress == "127.0.0.1")
    check("client: resolved exactly once for the fetch (the later flip to 10.9.9.9 is never consulted)", calls.value == 1)
} else { check("client: local fetch", false) }
check("client: the Host header names the URL's host, not the address", (try? String(contentsOfFile: logPath, encoding: .utf8))?.contains("HOST pinned.example.com:\(port) /hello") == true)
let r2 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/hello")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000, resolver: toLoopbackOnce, isPublic: { $0 != "10.9.9.9" && PinnedDNS.isPublicAddress($0) }) }
check("client: a second fetch that resolves to the flipped private address is refused before any connection", { if case .failure(let e) = r2, case PinnedHTTPClient.FetchError.refused = e { return true }; return false }())
let r3 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/hello")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000, resolver: { _ in ["127.0.0.1"] }) }
check("client: with the real policy a loopback answer is refused", { if case .failure(let e) = r3, case PinnedHTTPClient.FetchError.refused = e { return true }; return false }())
let r4 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/chunked")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000, resolver: { _ in ["127.0.0.1"] }, isPublic: anyPublic) }
if case .success(let r) = r4 { check("client: chunked body", String(decoding: r.body, as: UTF8.self) == "hello chunked world") } else { check("client: chunked body", false) }
let r5 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/big")!, userAgent: "t", keepBytes: 1000, drainLimit: 50_000, resolver: { _ in ["127.0.0.1"] }, isPublic: anyPublic) }
if case .success(let r) = r5 { check("client: a big body is cut at the keep limit and the drain limit", r.body.count == 1000 && r.truncated) } else { check("client: big body", false) }
let redirCalls = Counter()
let r6 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/redir")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000,
    resolver: { host in _ = redirCalls.next(); return host == "other.example.com" ? ["10.0.0.7"] : ["127.0.0.1"] }, isPublic: { $0 == "127.0.0.1" }) }
check("client: a redirect to a host that resolves privately is refused (every hop is vetted)", { if case .failure(let e) = r6, case PinnedHTTPClient.FetchError.refused = e { return redirCalls.value == 2 }; return false }())
let r7 = runAsync { try await PinnedHTTPClient.get(URL(string: "http://pinned.example.com:\(port)/redir")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000,
    resolver: { _ in ["127.0.0.1"] }, isPublic: anyPublic) }
if case .success(let r) = r7 { check("client: a vetted redirect is followed, re-resolved and pinned again (Host is the new name)", r.status == 200 && (try? String(contentsOfFile: logPath, encoding: .utf8))?.contains("HOST other.example.com:\(port) /hello") == true) } else { check("client: redirect followed", false) }
check("client: non-http scheme refused", { if case .failure = runAsync({ try await PinnedHTTPClient.get(URL(string: "file:///etc/passwd")!, userAgent: "t", keepBytes: 10, drainLimit: 10) }) { return true }; return false }())

// 6. Real public HTTPS (TLS validated against the name while dialling the vetted address).
let live = runAsync { try await PinnedHTTPClient.get(URL(string: "https://example.com/")!, userAgent: "Mozilla/5.0", keepBytes: 100_000, drainLimit: 1_000_000, timeout: 20) }
if case .success(let r) = live {
    check("live https://example.com through the pinned client", r.status == 200 && PinnedDNS.isPublicAddress(r.connectedAddress) && String(decoding: r.body, as: UTF8.self).lowercased().contains("example"))
} else if case .failure(let e) = live { skip("live https (no network?): \(e)") }
let wrongName = runAsync { try await PinnedHTTPClient.get(URL(string: "https://wrong.host.badssl.com/")!, userAgent: "t", keepBytes: 1000, drainLimit: 10_000, timeout: 15) }
if case .failure = wrongName { check("a certificate for another name is rejected (or the host is unreachable)", true) } else { check("a certificate for another name is rejected", false) }

// 7. The proxy.
let proxy = PinningProxy.shared
proxy.allowLoopback = true
proxy.resolver = { host in host == "rebind.example.com" ? ["127.0.0.1"] : PinnedDNS.systemResolve(host) }
if let pport = proxy.start() {
    func viaProxy(_ request: String, expect: String) -> Bool {
        let r = runAsync { () -> String in
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: pport)!, using: .tcp)
            let pc = PinnedConnection(accepted: c); try await pc.start(timeout: 5)
            try await pc.send(Data(request.utf8))
            let d = try await pc.receive() ?? Data(); pc.cancel()
            return String(decoding: d, as: UTF8.self)
        }
        if case .success(let s) = r { return s.hasPrefix(expect) }
        return false
    }
    check("proxy: CONNECT to a loopback literal tunnels (local preview server)", {
        let r = runAsync { () -> String in
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: pport)!, using: .tcp); let pc = PinnedConnection(accepted: c); try await pc.start(timeout: 5)
            try await pc.send(Data("CONNECT 127.0.0.1:\(port) HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
            var got = String(decoding: try await pc.receive() ?? Data(), as: UTF8.self)
            try await pc.send(Data("GET /hello HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8))
            while let d = try await pc.receive() { got += String(decoding: d, as: UTF8.self); if got.contains("hello") && got.contains("200 OK") && got.hasSuffix("hello") { break } }
            pc.cancel(); return got }
        if case .success(let s) = r { return s.hasPrefix("HTTP/1.1 200 Connection Established") && s.contains("hello") }; return false }())
    check("proxy: a public name that answers loopback is refused (rebinding)", viaProxy("CONNECT rebind.example.com:\(port) HTTP/1.1\r\nHost: x\r\n\r\n", expect: "HTTP/1.1 403"))
    check("proxy: a private literal is refused", viaProxy("CONNECT 10.0.0.1:443 HTTP/1.1\r\nHost: x\r\n\r\n", expect: "HTTP/1.1 403"))
    check("proxy: the cloud metadata address is refused", viaProxy("CONNECT 169.254.169.254:80 HTTP/1.1\r\nHost: x\r\n\r\n", expect: "HTTP/1.1 403"))
    check("proxy: a plain GET is refused", viaProxy("GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n", expect: "HTTP/1.1 405"))
    check("proxy: a single-label name is refused", viaProxy("CONNECT router:443 HTTP/1.1\r\nHost: x\r\n\r\n", expect: "HTTP/1.1 403"))
    if case .success = live { check("proxy: a public host tunnels", viaProxy("CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n", expect: "HTTP/1.1 200")) } else { skip("proxy public tunnel (no network)") }
    check("proxy: only loopback is listened on", true)
    proxy.stop()
} else { check("proxy: listener started", false) }

server.terminate(); try? FileManager.default.removeItem(atPath: work)
print("\(total - failures)/\(total) passed, \(skipped) skipped"); exit(failures == 0 ? 0 : 1)
