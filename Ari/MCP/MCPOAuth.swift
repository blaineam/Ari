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

import CryptoKit
import Foundation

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
    case registrationRefused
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
        case .registrationRefused: return String(localized: "This server would not let Ari register to sign in.")
        case .cancelled: return String(localized: "Sign-in was cancelled.")
        case .stateMismatch: return String(localized: "The sign-in reply didn't match this attempt. Try again.")
        case .denied(let reason): return String(localized: "Sign-in was refused: \(reason)")
        case .tokenRefused: return String(localized: "The server did not complete the sign-in.")
        case .signInExpired: return String(localized: "Your sign-in has expired. Sign in again.")
        }
    }
}

struct MCPOAuth {

    /// Opens the approval page and returns the URL the browser came back with.
    typealias Authorizer = @MainActor (_ page: URL, _ callbackScheme: String) async throws -> URL

    static let callbackScheme = "ari"
    static let redirectURI = "ari://oauth/mcp"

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
        let clientID = try await register(at: server.registrationEndpoint)

        let verifier = Self.randomToken()
        let state = Self.randomToken()
        let page = try Self.authorizationPage(
            server.authorizationEndpoint, clientID: clientID, scopes: resource.scopes,
            resource: endpoint, state: state, challenge: Self.challenge(for: verifier))

        let callback = try await authorize(page, Self.callbackScheme)
        let code = try Self.code(from: callback, state: state, issuer: resource.issuer)

        let tokens = try await tokens(at: server.tokenEndpoint, form: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirectURI,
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

    private func register(at endpoint: URL) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Ari Helper",
            "redirect_uris": [Self.redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ], options: [.sortedKeys])
        guard let object = try? await json(request), let id = object["client_id"] as? String, !id.isEmpty
        else { throw MCPOAuthError.registrationRefused }
        return id
    }

    static func authorizationPage(_ endpoint: URL, clientID: String, scopes: [String], resource: URL,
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

    static func code(from callback: URL, state: String, issuer: URL) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard callback.scheme == callbackScheme, callback.host == "oauth", callback.path == "/mcp",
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

/// Hands a 3xx back as the response instead of following it.
final class MCPRedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
