//
//  SunoSoundboardTests.swift
//  AriTests
//
//  Connecting Suno hands Ari a token that can spend the person's credits, so
//  these are mostly about where that token may go and when it must not be used.
//  Suno is a stub, the browser is a closure and the sign-in lives in memory.
//

import XCTest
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
        case "audio-download":
            return arguments["confirm"] as? Bool == true
                ? text(#"{"url":"https://cdn.example.test/a1.mp3"}"#)
                : text(#"{"status":"requires_credit"}"#)
        default:
            return text("{}")
        }
    }

    private func model() -> SoundboardModel {
        let suno = SunoAccount(environment: .init(
            store: store,
            oauth: MCPOAuth(session: URLSession(configuration: SunoStubProtocol.configuration())),
            authorize: { _, _ in throw MCPOAuthError.cancelled },
            isFortressEnabled: { [unowned self] in self.fortress },
            makeClient: { MCPClient(config: $0, urlSessionConfiguration: SunoStubProtocol.configuration(),
                                    tokenProvider: $1) }))
        return SoundboardModel(account: suno, store: SunoSongStore(folder: folder),
                               download: { _ in Data("mp3".utf8) })
    }

    private func settle(_ board: SoundboardModel) async {
        for _ in 0..<100 where !(board.songs.count == 2 && board.songs.allSatisfy(\.isFinished)) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testMakingSongsAsksForTwoWaitsAndNeverSetsMaxMode() async throws {
        let board = model()
        board.prompt = "  a quiet song about rain "
        await board.makeSongs()
        await settle(board)
        XCTAssertEqual(board.songs.map(\.title).sorted(), ["Song a1", "Song a2"])
        XCTAssertTrue(board.songs.allSatisfy { $0.status == "complete" })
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
        await board.makeSongs()
        await settle(board)
        let song = try XCTUnwrap(board.songs.first { $0.id == "a1" })
        await board.save(song)
        XCTAssertEqual(board.creditQuestion?.id, "a1")
        XCTAssertNil(board.file(for: song))
        XCTAssertFalse(calls.contains { $0.tool == "audio-download" && $0.arguments["confirm"] as? Bool == true })
        board.creditQuestion = nil
        await board.save(song, confirmed: true)
        let saved = try XCTUnwrap(board.songs.first { $0.id == "a1" })
        XCTAssertNotNil(board.file(for: saved))
        board.remove(saved)
        XCTAssertNil(board.file(for: saved))
        XCTAssertEqual(board.songs.count, 1)
    }

    func testFortressModeSendsNothing() async {
        fortress = true
        let board = model()
        board.prompt = "x"
        await board.makeSongs()
        XCTAssertNotNil(board.message)
        XCTAssertTrue(board.songs.isEmpty)
        XCTAssertTrue(SunoStubProtocol.seen.isEmpty)
    }
}
