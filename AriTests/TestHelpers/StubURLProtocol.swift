//
//  StubURLProtocol.swift
//  AriTests
//
//  A URLProtocol that answers from a handler and records every request, so
//  network clients can be exercised with no network. Install it on a
//  URLSessionConfiguration via `StubURLProtocol.configuration()`.
//

import Foundation

final class StubURLProtocol: URLProtocol {
    struct Recorded {
        let request: URLRequest
        let body: Data
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
    }

    /// (status, headers, body) for each request. Set per test.
    nonisolated(unsafe) static var handler: ((URLRequest, Data) throws -> (Int, [String: String], Data))?
    nonisolated(unsafe) private static var _recorded: [Recorded] = []
    private static let lock = NSLock()

    static var recorded: [Recorded] { lock.withLock { _recorded } }
    static func reset() {
        lock.withLock { _recorded = [] }
        handler = nil
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.bodyData(of: request)
        Self.lock.withLock { Self._recorded.append(Recorded(request: request, body: body)) }
        do {
            guard let handler = Self.handler else { throw URLError(.notConnectedToInternet) }
            let (status, headers, data) = try handler(request, body)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    /// URLSession moves httpBody into a stream before the protocol sees it.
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
