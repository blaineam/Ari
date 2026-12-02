//
//  SunoSoundboardTests.swift
//  AriTests
//
//  Connecting Suno hands Ari a token that can spend the person's credits, so
//  these are mostly about where that token may go and when it must not be used.
//  Suno is a stub, the browser is a closure and the sign-in lives in memory.
//

import XCTest
import ElevenLabsVoice
#if canImport(UIKit)
import SwiftUI
import UIKit
import WebKit
#endif
@testable import Ari

private final class SunoStubProtocol: URLProtocol {
    struct Reply {
        var status = 200
        var type = "application/json"
        var body = ""
        var headers: [String: String] = [:]
    }
    /// Answers by request; every request is recorded.
    nonisolated(unsafe) static var answer: (URLRequest, String) -> Reply = { _, _ in Reply(status: 404) }
    nonisolated(unsafe) static var seen: [(request: URLRequest, body: String)] = []
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        let body = String(decoding: data, as: UTF8.self)
        Self.lock.lock()
        Self.seen.append((request, body))
        let reply = Self.answer(request, body)
        Self.lock.unlock()
        var headers = reply.headers
        headers["Content-Type"] = reply.type
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SunoStubProtocol.self]
        return configuration
    }
}

private final class MemorySessionStore: SunoSessionStoring {
    var session: MCPOAuthSession?
    var loads = 0
    func load() -> MCPOAuthSession? { loads += 1; return session }
    func save(_ new: MCPOAuthSession) -> Bool { session = new; return true }
    func delete() { session = nil }
}

private let sunoEndpoint = SunoAccount.endpoint
private let issuer = "https://auth.example.test/oauth"

private func discoveryReply(_ request: URLRequest, resource: String = "https://api.suno.com/mcp",
                            statedIssuer: String = issuer,
                            tokenEndpoint: String = "https://auth.example.test/oauth/token/")
    -> SunoStubProtocol.Reply? {
    let path = request.url!.path
    if path.hasPrefix("/.well-known/oauth-protected-resource") {
        return .init(body: """
        {"resource":"\(resource)","authorization_servers":["\(issuer)"],"scopes_supported":["a","b"]}
        """)
    }
    if path.hasPrefix("/.well-known/oauth-authorization-server") {
        return .init(body: """
        {"issuer":"\(statedIssuer)","authorization_endpoint":"https://auth.example.test/oauth/authorize/",
        "token_endpoint":"\(tokenEndpoint)","registration_endpoint":"https://auth.example.test/oauth/register/",
        "revocation_endpoint":"https://auth.example.test/oauth/revoke/","code_challenge_methods_supported":["S256"]}
        """)
    }
    // `URL.path` drops a trailing slash, and Suno's endpoints end in one.
    if request.url!.absoluteString.hasSuffix("/register/") {
        return .init(status: 201, body: #"{"client_id":"ari-client"}"#)
    }
    return nil
}

private func tokenReply(_ access: String, refresh: String? = nil) -> SunoStubProtocol.Reply {
    let extra = refresh.map { #","refresh_token":"\#($0)""# } ?? ""
    return .init(body: #"{"access_token":"\#(access)","token_type":"Bearer","expires_in":3600\#(extra)}"#)
}

final class MCPOAuthTests: XCTestCase {

    override func setUp() {
        SunoStubProtocol.seen = []
        SunoStubProtocol.answer = { request, _ in
            discoveryReply(request) ?? tokenReply("access-1", refresh: "refresh-1")
        }
    }

    private func oauth() -> MCPOAuth {
        MCPOAuth(session: URLSession(configuration: SunoStubProtocol.configuration()))
    }

    private static func query(_ page: URL, _ name: String) -> String {
        URLComponents(url: page, resolvingAgainstBaseURL: false)!
            .queryItems!.first { $0.name == name }!.value!
    }

    private static func approve(_ page: URL, extra: String = "") -> URL {
        URL(string: "\(query(page, "redirect_uri"))?code=the-code&state=\(query(page, "state"))\(extra)")!
    }

    /// What the browser does: asks the receiver for an address.
    private static func visit(_ address: String) async throws -> Int {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(from: URL(string: address)!)
        return (response as! HTTPURLResponse).statusCode
    }

    private func assertFails(_ expected: MCPOAuthError, file: StaticString = #filePath, line: UInt = #line,
                             _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? MCPOAuthError, expected, file: file, line: line)
        }
    }

    func testSignInUsesPKCEAndReturnsTokensBoundToTheConnector() async throws {
        var opened: URL?
        let session = try await oauth().signIn(to: sunoEndpoint) { page, receiver in
            XCTAssertEqual(Self.query(page, "redirect_uri"), receiver.redirectURI)
            opened = page
            return Self.approve(page)
        }
        XCTAssertEqual(session.accessToken, "access-1")
        XCTAssertEqual(session.refreshToken, "refresh-1")
        XCTAssertTrue(session.isFor(sunoEndpoint))
        XCTAssertFalse(session.isFor(URL(string: "https://evil.example/mcp")!))

        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: try XCTUnwrap(opened), resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["scope"], "a b")
        XCTAssertEqual(items["resource"], sunoEndpoint.absoluteString)
        let redirect = try XCTUnwrap(URL(string: items["redirect_uri"] ?? ""))
        XCTAssertEqual(redirect.scheme, "http")
        XCTAssertEqual(redirect.host, "127.0.0.1")
        XCTAssertEqual(redirect.path, "/callback")
        XCTAssertGreaterThan(redirect.port ?? 0, 0)
        let registration = try XCTUnwrap(SunoStubProtocol.seen.first {
            $0.request.url!.absoluteString.hasSuffix("/register/")
        })
        let registered = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(registration.body.utf8)) as? [String: Any])
        XCTAssertEqual(registered["redirect_uris"] as? [String], [redirect.absoluteString],
                       "the exact port is registered")
        let exchange = try XCTUnwrap(SunoStubProtocol.seen.last)
        XCTAssertEqual(exchange.request.url?.absoluteString, "https://auth.example.test/oauth/token/",
                       "the server's address is used exactly, slash and all")
        let verifier = try XCTUnwrap(exchange.body.components(separatedBy: "&")
            .first { $0.hasPrefix("code_verifier=") }?.dropFirst("code_verifier=".count))
        XCTAssertEqual(MCPOAuth.challenge(for: String(verifier)), items["code_challenge"])
        XCTAssertFalse(exchange.body.contains("client_secret"))
        XCTAssertTrue(exchange.body.contains("grant_type=authorization_code"))
    }

    func testTheKnownPKCEExample() {
        // RFC 7636 appendix B.
        XCTAssertEqual(MCPOAuth.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testAReplyForAnotherAttemptOrIssuerIsRejected() async {
        await assertFails(.stateMismatch) {
            _ = try await self.oauth().signIn(to: sunoEndpoint) { _, receiver in
                URL(string: "\(receiver.redirectURI)?code=x&state=someone-elses")!
            }
        }
        await assertFails(.stateMismatch) {
            _ = try await self.oauth().signIn(to: sunoEndpoint) { page, _ in
                Self.approve(page, extra: "&iss=https://evil.example")
            }
        }
        // The exchange is a form ("grant_type="); registration is JSON that
        // lists "grant_types", so the "=" is what tells them apart.
        XCTAssertFalse(SunoStubProtocol.seen.contains { $0.body.contains("grant_type=") })
    }

    func testARefusalIsReportedAndNothingIsExchanged() async {
        await assertFails(.denied("access_denied")) {
            _ = try await self.oauth().signIn(to: sunoEndpoint) { page, _ in
                Self.approve(page, extra: "&error=access_denied")
            }
        }
    }

    func testTheReceiverTakesOnlyThisAttemptsReplyThenCloses() async throws {
        var address = ""
        _ = try await oauth().signIn(to: sunoEndpoint) { page, receiver in
            address = receiver.redirectURI
            let state = Self.query(page, "state")
            let root = address.replacingOccurrences(of: "/callback", with: "")
            let strayState = try await Self.visit("\(address)?code=planted&state=someone-elses")
            let strayPath = try await Self.visit("\(root)/elsewhere?state=\(state)")
            XCTAssertEqual(strayState, 404)
            XCTAssertEqual(strayPath, 404)
            let real = try await Self.visit("\(address)?code=the-code&state=\(state)")
            XCTAssertEqual(real, 200)
            return try await receiver.callback()
        }
        XCTAssertTrue(SunoStubProtocol.seen.last?.body.contains("code=the-code") == true)
        try await Task.sleep(for: .milliseconds(300))
        do {
            _ = try await Self.visit(address)
            XCTFail("nothing should be listening after the attempt")
        } catch {}
    }

    func testClosingTheSheetEndsTheWait() async {
        await assertFails(.cancelled) {
            _ = try await self.oauth().signIn(to: sunoEndpoint) { _, receiver in
                _ = Task {
                    try await Task.sleep(for: .milliseconds(100))
                    receiver.stop()
                }
                return try await receiver.callback()
            }
        }
    }

    func testARefusedRegistrationSaysWhatTheServerSaid() async {
        SunoStubProtocol.answer = { request, _ in
            if request.url!.absoluteString.hasSuffix("/register/") {
                return .init(status: 400, body: #"{"error":"invalid_redirect_uri","error_description":"Not allowed"}"#)
            }
            return discoveryReply(request) ?? .init(status: 404)
        }
        await assertFails(.registrationRefused("HTTP 400: invalid_redirect_uri - Not allowed")) {
            _ = try await self.oauth().signIn(to: sunoEndpoint) { page, _ in page }
        }
        XCTAssertEqual(MCPOAuth.refusalReason(nil, status: 403), "HTTP 403")
    }

    func testAResourceOrIssuerThatIsSomeoneElseIsNotTrusted() async {
        SunoStubProtocol.answer = { request, _ in
            discoveryReply(request, resource: "https://evil.example/mcp") ?? .init(status: 404)
        }
        await assertFails(.discoveryFailed) { _ = try await self.oauth().protectedResource(for: sunoEndpoint) }
        SunoStubProtocol.answer = { request, _ in
            discoveryReply(request, statedIssuer: "https://evil.example") ?? .init(status: 404)
        }
        await assertFails(.discoveryFailed) {
            _ = try await self.oauth().authorizationServer(issuer: URL(string: issuer)!)
        }
    }

    func testPlainHTTPIsRefused() async {
        SunoStubProtocol.answer = { request, _ in
            discoveryReply(request, tokenEndpoint: "http://auth.example.test/token") ?? .init(status: 404)
        }
        await assertFails(.insecureURL) {
            _ = try await self.oauth().authorizationServer(issuer: URL(string: issuer)!)
        }
        await assertFails(.insecureURL) {
            _ = try await self.oauth().signIn(to: URL(string: "http://api.suno.com/mcp")!) { page, _ in page }
        }
    }

    private var oldSession: MCPOAuthSession {
        MCPOAuthSession(resource: sunoEndpoint, clientID: "ari-client",
                        tokenEndpoint: URL(string: "https://auth.example.test/oauth/token/")!,
                        revocationEndpoint: nil, accessToken: "old", refreshToken: "refresh-1",
                        expiresAt: Date(timeIntervalSinceNow: -10))
    }

    func testRefreshKeepsTheOldRefreshTokenWhenNoneIsReturned() async throws {
        SunoStubProtocol.answer = { _, _ in tokenReply("access-2") }
        XCTAssertTrue(oldSession.needsRefresh())
        let new = try await oauth().refresh(oldSession)
        XCTAssertEqual(new.accessToken, "access-2")
        XCTAssertEqual(new.refreshToken, "refresh-1")
        XCTAssertFalse(new.needsRefresh())
    }

    func testARefusedRefreshExpiresTheSignInButAServerErrorDoesNot() async {
        SunoStubProtocol.answer = { _, _ in .init(status: 400, body: #"{"error":"invalid_grant"}"#) }
        await assertFails(.signInExpired) { _ = try await self.oauth().refresh(self.oldSession) }
        SunoStubProtocol.answer = { _, _ in .init(status: 503) }
        do {
            _ = try await oauth().refresh(oldSession)
            XCTFail("should throw")
        } catch {
            XCTAssertNil(error as? MCPOAuthError, "an outage must not sign the person out")
        }
    }
}

@MainActor
final class SunoAccountTests: XCTestCase {

    private var store: MemorySessionStore!
    private var fortress = false

    override func setUp() async throws {
        store = MemorySessionStore()
        fortress = false
        SunoStubProtocol.seen = []
        SunoStubProtocol.answer = { _, _ in tokenReply("access-2", refresh: "refresh-2") }
    }

    private func account() -> SunoAccount {
        SunoAccount(environment: .init(
            store: store,
            oauth: MCPOAuth(session: URLSession(configuration: SunoStubProtocol.configuration())),
            authorize: { _, _ in throw MCPOAuthError.cancelled },
            isFortressEnabled: { [unowned self] in self.fortress },
            makeClient: { MCPClient(config: $0, urlSessionConfiguration: SunoStubProtocol.configuration(),
                                    tokenProvider: $1) }))
    }

    private func signedIn(expired: Bool = false) {
        store.session = MCPOAuthSession(
            resource: sunoEndpoint, clientID: "c",
            tokenEndpoint: URL(string: "https://auth.example.test/oauth/token/")!,
            revocationEndpoint: URL(string: "https://auth.example.test/oauth/revoke/")!,
            accessToken: "access-1", refreshToken: "refresh-1",
            expiresAt: Date(timeIntervalSinceNow: expired ? -10 : 3600))
    }

    func testFortressModeBlocksSignInTokensAndConnecting() async {
        signedIn()
        fortress = true
        let suno = account()
        await suno.signIn()
        XCTAssertEqual(suno.problem, SunoAccount.Failure.fortressMode.errorDescription)
        do { _ = try await suno.accessToken(forceRefresh: false); XCTFail("token") } catch {}
        do { _ = try await suno.connectedClient(); XCTFail("client") } catch {}
        XCTAssertTrue(SunoStubProtocol.seen.isEmpty, "nothing may leave the device")
    }

    func testDisconnectForgetsTheSignInEvenInFortressModeWithoutContactingSuno() async {
        signedIn()
        fortress = true
        await account().signOut()
        XCTAssertNil(store.session)
        XCTAssertTrue(SunoStubProtocol.seen.isEmpty)
    }

    func testAnExpiringTokenIsRefreshedAndSaved() async throws {
        signedIn(expired: true)
        let token = try await account().accessToken(forceRefresh: false)
        XCTAssertEqual(token, "access-2")
        XCTAssertEqual(store.session?.refreshToken, "refresh-2")
    }

    func testARefusedRefreshSignsOut() async {
        signedIn(expired: true)
        SunoStubProtocol.answer = { _, _ in .init(status: 400) }
        let suno = account()
        do { _ = try await suno.accessToken(forceRefresh: false); XCTFail("should throw") } catch {}
        XCTAssertNil(store.session)
        XCTAssertFalse(suno.isSignedIn)
    }

    func testCancellingSignInIsNotAnError() async {
        SunoStubProtocol.answer = { request, _ in discoveryReply(request) ?? .init(status: 404) }
        let suno = account()
        await suno.signIn()
        XCTAssertNil(suno.problem)
        XCTAssertFalse(suno.isSignedIn)
    }

    func testARefusedTokenIsRefreshedOnceAndTheStreamedReplyIsRead() async throws {
        signedIn()
        SunoStubProtocol.answer = { request, body in
            if request.url!.host == "auth.example.test" { return tokenReply("access-2") }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1" {
                return .init(status: 401)
            }
            if body.contains("notifications/") { return .init(status: 202) }
            let id = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["id"] as? Int ?? 0
            let result = body.contains("tools\\/list") || body.contains("tools/list")
                ? #"{"tools":[{"name":"make_song","description":"Makes a song","inputSchema":{"type":"object","properties":{"prompt":{"type":"string"}},"required":["prompt"]}}]}"#
                : #"{"serverInfo":{"name":"stub","version":"1"},"capabilities":{"tools":{}}}"#
            return .init(type: "text/event-stream",
                         body: "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}\r\n\r\n")
        }
        let details = try await account().toolDescription()
        XCTAssertTrue(details.contains("make_song: Makes a song"))
        XCTAssertTrue(details.contains("prompt*: string"))
        XCTAssertFalse(details.contains("access-"), "no token in what can be copied")
        XCTAssertEqual(SunoStubProtocol.seen.filter { $0.request.url!.host == "auth.example.test" }.count, 1)
    }

    func testTheReplyFormatCarriesNoValues() {
        let song = #"{"items":[{"id":"6f1c2d3e-aaaa-bbbb-cccc-1234567890ab","title":"My Secret Song","status":"complete","play_count":3,"liked":false,"audio_url":"https://cdn.example.test/jane_doe/6f1c2d3e.mp3?sig=abc123","metadata":{"lyrics":"private words"},"6f1c2d3e-aaaa":1}],"next_cursor":null}"#
        let result = MCPToolResult(content: [.text(song), .text("Hello Jane")], isError: false)
        let report = SunoReplyShape.describe(result)
        for secret in ["6f1c2d3e", "Secret", "private words", "jane_doe", "abc123", "Jane"] {
            XCTAssertFalse(report.contains(secret), "\(secret) leaked: \(report)")
        }
        XCTAssertTrue(report.contains("audio_url: url https://cdn.example.test/…/….mp3?…"), report)
        XCTAssertTrue(report.contains(#"status: "complete""#), report)
        XCTAssertTrue(report.contains("play_count: number"), report)
        XCTAssertTrue(report.contains("liked: bool"), report)
        XCTAssertTrue(report.contains("next_cursor: null"), report)
        XCTAssertEqual(SunoReplyShape.firstSongID(in: result), "6f1c2d3e-aaaa-bbbb-cccc-1234567890ab")
    }

    func testEventStreamPicksTheAnswerToThisRequest() {
        let stream = Data("""
        data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}

        data: {"jsonrpc":"2.0","id":1,"result":{"old":true}}

        data: {"jsonrpc":"2.0",
        data: "id":2,"result":{"ok":true}}

        """.utf8)
        let found = MCPClient.message(inEventStream: stream, answering: 2)
        XCTAssertTrue(found.map { String(decoding: $0, as: UTF8.self).contains("\"ok\":true") } ?? false)
        XCTAssertNil(MCPClient.message(inEventStream: stream, answering: 3))
    }
}

// MARK: - Songs

private func toolResult(_ json: String, isError: Bool = false) -> MCPToolResult {
    MCPToolResult(content: [.text(json)], isError: isError)
}

final class SunoReplyTests: XCTestCase {

    private let clip = #"{"id":"c1","title":"Rain","status":"complete","created_at":"2026-12-01T10:00:00.123Z","cover_image_url":"https://cdn1.suno.ai/c1.jpeg","song_url":"https://suno.com/song/c1","error":null,"metadata":{"duration":93.5,"lyrics":"la la","style":"folk","type":"generate"}}"#

    func testCreationIdsAreReadFromClipIds() {
        XCTAssertEqual(SunoReply.clipIDs(in: toolResult(#"{"clip_ids":["a","b"],"status":"pending"}"#)), ["a", "b"])
        XCTAssertEqual(SunoReply.clipIDs(in: toolResult(#"{"id":"solo"}"#)), ["solo"])
        XCTAssertEqual(SunoReply.clipIDs(in: toolResult("not json")), [])
    }

    func testAWaitReplyBecomesSongs() throws {
        let songs = SunoReply.songs(in: toolResult(#"{"clips":[\#(clip)],"id":"c1"}"#))
        let song = try XCTUnwrap(songs.first)
        XCTAssertEqual(songs.count, 1)
        XCTAssertEqual(song.title, "Rain")
        XCTAssertEqual(song.duration, 93.5)
        XCTAssertEqual(song.lyrics, "la la")
        XCTAssertEqual(song.status, "complete")
        XCTAssertTrue(song.isFinished)
        XCTAssertEqual(song.songPage?.absoluteString, "https://suno.com/song/c1")
    }

    func testAnErrorOrUnsafeAddressIsHandled() throws {
        let bad = #"{"id":"c2","title":"","status":"streaming","error":{"message":"x"},"cover_image_url":"http://insecure.example/x.jpg","song_url":"javascript:alert(1)"}"#
        let song = try XCTUnwrap(SunoReply.song(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bad.utf8)) as? [String: Any])))
        XCTAssertEqual(song.status, "error")
        XCTAssertNil(song.coverURL, "only https addresses are used")
        XCTAssertNil(song.songPage)
        XCTAssertFalse(song.title.isEmpty)
    }

    func testCreditsAndDownloadAnswers() {
        let usage = #"{"suno_account":{"credits_remaining":120,"download_credits_remaining":4,"plan":{"name":"Pro","period":"month"}}}"#
        XCTAssertEqual(SunoReply.credits(in: toolResult(usage)), SunoCredits(songs: 120, downloads: 4))
        XCTAssertEqual(SunoReply.download(in: toolResult(#"{"status":"requires_credit"}"#)), .needsCredit)
        XCTAssertEqual(SunoReply.download(in: toolResult(#"{"status":"processing"}"#)), .preparing)
        XCTAssertEqual(SunoReply.download(in: toolResult(#"{"url":"https://cdn.example.test/a.mp3"}"#)),
                       .ready(URL(string: "https://cdn.example.test/a.mp3")!))
        XCTAssertNil(SunoReply.download(in: toolResult(#"{"url":"http://cdn.example.test/a.mp3"}"#)))
    }

    func testARefusalCarriesSunosWords() {
        XCTAssertThrowsError(try SunoReply.check(toolResult(#"{"error":"insufficient credits"}"#, isError: true))) {
            XCTAssertEqual($0 as? SunoSongError, .refused("insufficient credits"))
        }
    }
}

@MainActor
final class SoundboardModelTests: XCTestCase {

    private var store: MemorySessionStore!
    private var folder: URL!
    private var fortress = false
    nonisolated(unsafe) private static var recorded: [(tool: String, arguments: [String: Any])] = []
    nonisolated private static let lock = NSLock()
    private var calls: [(tool: String, arguments: [String: Any])] {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return Self.recorded
    }

    override func setUp() async throws {
        store = MemorySessionStore()
        store.session = MCPOAuthSession(
            resource: sunoEndpoint, clientID: "c",
            tokenEndpoint: URL(string: "https://auth.example.test/oauth/token/")!,
            revocationEndpoint: nil, accessToken: "access-1", refreshToken: "refresh-1",
            expiresAt: Date(timeIntervalSinceNow: 3600))
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        fortress = false
        Self.recorded = []
        SunoStubProtocol.seen = []
        SunoStubProtocol.answer = { request, body in
            if body.contains("notifications/") { return .init(status: 202) }
            let object = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:]
            let id = object["id"] as? Int ?? 0
            var result = #"{"serverInfo":{"name":"stub","version":"1"},"capabilities":{"tools":{}}}"#
            switch object["method"] as? String {
            case "tools/list": result = #"{"tools":[]}"#
            case "tools/call":
                let params = object["params"] as? [String: Any] ?? [:]
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                result = Self.answer(name, arguments)
            default: break
            }
            return .init(type: "text/event-stream",
                         body: "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}\r\n\r\n")
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// Called from the stub's queue.
    nonisolated private static func answer(_ tool: String, _ arguments: [String: Any]) -> String {
        func text(_ json: String) -> String {
            let escaped = json.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return #"{"isError":false,"content":[{"type":"text","text":"\#(escaped)"}]}"#
        }
        lock.lock()
        recorded.append((tool, arguments))
        lock.unlock()
        switch tool {
        case "account-usage":
            return text(#"{"suno_account":{"credits_remaining":50,"download_credits_remaining":2}}"#)
        case "audio-create":
            return text(#"{"clip_ids":["a1","a2"]}"#)
        case "audio-wait":
            let clip = { (id: String) in #"{"id":"\#(id)","title":"Song \#(id)","status":"complete","metadata":{"duration":60,"lyrics":"words"}}"# }
            return text(#"{"clips":[\#(clip("a1")),\#(clip("a2"))]}"#)
        case "library-list":
            if arguments["cursor"] as? String == "p2" {
                return text(#"{"items":[{"id":"old2","title":"Older","status":"complete","created_at":"2024-01-01T00:00:00Z"}]}"#)
            }
            return text(#"{"items":[{"id":"old1","title":"Old one","status":"complete","created_at":"2025-01-01T00:00:00Z","metadata":{"duration":90}},{"id":"a1","title":"Duplicate","status":"complete"},{"id":"mid","title":"Still going","status":"pending"}],"next_cursor":"p2"}"#)
        case "audio-download":
            return arguments["confirm"] as? Bool == true
                ? text(#"{"url":"https://cdn.example.test/a1.mp3"}"#)
                : text(#"{"status":"requires_credit"}"#)
        default:
            return text("{}")
        }
    }

    private func model() -> SoundboardModel { model(account: makeAccount()) }

    private func makeAccount() -> SunoAccount {
        SunoAccount(environment: .init(
            store: store,
            oauth: MCPOAuth(session: URLSession(configuration: SunoStubProtocol.configuration())),
            authorize: { _, _ in throw MCPOAuthError.cancelled },
            isFortressEnabled: { [unowned self] in self.fortress },
            makeClient: { MCPClient(config: $0, urlSessionConfiguration: SunoStubProtocol.configuration(),
                                    tokenProvider: $1) }))
    }

    private func isolatedDefaults() -> UserDefaults {
        let name = "SoundboardTests-\(folder.lastPathComponent)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private var compose: ((String, Double, Bool) async throws -> Data)?

    private func model(account: SunoAccount) -> SoundboardModel {
        SoundboardModel(account: account, store: SunoSongStore(folder: folder),
                        defaults: isolatedDefaults(), download: { _ in Data("mp3".utf8) },
                        compose: compose)
    }

    private func settle(_ board: SoundboardModel) async {
        for _ in 0..<100 where !(board.tracks.count == 2 && board.tracks.allSatisfy(\.isFinished)) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testMakingSongsAsksForTwoWaitsAndNeverSetsMaxMode() async throws {
        let board = model()
        board.prompt = "  a quiet song about rain "
        await board.makeMusic()
        await settle(board)
        XCTAssertEqual(board.tracks.map(\.title).sorted(), ["Song a1", "Song a2"])
        XCTAssertTrue(board.tracks.allSatisfy { $0.status == "complete" })
        XCTAssertEqual(board.prompt, "")
        XCTAssertEqual(board.credits, SunoCredits(songs: 50, downloads: 2))
        let create = try XCTUnwrap(calls.first { $0.tool == "audio-create" })
        XCTAssertEqual(create.arguments["description"] as? String, "a quiet song about rain")
        XCTAssertNil(create.arguments["max_mode"])
        XCTAssertNil(create.arguments["instrumental"])
        XCTAssertFalse((create.arguments["idempotency_key"] as? String ?? "").isEmpty)
        XCTAssertEqual(calls.filter { $0.tool == "audio-create" }.count, 1, "one request, one charge")
        XCTAssertEqual(SunoSongStore(folder: folder).load().count, 2, "kept for next time")
    }

    func testSavingAsksBeforeSpendingADownloadCredit() async throws {
        let board = model()
        board.prompt = "x"
        await board.makeMusic()
        await settle(board)
        let song = try XCTUnwrap(board.tracks.first { $0.id == "a1" })
        await board.save(song)
        XCTAssertEqual(board.creditQuestion?.id, "a1")
        XCTAssertNil(board.file(for: song))
        XCTAssertFalse(calls.contains { $0.tool == "audio-download" && $0.arguments["confirm"] as? Bool == true })
        board.creditQuestion = nil
        await board.save(song, confirmed: true)
        let saved = try XCTUnwrap(board.tracks.first { $0.id == "a1" })
        XCTAssertNotNil(board.file(for: saved))
        board.remove(saved)
        XCTAssertNil(board.file(for: saved))
        XCTAssertEqual(board.tracks.count, 1)
    }

    #if canImport(UIKit)
    func testTheScreenShowsEverySongState() async throws {
        let kept = try SunoSongStore(folder: folder).write(Data("mp3".utf8), id: "done")
        var done = SoundboardTrack(id: "done", title: "Finished", status: "complete", created: Date())
        done.duration = 75
        done.lyrics = "words"
        done.fileName = kept
        done.songPage = URL(string: "https://suno.com/song/done")
        let unsaved = SoundboardTrack(id: "new", title: "Unsaved", status: "complete", created: Date())
        let making = SoundboardTrack(id: "wip", title: "Making", status: "pending", created: Date())
        let failed = SoundboardTrack(id: "bad", title: "Failed", status: "error", created: Date())
        SunoSongStore(folder: folder).save([done, unsaved, making, failed])
        let account = makeAccount()
        account.reload()
        let board = model(account: account)
        board.prompt = "a song"
        XCTAssertTrue(account.isSignedIn)
        XCTAssertNotNil(board.file(for: board.tracks[0]))
        let host = UIHostingController(rootView: NavigationStack { SoundboardView(account: account, board: board) })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 3000)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        host.view.layoutIfNeeded()
        await board.play(done)
        board.player.stop()
        board.remove(failed)
        // Opening the screen also brings in the (stubbed) Suno library.
        XCTAssertFalse(board.tracks.contains { $0.id == "bad" })
        XCTAssertGreaterThanOrEqual(board.tracks.count, 3)
        window.isHidden = true
    }
    #endif

    func testSyncingBringsInTheSunoLibraryWithoutDuplicatesOrUnfinishedSongs() async throws {
        SunoSongStore(folder: folder).save([SoundboardTrack(id: "a1", title: "Mine", status: "complete", created: Date())])
        let board = model()
        await board.syncLibrary()
        XCTAssertEqual(board.tracks.map(\.id), ["a1", "old1", "old2"], "newest first, paged, nothing doubled")
        XCTAssertEqual(board.tracks[0].title, "Mine", "what is here is kept as it is")
        XCTAssertEqual(board.tracks[1].duration, 90)
        XCTAssertEqual(SunoSongStore(folder: folder).load().count, 3)
        XCTAssertEqual(calls.filter { $0.tool == "library-list" }.count, 2)
    }

    func testEditingPutsThePromptBackInTheComposerAndLeavesTheSongAlone() async throws {
        let board = model()
        board.prompt = "a quiet song about rain"
        await board.makeMusic()
        await settle(board)
        let song = try XCTUnwrap(board.tracks.first { $0.id == "a1" })
        XCTAssertEqual(song.prompt, "a quiet song about rain")
        let before = board.editSignal
        board.edit(song)
        XCTAssertEqual(board.prompt, "a quiet song about rain")
        XCTAssertEqual(board.source, .suno)
        XCTAssertEqual(board.editSignal, before + 1)
        XCTAssertEqual(board.tracks.count, 2, "nothing is replaced until a new song is made")
        var older = SoundboardTrack(id: "o", title: "Old", style: "lo-fi, calm", status: "complete", created: Date())
        XCTAssertEqual(older.remakeText, "lo-fi, calm", "a synced song starts from its style")
        older.style = nil
        XCTAssertEqual(older.remakeText, "Old")
    }

    func testNextAndPreviousStepThroughPlayableSongsAndStopAtTheEnds() async throws {
        let pages = ["a", "b", "c"].map {
            SoundboardTrack(id: $0, title: $0, songPage: URL(string: "https://suno.com/song/\($0)"),
                            status: "complete", created: Date())
        }
        var skipped = SoundboardTrack(id: "x", title: "x", status: "complete", created: Date())
        skipped.songPage = nil
        SunoSongStore(folder: folder).save([pages[0], skipped, pages[1], pages[2]])
        let board = model()
        await board.play(board.tracks[0])
        XCTAssertEqual(board.webTrack?.id, "a")
        XCTAssertFalse(board.hasPrevious)
        XCTAssertTrue(board.hasNext)
        await board.playNext()
        XCTAssertEqual(board.webTrack?.id, "b", "a song with nothing to play is skipped")
        await board.playNext()
        XCTAssertEqual(board.webTrack?.id, "c")
        XCTAssertFalse(board.hasNext)
        await board.playNext()
        XCTAssertEqual(board.webTrack?.id, "c", "the end of the list stays put")
        await board.playPrevious()
        XCTAssertEqual(board.webTrack?.id, "b")
    }

    func testPlaylistsKeepOrderPersistAndDriveThePlayThrough() async throws {
        let songs = ["a", "b", "c"].map {
            SoundboardTrack(id: $0, title: $0, songPage: URL(string: "https://suno.com/song/\($0)"),
                            status: "complete", created: Date())
        }
        SunoSongStore(folder: folder).save(songs)
        let board = model()
        let id = try XCTUnwrap(board.createPlaylist(named: "  Road trip ", adding: songs[2]))
        XCTAssertNil(board.createPlaylist(named: "   "), "a playlist needs a name")
        board.toggle(songs[0], in: id)
        board.selectedPlaylistID = id
        XCTAssertEqual(board.visibleTracks.map(\.id), ["c", "a"], "the playlist's own order")
        await board.playAll()
        XCTAssertEqual(board.webTrack?.id, "c")
        await board.playNext()
        XCTAssertEqual(board.webTrack?.id, "a", "plays through the playlist, skipping b")
        XCTAssertFalse(board.hasNext)
        board.toggle(songs[0], in: id)
        XCTAssertEqual(board.visibleTracks.map(\.id), ["c"])
        let again = model()
        XCTAssertEqual(again.playlists.first?.name, "Road trip")
        XCTAssertEqual(again.playlists.first?.trackIDs, ["c"])
        board.remove(songs[2])
        XCTAssertEqual(board.playlists.first?.trackIDs, [], "a removed song leaves its playlists")
        board.renamePlaylist(id, to: "Drive")
        XCTAssertEqual(board.playlists.first?.name, "Drive")
        board.deletePlaylist(id)
        XCTAssertNil(board.selectedPlaylistID)
        XCTAssertTrue(board.playlists.isEmpty)
    }

    func testSunoRequestsNeverMixDescribeAndCustomAndSendTheVoice() {
        let simple = SunoSongRequest(description: " rain ", instrumental: false, voice: .female).arguments(key: "k")
        XCTAssertEqual(simple["description"] as? String, "rain")
        XCTAssertEqual(simple["vocal_gender"] as? String, "female")
        XCTAssertNil(simple["lyrics"])
        XCTAssertNil(simple["style"])
        let custom = SunoSongRequest(description: nil, lyrics: "la la", style: " folk ", title: "",
                                     instrumental: false, voice: .male).arguments(key: "k")
        XCTAssertEqual(custom["lyrics"] as? String, "la la")
        XCTAssertEqual(custom["style"] as? String, "folk")
        XCTAssertNil(custom["title"], "an empty title is not sent")
        XCTAssertNil(custom["description"])
        XCTAssertEqual(custom["vocal_gender"] as? String, "male")
        let instrumental = SunoSongRequest(description: nil, lyrics: nil, style: "ambient",
                                           instrumental: true, voice: .female).arguments(key: "k")
        XCTAssertEqual(instrumental["instrumental"] as? Bool, true)
        XCTAssertNil(instrumental["vocal_gender"], "no voice when there are no vocals")
        XCTAssertNil(SunoSongRequest(description: "x").arguments(key: "k")["vocal_gender"], "any voice sends nothing")
    }

    func testCustomModeMakesSongsFromLyricsAndStyleAndComesBackToBeEdited() async throws {
        let board = model()
        board.customMode = true
        XCTAssertFalse(board.canMake, "custom mode needs words to sing")
        board.lyrics = "[Verse] a line"
        XCTAssertTrue(board.canMake)
        board.style = "indie folk"
        board.title = "Rain"
        board.voice = .male
        await board.makeMusic()
        await settle(board)
        let create = try XCTUnwrap(calls.first { $0.tool == "audio-create" })
        XCTAssertEqual(create.arguments["lyrics"] as? String, "[Verse] a line")
        XCTAssertEqual(create.arguments["style"] as? String, "indie folk")
        XCTAssertEqual(create.arguments["title"] as? String, "Rain")
        XCTAssertEqual(create.arguments["vocal_gender"] as? String, "male")
        XCTAssertNil(create.arguments["description"])
        XCTAssertEqual(board.lyrics, "", "the fields are cleared once the songs start")
        let song = try XCTUnwrap(board.tracks.first { $0.id == "a1" })
        XCTAssertNil(song.prompt)
        board.customMode = false
        board.edit(song)
        XCTAssertTrue(board.customMode, "a song made from lyrics is edited as lyrics")
        XCTAssertEqual(board.lyrics, "words")
        XCTAssertEqual(board.title, "Song a1")
        board.instrumental = true
        board.lyrics = ""
        board.style = ""
        XCTAssertFalse(board.canMake, "instrumental custom needs a style")
        board.style = "ambient"
        XCTAssertTrue(board.canMake)
    }

    func testASongProposedInConversationIsParsedAndOnlyMadeOnRequest() async throws {
        let json = #"{"title":"Rain","style":"indie folk","lyrics":"[Verse]\nline","voice":"FEMALE"}"#
        let proposal = try XCTUnwrap(SongProposal(json: json))
        XCTAssertEqual(proposal.voice, .female)
        XCTAssertEqual(proposal.request?.lyrics, "[Verse]\nline")
        XCTAssertNil(proposal.request?.description, "lyrics make it a custom request")
        let described = try XCTUnwrap(SongProposal(json: #"{"description":"a calm song about rain"}"#))
        XCTAssertEqual(described.request?.description, "a calm song about rain")
        let instrumental = try XCTUnwrap(SongProposal(json: #"{"style":"ambient","instrumental":true}"#))
        XCTAssertNil(instrumental.request?.lyrics)
        XCTAssertEqual(instrumental.request?.instrumental, true)
        XCTAssertNil(SongProposal(json: #"{"title":"only a title"}"#), "nothing to make from")
        XCTAssertNil(SongProposal(json: "not json"))
        let tagged = try XCTUnwrap(SongProposal.from(language: "json",
            content: #"{"title":"Paws","style":["country","warm"],"lyrics":"","voice":"male","instrumental":false}"#))
        XCTAssertEqual(tagged.style, "country, warm", "tags sent as a list are joined")
        XCTAssertEqual(tagged.request?.description, "country, warm", "no lyrics: Suno writes them from the style")
        XCTAssertNil(SongProposal.from(language: "json", content: #"{"title":"A page","description":"not a song"}"#),
                     "other json is left as code")
        XCTAssertNil(SongProposal.from(language: "swift", content: #"{"title":"x","style":"y"}"#))
        XCTAssertTrue(SongProposal.assistantHint.contains("[Soundboard]"))

        let account = makeAccount()
        account.reload()
        let board = model(account: account)
        XCTAssertTrue(board.sunoIsReady)
        XCTAssertTrue(calls.isEmpty, "parsing and showing a proposal sends nothing")
        let started = await board.make(proposal)
        XCTAssertTrue(started)
        let create = try XCTUnwrap(calls.first { $0.tool == "audio-create" })
        XCTAssertEqual(create.arguments["lyrics"] as? String, "[Verse]\nline")
        XCTAssertEqual(create.arguments["vocal_gender"] as? String, "female")
        XCTAssertEqual(board.tracks.first?.title, "Rain")
        XCTAssertEqual(board.prompt, "", "the composer is left alone")
        board.load(proposal)
        XCTAssertTrue(board.customMode)
        XCTAssertEqual(board.style, "indie folk")
    }

    func testFortressModeBlocksAProposedSong() async throws {
        fortress = true
        let account = makeAccount()
        account.reload()
        let board = model(account: account)
        XCTAssertFalse(board.sunoIsReady)
        let made = await board.make(try XCTUnwrap(SongProposal(json: #"{"description":"x"}"#)))
        XCTAssertFalse(made)
        XCTAssertTrue(calls.isEmpty)
    }

    #if canImport(UIKit)
    func testTheDockAndLockScreenControlsFollowTheSongsThatPlay() async throws {
        SunoWebPlayer.loadPage = { _, _ in }
        defer { SunoWebPlayer.loadPage = { view, url in view.load(URLRequest(url: url)) } }
        // Newest first, in a fixed order: opening the screen also syncs the stubbed library.
        let songs = ["a", "b", "c"].enumerated().map { index, id in
            SoundboardTrack(id: id, title: "Song \(id)", songPage: URL(string: "https://suno.com/song/\(id)"),
                            status: "complete", created: Date(timeIntervalSinceNow: -Double(index + 1) * 60))
        }
        SunoSongStore(folder: folder).save(songs)
        let account = makeAccount()
        account.reload()
        let board = model(account: account)
        let host = UIHostingController(rootView: NavigationStack { SoundboardView(account: account, board: board) })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)

        await board.play(songs[0])
        try await Task.sleep(nanoseconds: 300_000_000)
        host.view.layoutIfNeeded()
        XCTAssertEqual(board.webTrack?.id, "a")
        XCTAssertTrue(board.hasNext)
        XCTAssertFalse(board.hasPrevious)
        await board.playNext()
        try await Task.sleep(nanoseconds: 300_000_000)
        host.view.layoutIfNeeded()
        XCTAssertEqual(board.webTrack?.id, "b")
        board.selectedPlaylistID = board.createPlaylist(named: "Mix", adding: songs[2])
        try await Task.sleep(nanoseconds: 200_000_000)
        host.view.layoutIfNeeded()
        board.edit(songs[2])
        board.webTrack = nil
        try await Task.sleep(nanoseconds: 200_000_000)
        host.view.layoutIfNeeded()
        window.isHidden = true
    }
    #endif

    func testMakingMusicWithElevenLabsKeepsTheFileAndSendsTheLengthAndFlag() async throws {
        var sent: [(String, Double, Bool)] = []
        compose = { prompt, seconds, instrumental in
            sent.append((prompt, seconds, instrumental))
            return silenceWAV()
        }
        let board = model()
        board.source = .elevenLabs
        board.seconds = 45
        board.instrumental = true
        board.prompt = " calm piano "
        await board.makeMusic()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].0, "calm piano")
        XCTAssertEqual(sent[0].1, 45)
        XCTAssertTrue(sent[0].2)
        let track = try XCTUnwrap(board.tracks.first)
        XCTAssertEqual(track.source, .elevenLabs)
        XCTAssertEqual(track.status, "complete")
        XCTAssertNotNil(board.file(for: track), "kept at once; there is no separate download")
        XCTAssertEqual(try XCTUnwrap(track.duration), 0.5, accuracy: 0.05)
        XCTAssertEqual(board.prompt, "")
        XCTAssertTrue(SunoStubProtocol.seen.isEmpty, "Suno is not involved")
        XCTAssertEqual(SunoSongStore(folder: folder).load().first?.source, .elevenLabs)
    }

    func testAnElevenLabsFailureLeavesNoTrackAndSaysWhy() async {
        compose = { _, _, _ in throw ElevenLabsError.forbidden }
        let board = model()
        board.source = .elevenLabs
        board.prompt = "x"
        await board.makeMusic()
        XCTAssertTrue(board.tracks.isEmpty)
        XCTAssertTrue(board.message?.contains("paid") ?? false, board.message ?? "")
        XCTAssertEqual(board.prompt, "x", "the description is kept to try again")
    }

    func testTheChosenSourceIsRemembered() {
        let defaults = isolatedDefaults()
        let first = SoundboardModel(account: makeAccount(), store: SunoSongStore(folder: folder), defaults: defaults)
        XCTAssertEqual(first.source, .suno)
        first.source = .elevenLabs
        first.seconds = 90
        let second = SoundboardModel(account: makeAccount(), store: SunoSongStore(folder: folder), defaults: defaults)
        XCTAssertEqual(second.source, .elevenLabs)
        XCTAssertEqual(second.seconds, 90)
    }

    func testAnUnsavedSunoSongOpensAtItsOwnPage() async throws {
        let song = SoundboardTrack(id: "w1", title: "Web", songPage: URL(string: "https://suno.com/song/w1"),
                                   status: "complete", created: Date())
        SunoSongStore(folder: folder).save([song])
        let board = model()
        await board.play(try XCTUnwrap(board.tracks.first))
        XCTAssertEqual(board.webTrack?.id, "w1")
        XCTAssertNil(board.player.currentID, "nothing is streamed through Ari")
    }

    func testFortressModeSendsNothing() async {
        fortress = true
        let board = model()
        board.prompt = "x"
        await board.makeMusic()
        XCTAssertNotNil(board.message)
        XCTAssertTrue(board.tracks.isEmpty)
        XCTAssertTrue(SunoStubProtocol.seen.isEmpty)
    }
}

@MainActor
final class SunoSongStoreAndPlayerTests: XCTestCase {

    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var silence: Data { silenceWAV() }

    func testTheCollectionSurvivesARelaunchAndFilesStayInsideTheFolder() throws {
        let store = SunoSongStore(folder: folder)
        XCTAssertTrue(store.load().isEmpty)
        let song = SoundboardTrack(id: "a/../b", title: "T", status: "complete", created: Date(timeIntervalSince1970: 0))
        store.save([song])
        XCTAssertEqual(SunoSongStore(folder: folder).load(), [song])
        let name = try store.write(Data("x".utf8), id: song.id)
        XCTAssertFalse(name.contains("/"), "an id can never name a path")
        XCTAssertTrue(store.fileURL(name).path.hasPrefix(folder.path))
        XCTAssertTrue(store.fileURL("../../escape.mp3").path.hasPrefix(folder.path))
        var kept = song
        kept.fileName = name
        store.remove(kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(name).path))
    }

    func testPlayerTriesTheNextAddressWhenOneFails() async throws {
        let file = folder.appendingPathComponent("s.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try silence.write(to: file)
        let player = SoundboardPlayer()
        var failures: [String] = []
        player.onFailure = { failures.append($0) }
        player.play(id: "a", url: folder.appendingPathComponent("missing.mp3"),
                    fallbacks: [(file, [:])])
        for _ in 0..<80 where !player.isPlaying { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(player.isPlaying, "the second address played")
        XCTAssertEqual(player.currentID, "a")
        XCTAssertTrue(failures.isEmpty)
        player.stop()
    }

    func testPlayingPausesSeeksAndReportsAFileThatCannotBePlayed() async throws {
        let file = folder.appendingPathComponent("s.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try silence.write(to: file)
        let player = SoundboardPlayer()
        var failures: [String] = []
        player.onFailure = { failures.append($0) }
        player.play(id: "a", url: file)
        XCTAssertEqual(player.currentID, "a")
        for _ in 0..<60 where !player.isPlaying { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.duration, 0.4)
        player.toggle()
        for _ in 0..<60 where player.isPlaying { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(player.isPlaying)
        player.seek(to: 0.2)
        XCTAssertEqual(player.position, 0.2, accuracy: 0.01)
        player.stop()
        XCTAssertNil(player.currentID)

        player.play(id: "b", url: folder.appendingPathComponent("missing.mp3"))
        for _ in 0..<80 where failures.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(failures.count, 1, "an unreadable file reports once")
        XCTAssertNil(player.currentID)
    }

    func testFormatsAreTolerated() {
        XCTAssertEqual(SoundboardTrack(id: "1", title: "", status: "pending", created: Date()).isMaking, true)
        XCTAssertEqual(SunoSongError.unreadable.errorDescription?.isEmpty, false)
        XCTAssertEqual(SunoSongError.noSongsStarted.errorDescription?.isEmpty, false)
        XCTAssertEqual(SunoSongError.refused("x").errorDescription?.isEmpty, false)
        let page = toolResult(#"{"items":[{"id":"z","status":"complete"}]}"#)
        XCTAssertEqual(SunoReply.songs(in: page).map(\.id), ["z"])
        XCTAssertTrue(SunoReply.songs(in: toolResult("[]")).isEmpty)
    }
}


@MainActor
final class ElevenLabsMusicTests: XCTestCase {

    private func music() -> ElevenLabsMusic {
        ElevenLabsMusic(apiKey: "xi-key", session: URLSession(configuration: SunoStubProtocol.configuration()))
    }

    override func setUp() { SunoStubProtocol.seen = [] }

    func testTheRequestCarriesOnlyTheDescriptionAndTheChoices() throws {
        let request = try music().request(prompt: "  lo-fi  ", seconds: 90, instrumental: true)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "api.elevenlabs.io")
        XCTAssertEqual(request.url?.path, "/v1/music")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "xi-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["prompt"] as? String, "lo-fi")
        XCTAssertEqual(body["music_length_ms"] as? Int, 90_000)
        XCTAssertEqual(body["force_instrumental"] as? Bool, true)
        XCTAssertEqual(body["model_id"] as? String, "music_v2")
        XCTAssertEqual(Set(body.keys), ["prompt", "music_length_ms", "force_instrumental", "model_id"])
        let tiny = try music().request(prompt: "x", seconds: 0, instrumental: false)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: try XCTUnwrap(tiny.httpBody)) as? [String: Any])?["music_length_ms"] as? Int, 3000)
    }

    func testBadInputIsRefusedBeforeAnythingIsSent() {
        XCTAssertThrowsError(try ElevenLabsMusic(apiKey: "").request(prompt: "x", seconds: 30, instrumental: false))
        XCTAssertThrowsError(try ElevenLabsMusic(apiKey: "a b\nc").request(prompt: "x", seconds: 30, instrumental: false))
        XCTAssertThrowsError(try music().request(prompt: "   ", seconds: 30, instrumental: false)) {
            XCTAssertEqual($0 as? ElevenLabsError, .emptyText)
        }
    }

    func testAnAnswerBecomesAudioAndFailuresBecomeWords() async throws {
        SunoStubProtocol.answer = { _, _ in .init(type: "audio/mpeg", body: "ID3audio") }
        let audio = try await music().compose(prompt: "x", seconds: 30, instrumental: false)
        XCTAssertEqual(String(decoding: audio, as: UTF8.self), "ID3audio")
        XCTAssertEqual(SunoStubProtocol.seen.count, 1)

        let cases: [(Int, String, ElevenLabsError)] = [
            (401, "{}", .invalidKey), (402, "{}", .quotaExceeded), (403, "{}", .forbidden), (429, "{}", .rateLimited),
            (422, #"{"detail":[{"loc":["body"],"msg":"no artist names","type":"x"}]}"#,
             .server(status: 422, message: "no artist names")),
        ]
        for (status, body, expected) in cases {
            SunoStubProtocol.answer = { _, _ in .init(status: status, body: body) }
            do { _ = try await music().compose(prompt: "x", seconds: 30, instrumental: false); XCTFail("\(status)") }
            catch { XCTAssertEqual(error as? ElevenLabsError, expected) }
            XCTAssertFalse(ElevenLabsMusic.message(for: expected).isEmpty)
        }
        SunoStubProtocol.answer = { _, _ in .init(body: #"{"detail":"nope"}"#) }
        do { _ = try await music().compose(prompt: "x", seconds: 30, instrumental: false); XCTFail("json is not audio") }
        catch { XCTAssertEqual(error as? ElevenLabsError, .invalidResponse) }
    }
}


/// A half second of silence, as a WAV file.
private func silenceWAV() -> Data {
    var data = Data("RIFF".utf8)
    let samples = 4000
    func le32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
    func le16(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(value).littleEndian) { Data($0) } }
    data += le32(36 + samples * 2) + Data("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(1)
    data += le32(8000) + le32(16000) + le16(2) + le16(16) + Data("data".utf8) + le32(samples * 2)
    data += Data(count: samples * 2)
    return data
}
