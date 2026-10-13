//
//  ProviderStub.swift
//  AriTests
//
//  A URLProtocol for the provider-client tests that StubURLProtocol is too
//  simple for: it answers a QUEUE of responses in order (create → poll → poll
//  → download for the video jobs), can route by URL, and delivers each body in
//  small chunks so stream parsers see events split across reads exactly as
//  they would off a real socket. Every request is recorded with its body.
//
//  Install with `ProviderStub.install()` — it points PinnedSession,
//  UnpinnedSession and the Draw Things transport at this protocol — and undo
//  with `ProviderStub.uninstall()` in tearDown.
//

import Foundation
@testable import Ari

final class ProviderStub: URLProtocol {
    struct Reply {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data()
        /// Fail the request with this error instead of answering.
        var error: Error?

        static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: try! JSONSerialization.data(withJSONObject: object))
        }
        static func text(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: Data(text.utf8))
        }
        static func data(_ data: Data, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: data)
        }
        static func failure(_ error: Error) -> Reply { Reply(error: error) }
    }

    struct Recorded {
        let request: URLRequest
        let body: Data
        var url: String { request.url?.absoluteString ?? "" }
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
        var text: String { String(decoding: body, as: UTF8.self) }
        func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queue: [Reply] = []
    nonisolated(unsafe) private static var routes: [(match: (URLRequest) -> Bool, reply: (URLRequest, Data) -> Reply)] = []
    nonisolated(unsafe) private static var _recorded: [Recorded] = []
    /// Bytes per `didLoad` call. Small by default so SSE/NDJSON/event-stream
    /// parsers have to stitch events back together across reads.
    nonisolated(unsafe) static var chunkSize = 7
    /// When set, only requests whose body contains this text are answered or
    /// recorded; anything else fails at once without touching the queue. The
    /// test host is the live app, and its own background work (title
    /// generation, refreshes) can otherwise take a reply meant for the test.
    nonisolated(unsafe) static var requiredBodyMarker: String?

    static var recorded: [Recorded] { lock.withLock { _recorded } }
    static var last: Recorded? { recorded.last }

    /// Replies served in order to requests no route claims.
    static func enqueue(_ replies: Reply...) { lock.withLock { queue.append(contentsOf: replies) } }

    /// A reply for every request whose URL contains `fragment` (checked before the queue).
    static func route(_ fragment: String, _ reply: @escaping (URLRequest, Data) -> Reply) {
        lock.withLock {
            routes.append(({ $0.url?.absoluteString.contains(fragment) == true }, reply))
        }
    }

    static func reset() {
        lock.withLock {
            queue = []
            routes = []
            _recorded = []
        }
        chunkSize = 7
        requiredBodyMarker = nil
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderStub.self]
        return URLSession(configuration: config)
    }

    static func install() {
        reset()
        PinnedSession.testOverride = session()
        UnpinnedSession.testOverride = session()
        DrawThingsGRPCClientV2.testProtocolClasses = [ProviderStub.self]
        CloudModelClient.videoPollIntervalNanoseconds = 0
    }

    static func uninstall() {
        PinnedSession.testOverride = nil
        UnpinnedSession.testOverride = nil
        DrawThingsGRPCClientV2.testProtocolClasses = nil
        CloudModelClient.videoPollIntervalNanoseconds = 10_000_000_000
        reset()
    }

    // MARK: URLProtocol

    /// File URLs (a generated picture handed over as a temp file) are read from disk by the
    /// session itself; only network requests are stubbed.
    override class func canInit(with request: URLRequest) -> Bool { request.url?.isFileURL != true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.bodyData(of: request)
        if let marker = Self.requiredBodyMarker, !String(decoding: body, as: UTF8.self).contains(marker) {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let reply: Reply = Self.lock.withLock {
            Self._recorded.append(Recorded(request: request, body: body))
            if let route = Self.routes.first(where: { $0.match(request) }) {
                return route.reply(request, body)
            }
            if !Self.queue.isEmpty { return Self.queue.removeFirst() }
            return Reply(error: URLError(.notConnectedToInternet))
        }
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        let size = max(1, Self.chunkSize)
        while offset < reply.body.count {
            let end = min(offset + size, reply.body.count)
            client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

/// UserDefaults keys a test changes, restored afterwards.
struct SavedDefaults {
    private var saved: [String: Any] = [:]
    private let keys: [String]

    init(_ keys: [String]) {
        self.keys = keys
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) { saved[key] = value }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func restore() {
        for key in keys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }
}
