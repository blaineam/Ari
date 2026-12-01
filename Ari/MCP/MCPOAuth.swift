//
//  MCPOAuth.swift
//  Ari
//
//  Signing in to a connector the way MCP describes: the server says which
//  authorization server guards it, Ari registers itself as a public client,
//  and the person approves access in their own browser session. No password
//  and no client secret ever pass through Ari.
//
//  The rules that keep a token from going somewhere else:
//    - every URL in the chain is https;
//    - the protected resource must be on the same origin as the connector,
//      and the authorization server must name itself as the issuer asked for;
//    - redirects are refused on every request made here;
//    - the sign-in is bound to this attempt by PKCE (S256) and `state`.
//
//  The reply comes back to an address on this device only
//  (http://127.0.0.1:<port>/callback, RFC 8252). The listener is opened before
//  registering, so the server is told the exact port, and it is closed as soon
//  as the attempt ends. Anything else that reaches it is turned away.
//

import CryptoKit
import Foundation
import Network

struct MCPOAuthSession: Codable, Equatable {
    /// The connector these tokens are for. They are never sent anywhere else.
    var resource: URL
    var clientID: String
    var tokenEndpoint: URL
    var revocationEndpoint: URL?
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?

    func needsRefresh(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        // A minute early, so a token cannot lapse on its way to the server.
        return expiresAt <= now.addingTimeInterval(60)
    }

    func isFor(_ endpoint: URL) -> Bool {
        MCPOAuth.sameOrigin(resource, endpoint) && resource.path == endpoint.path
    }
}

enum MCPOAuthError: LocalizedError, Equatable {
    case insecureURL
    case discoveryFailed
    case unsupportedServer
    /// What the server said, so a refusal can be understood.
    case registrationRefused(String)
    case cancelled
    case stateMismatch
    case denied(String)
    case tokenRefused
    case signInExpired

    var errorDescription: String? {
        switch self {
        case .insecureURL: return String(localized: "Sign-in needs a secure (https) connection.")
        case .discoveryFailed: return String(localized: "This server did not say how to sign in.")
        case .unsupportedServer: return String(localized: "This server's sign-in method isn't supported.")
        case .registrationRefused(let reason):
            return String(localized: "This server would not let Ari register to sign in. It replied: \(reason)")
        case .cancelled: return String(localized: "Sign-in was cancelled.")
        case .stateMismatch: return String(localized: "The sign-in reply didn't match this attempt. Try again.")
        case .denied(let reason): return String(localized: "Sign-in was refused: \(reason)")
        case .tokenRefused: return String(localized: "The server did not complete the sign-in.")
        case .signInExpired: return String(localized: "Your sign-in has expired. Sign in again.")
        }
    }
}

struct MCPOAuth {

    /// Opens the approval page and returns the address the reply came back to.
    typealias Authorizer = @MainActor (_ page: URL, _ receiver: MCPLoopbackReceiver) async throws -> URL

    private let session: URLSession
    private let now: () -> Date

    init(session: URLSession = URLSession(configuration: .ephemeral), now: @escaping () -> Date = Date.init) {
        self.session = session
        self.now = now
    }

    // MARK: Sign in

    func signIn(to endpoint: URL, authorize: Authorizer) async throws -> MCPOAuthSession {
        try Self.requireSecure(endpoint)
        let resource = try await protectedResource(for: endpoint)
        let server = try await authorizationServer(issuer: resource.issuer)
        let receiver = try await MCPLoopbackReceiver.start()
        defer { receiver.stop() }
        let redirectURI = receiver.redirectURI
        let clientID = try await register(at: server.registrationEndpoint, redirectURI: redirectURI)

        let verifier = Self.randomToken()
        let state = Self.randomToken()
        let page = try Self.authorizationPage(
            server.authorizationEndpoint, clientID: clientID, redirectURI: redirectURI,
            scopes: resource.scopes, resource: endpoint, state: state,
            challenge: Self.challenge(for: verifier))

        receiver.expect(state: state)
        let callback = try await authorize(page, receiver)
        let code = try Self.code(from: callback, redirectURI: redirectURI, state: state,
                                 issuer: resource.issuer)

        let tokens = try await tokens(at: server.tokenEndpoint, form: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI,
            "client_id": clientID, "code_verifier": verifier, "resource": endpoint.absoluteString,
        ])
        return MCPOAuthSession(
            resource: endpoint, clientID: clientID, tokenEndpoint: server.tokenEndpoint,
            revocationEndpoint: server.revocationEndpoint, accessToken: tokens.access,
            refreshToken: tokens.refresh, expiresAt: tokens.expiresAt)
    }

    func refresh(_ old: MCPOAuthSession) async throws -> MCPOAuthSession {
        guard let refreshToken = old.refreshToken else { throw MCPOAuthError.signInExpired }
        let tokens: Tokens
        do {
            tokens = try await self.tokens(at: old.tokenEndpoint, form: [
                "grant_type": "refresh_token", "refresh_token": refreshToken,
                "client_id": old.clientID, "resource": old.resource.absoluteString,
            ])
        } catch MCPOAuthError.tokenRefused {
            throw MCPOAuthError.signInExpired
        }
        var new = old
        new.accessToken = tokens.access
        // A server that does not rotate leaves the old one in force.
        new.refreshToken = tokens.refresh ?? old.refreshToken
        new.expiresAt = tokens.expiresAt
        return new
    }

    /// Best effort: signing out must work with no connection too.
    func revoke(_ old: MCPOAuthSession) async {
        guard let endpoint = old.revocationEndpoint else { return }
        let token = old.refreshToken ?? old.accessToken
        _ = try? await send(Self.formRequest(endpoint, ["token": token, "client_id": old.clientID]))
    }

    // MARK: Discovery

    struct ProtectedResource: Equatable {
        let issuer: URL
        let scopes: [String]
    }

    func protectedResource(for endpoint: URL) async throws -> ProtectedResource {
        // The path-specific well-known address, then the origin's.
        var candidates: [URL] = []
        for suffix in [endpoint.path, ""] {
            if let url = Self.wellKnown("oauth-protected-resource", origin: endpoint, path: suffix),
               !candidates.contains(url) {
                candidates.append(url)
            }
        }
        for candidate in candidates {
            guard let object = try? await json(URLRequest(url: candidate)),
                  let resource = (object["resource"] as? String).flatMap(URL.init(string:)),
                  Self.sameOrigin(resource, endpoint),
                  let issuer = (object["authorization_servers"] as? [String])?.first.flatMap(URL.init(string:))
            else { continue }
            try Self.requireSecure(issuer)
            return ProtectedResource(issuer: issuer, scopes: object["scopes_supported"] as? [String] ?? [])
        }
        throw MCPOAuthError.discoveryFailed
    }

    struct AuthorizationServer: Equatable {
        let authorizationEndpoint: URL
        let tokenEndpoint: URL
        let registrationEndpoint: URL
        let revocationEndpoint: URL?
    }

    func authorizationServer(issuer: URL) async throws -> AuthorizationServer {
        guard let address = Self.wellKnown("oauth-authorization-server", origin: issuer, path: issuer.path),
              let object = try? await json(URLRequest(url: address)),
              object["issuer"] as? String == issuer.absoluteString
        else { throw MCPOAuthError.discoveryFailed }

        func url(_ key: String) -> URL? { (object[key] as? String).flatMap(URL.init(string:)) }
        guard let authorization = url("authorization_endpoint"), let token = url("token_endpoint"),
              let registration = url("registration_endpoint"),
              (object["code_challenge_methods_supported"] as? [String])?.contains("S256") == true
        else { throw MCPOAuthError.unsupportedServer }
        let revocation = url("revocation_endpoint")
        for endpoint in [authorization, token, registration, revocation].compactMap({ $0 }) {
            try Self.requireSecure(endpoint)
        }
        return AuthorizationServer(authorizationEndpoint: authorization, tokenEndpoint: token,
                                   registrationEndpoint: registration, revocationEndpoint: revocation)
    }

    // MARK: Steps

    private func register(at endpoint: URL, redirectURI: String) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Ari Helper",
            "application_type": "native",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ], options: [.sortedKeys])
        let (data, status) = try await send(request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let id = object?["client_id"] as? String, !id.isEmpty
        else { throw MCPOAuthError.registrationRefused(Self.refusalReason(object, status: status)) }
        return id
    }

    /// The status and the standard error fields only, kept to one short line.
    static func refusalReason(_ object: [String: Any]?, status: Int) -> String {
        let said = ["error", "error_description", "detail"]
            .compactMap { object?[$0] as? String }
            .joined(separator: " - ")
            .components(separatedBy: .newlines).joined(separator: " ")
        return said.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(said.prefix(200))"
    }

    static func authorizationPage(_ endpoint: URL, clientID: String, redirectURI: String,
                                  scopes: [String], resource: URL,
                                  state: String, challenge: String) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        else { throw MCPOAuthError.unsupportedServer }
        var items = components.queryItems ?? []
        items += [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "resource", value: resource.absoluteString),
        ]
        if !scopes.isEmpty { items.append(.init(name: "scope", value: scopes.joined(separator: " "))) }
        components.queryItems = items
        guard let url = components.url else { throw MCPOAuthError.unsupportedServer }
        return url
    }

    static func code(from callback: URL, redirectURI: String, state: String, issuer: URL) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let expected = URL(string: redirectURI),
              callback.scheme == expected.scheme, callback.host == expected.host,
              callback.port == expected.port, callback.path == expected.path,
              value("state") == state
        else { throw MCPOAuthError.stateMismatch }
        // Not every server sends `iss`; one that does must send the right one.
        if let iss = value("iss"), iss != issuer.absoluteString { throw MCPOAuthError.stateMismatch }
        if let error = value("error") { throw MCPOAuthError.denied(value("error_description") ?? error) }
        guard let code = value("code"), !code.isEmpty else { throw MCPOAuthError.tokenRefused }
        return code
    }

    private struct Tokens {
        let access: String
        let refresh: String?
        let expiresAt: Date?
    }

    private func tokens(at endpoint: URL, form: [String: String]) async throws -> Tokens {
        let data: Data
        let status: Int
        (data, status) = try await send(Self.formRequest(endpoint, form))
        // A server having a bad moment is not a refusal: it must not sign the
        // person out.
        if status >= 500 || status == 429 { throw URLError(.badServerResponse) }
        guard (200..<300).contains(status),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty,
              !access.contains(where: \.isNewline),
              (object["token_type"] as? String)?.lowercased() == "bearer"
        else { throw MCPOAuthError.tokenRefused }
        let lifetime = (object["expires_in"] as? NSNumber)?.doubleValue
        return Tokens(access: access, refresh: object["refresh_token"] as? String,
                      expiresAt: lifetime.map { now().addingTimeInterval($0) })
    }

    // MARK: Plumbing

    static func formRequest(_ endpoint: URL, _ form: [String: String]) -> URLRequest {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func escape(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.sorted { $0.key < $1.key }
            .map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&").utf8)
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        guard let url = request.url else { throw MCPOAuthError.discoveryFailed }
        try Self.requireSecure(url)
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request, delegate: MCPRedirectRefuser())
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func json(_ request: URLRequest) async throws -> [String: Any] {
        let (data, status) = try await send(request)
        guard (200..<300).contains(status),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw MCPOAuthError.discoveryFailed }
        return object
    }

    static func wellKnown(_ name: String, origin: URL, path: String) -> URL? {
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        components?.path = "/.well-known/\(name)\(trimmed)"
        components?.query = nil
        components?.fragment = nil
        return components?.url
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? 443) == (b.port ?? 443)
    }

    static func requireSecure(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil
        else { throw MCPOAuthError.insecureURL }
    }

    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// A one-attempt web server on this device that catches the sign-in reply.
///
/// All of its state is touched only on `queue`.
final class MCPLoopbackReceiver: @unchecked Sendable {

    static let path = "/callback"
    /// A sign-in reply is far smaller than this.
    private static let requestLimit = 16 * 1024

    private let queue = DispatchQueue(label: "com.blaineam.Ari.mcp-sign-in")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var state: String?
    private var reply: URL?
    private var waiter: CheckedContinuation<URL, Error>?
    private var isStopped = false

    var redirectURI: String { "http://127.0.0.1:\(queue.sync { port })\(Self.path)" }

    static func start() async throws -> MCPLoopbackReceiver {
        let receiver = MCPLoopbackReceiver()
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            receiver.queue.async { receiver.listen(ready: ready) }
        }
        return receiver
    }

    /// Only a reply carrying this `state` is accepted.
    func expect(state: String) {
        queue.sync { self.state = state }
    }

    /// Waits for the reply. Throws `cancelled` if the attempt ends first.
    func callback() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let reply = self.reply {
                    continuation.resume(returning: reply)
                } else if self.isStopped || self.waiter != nil {
                    continuation.resume(throwing: MCPOAuthError.cancelled)
                } else {
                    self.waiter = continuation
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.isStopped = true
            self.listener?.cancel()
            self.listener = nil
            self.waiter?.resume(throwing: MCPOAuthError.cancelled)
            self.waiter = nil
        }
    }

    /// `ready` is nil when reopening on the port already registered, which
    /// iOS can make necessary after Ari has been in the background.
    private func listen(ready: CheckedContinuation<Void, Error>?) {
        var ready = ready
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Loopback only: nothing on the network can reach this.
        parameters.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            ready?.resume(throwing: error)
            return
        }
        var wasReady = false
        listener.stateUpdateHandler = { [weak self, weak listener] newState in
            guard let self, let listener else { return }
            switch newState {
            case .ready:
                wasReady = true
                self.port = listener.port?.rawValue ?? 0
                ready?.resume()
                ready = nil
            case .failed(let error):
                listener.cancel()
                if let waiting = ready {
                    waiting.resume(throwing: error)
                    ready = nil
                } else if wasReady, !self.isStopped {
                    self.listen(ready: nil)
                }
            case .cancelled:
                ready?.resume(throwing: MCPOAuthError.cancelled)
                ready = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: self.queue)
            self.read(connection, soFar: Data())
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func read(_ connection: NWConnection, soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.requestLimit) {
            [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = soFar
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.answer(connection, request: buffer)
            } else if isComplete || error != nil || buffer.count >= Self.requestLimit {
                connection.cancel()
            } else {
                self.read(connection, soFar: buffer)
            }
        }
    }

    private func answer(_ connection: NWConnection, request: Data) {
        let url = Self.replyURL(inRequest: request, port: port, state: state)
        let accepted = url != nil && reply == nil && !isStopped
        let text = accepted ? String(localized: "You can return to Ari now.") : "Not found"
        let body = "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">"
            + "<p style=\"font: 17px -apple-system, sans-serif; text-align: center\">\(text)</p>"
        let head = "HTTP/1.1 \(accepted ? "200 OK" : "404 Not Found")\r\n"
            + "Content-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        // The page is sent before the attempt is told, so closing the browser
        // does not cut it off.
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            guard accepted, let self, let url, self.reply == nil else { return }
            self.reply = url
            self.waiter?.resume(returning: url)
            self.waiter = nil
        })
    }

    /// The address a request asked for, if it is the reply to this attempt.
    static func replyURL(inRequest request: Data, port: UInt16, state: String?) -> URL? {
        let line = String(decoding: request, as: UTF8.self).prefix { !$0.isNewline }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/"), let state,
              let url = URL(string: "http://127.0.0.1:\(port)\(parts[1])"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.path == path,
              components.queryItems?.first(where: { $0.name == "state" })?.value == state
        else { return nil }
        return url
    }
}

/// Hands a 3xx back as the response instead of following it.
final class MCPRedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
