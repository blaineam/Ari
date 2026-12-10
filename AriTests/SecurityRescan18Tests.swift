//
//  SecurityRescan18Tests.swift
//  AriTests
//
//  Regression tests for the eighteenth security round (close-out): the hash layout of a zero-trailer git index is no longer taken from the repository
//  config, every AppIntent requires authentication, a subagent's provider is the route of the call tree it was started from, LocalAI payload links
//  are pinned to the server's origin, Draw Things frames and inflated data are bounded, SigV4 canonicalises the path and query, and the smaller
//  robustness fixes (stdio placeholder URL, unaligned frame length, per-view observers, LSP replacement, first-seen eviction).
//  The git index and first-seen cases also run in scripts/harness/run_trust.sh (real /usr/bin/git) and run_verifier.sh, where they fail on 81d830e.
//

import XCTest
@testable import Ari

final class SecurityRescan18Tests: XCTestCase {

    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }

    private func source(_ relative: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    private func tempDir(_ name: String) -> String {
        let p = NSTemporaryDirectory() + "/\(name)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    // MARK: Zero-trailer index

    private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }

    private func entry(_ mode: UInt32, _ name: UInt8, _ sha: [UInt8]) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 64)
        e.replaceSubrange(24..<28, with: be32(mode)); e.replaceSubrange(40..<60, with: sha); e[61] = 1; e[62] = name
        return e
    }

    /// A SHA-1 zero-trailer index with a mode-160000 second entry whose bytes also parse, read with 32-byte hashes, as a clean index (real git lists the
    /// gitlink; it ignores the `ZZZZ` extension).
    private func craftedIndex() -> Data {
        var pl = [UInt8](repeating: 0, count: 48)
        pl[18] = 0x63; pl.replaceSubrange(24..<28, with: Array("YYYY".utf8)); pl.replaceSubrange(28..<32, with: be32(4))
        let ordinary: [UInt8] = [0xe6, 0x9d, 0xe2, 0x9b, 0xb2, 0xd1, 0xd6, 0x43, 0x4b, 0x8b, 0x29, 0xae, 0x77, 0x5a, 0xd8, 0xc2, 0xe4, 0x8c, 0x53, 0x91]
        var link = ordinary; link[0] = 0; link[1] = 0; link[2] = 0x81; link[3] = 0xa4
        return Data(Array("DIRC".utf8) + be32(2) + be32(2) + entry(0o100644, 0x61, ordinary) + entry(0o160000, 0x62, link)
                    + Array("ZZZZ".utf8) + be32(48) + pl + [UInt8](repeating: 0, count: 20))
    }

    func testGitlinkInAZeroTrailerIndexIsFoundWhateverTheConfigSays() throws {
        let dir = tempDir("ari-r18-index")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let index = craftedIndex()
        XCTAssertEqual(WorkspaceTrust.walkIndex(index, hashSize: 20), .gitlink)
        XCTAssertEqual(WorkspaceTrust.walkIndex(index, hashSize: 32), .clean, "the same bytes read with 32-byte hashes show no gitlink: why the config must not pick")
        for config in ["", "[user]\n\tobjectformat = sha256\n", "[extensions]\n\tobjectformat = sha1\n"] {
            try config.write(toFile: dir + "/config", atomically: true, encoding: .utf8)
            try index.write(to: URL(fileURLWithPath: dir + "/index"))
            XCTAssertTrue(WorkspaceTrust.indexHasGitlink(dir + "/index"), config)
        }
    }

    func testOrdinaryZeroTrailerIndexesAreStillClean() throws {
        let dir = tempDir("ari-r18-clean")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var one = Data(Array("DIRC".utf8) + be32(2) + be32(1)
                       + entry(0o100644, 0x61, [UInt8](repeating: 7, count: 20)))
        one.append(Data(count: 20))
        try one.write(to: URL(fileURLWithPath: dir + "/index"))
        XCTAssertFalse(WorkspaceTrust.indexHasGitlink(dir + "/index"))
        // truncated: malformed under both layouts, fails closed
        try Data(one.prefix(40) + Data(count: 20)).write(to: URL(fileURLWithPath: dir + "/cut"))
        XCTAssertTrue(WorkspaceTrust.indexHasGitlink(dir + "/cut"))
    }

    // MARK: AppIntents

    func testEveryAppIntentRequiresAuthentication() throws {
        let fm = FileManager.default
        var checked = 0
        for dir in ["Ari", "AriControls"] {
            guard let walker = fm.enumerator(at: root.appendingPathComponent(dir), includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                var from = text.startIndex
                while let r = text.range(of: ": AppIntent {\n", range: from..<text.endIndex) {
                    let head = text[text.startIndex..<r.lowerBound].split(separator: "\n").last.map(String.init) ?? ""
                    XCTAssertTrue(text[r.upperBound...].prefix(600).contains("authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication"),
                                  "\(url.lastPathComponent): \(head)")
                    checked += 1
                    from = r.upperBound
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 16)
    }

    // MARK: Subagent route

    func testSubagentRouteIsPerCallTree() async {
        XCTAssertNil(CodeSessionManager.currentSubagentRoute, "no conversation's route is in scope by default")
        async let cloud: String? = CodeSessionManager.$subagentRoute.withValue(CodeSessionManager.SubagentRoute(provider: .openai, model: "gpt")) {
            try? await Task.sleep(nanoseconds: 20_000_000)
            return CodeSessionManager.currentSubagentRoute?.provider?.rawValue
        }
        async let priv: String? = CodeSessionManager.$subagentRoute.withValue(CodeSessionManager.SubagentRoute(provider: nil, model: "x")) {
            try? await Task.sleep(nanoseconds: 5_000_000)
            return CodeSessionManager.currentSubagentRoute?.provider?.rawValue
        }
        let (c, p) = await (cloud, priv)
        XCTAssertEqual(c, ModelProvider.openai.rawValue)
        XCTAssertNil(p, "a private conversation's call tree never sees the other conversation's provider")
        XCTAssertNil(CodeSessionManager.currentSubagentRoute)
    }

    func testSubagentsReadNoManagerWideProvider() throws {
        let manager = try source("Ari/CodeSession/CodeSessionManager.swift")
        XCTAssertFalse(manager.contains("preferredSubagentProvider"))
        XCTAssertFalse(manager.contains("derivedCloudCallsAllowed"))
        let chat = try source("Ari/ChatUI/ChatView.swift")
        XCTAssertFalse(chat.contains("await codeSession.executeApprovedToolCalls()"), "ChatView runs approved calls only through the per-conversation route")
        XCTAssertTrue(chat.contains("CodeSessionManager.$subagentRoute.withValue(route)"))
    }

    // MARK: LocalAI origin

    func testLocalAIPayloadLinkMustShareTheServersOrigin() throws {
        let root = try XCTUnwrap(URL(string: "http://192.168.1.5:8080"))
        func same(_ s: String) -> Bool { LocalAIMedia.sameOrigin(URL(string: s)!, root) }
        XCTAssertTrue(same("http://192.168.1.5:8080/generated/a.png"))
        XCTAssertTrue(same("HTTP://192.168.1.5:8080/x"))
        XCTAssertFalse(same("http://192.168.1.5:9000/x"), "another port is another service")
        XCTAssertFalse(same("https://192.168.1.5:8080/x"), "another scheme")
        XCTAssertFalse(same("http://192.168.1.6:8080/x"))
        XCTAssertFalse(same("ftp://192.168.1.5:8080/x"))
        let https = try XCTUnwrap(URL(string: "https://ai.example.com"))
        XCTAssertTrue(LocalAIMedia.sameOrigin(URL(string: "https://ai.example.com:443/a")!, https))
        XCTAssertFalse(LocalAIMedia.sameOrigin(URL(string: "http://ai.example.com/a")!, https))
    }

    func testLocalAIPayloadLinkIsRebuiltOnTheConfiguredOrigin() throws {
        let https = try XCTUnwrap(URL(string: "https://ai.example.com"))
        func pinned(_ s: String, _ origin: URL) -> String? { LocalAIMedia.pinnedToOrigin(URL(string: s)!, origin: origin)?.absoluteString }
        XCTAssertEqual(pinned("http://ai.example.com/generated-images/x.png?v=1", https), "https://ai.example.com/generated-images/x.png?v=1", "a TLS proxy's http link is fetched over the configured https")
        XCTAssertEqual(pinned("http://ai.example.com:8080/a.png", https), "https://ai.example.com/a.png", "an internal port is not used")
        XCTAssertEqual(pinned("https://AI.example.com/a.png", https)?.lowercased(), "https://ai.example.com/a.png")
        XCTAssertEqual(pinned("http://u:p@ai.example.com/a.png", https), "https://ai.example.com/a.png", "credentials in the link are dropped")
        XCTAssertNil(pinned("https://evil.example.com/a.png", https))
        XCTAssertNil(pinned("https://ai.example.com.evil.com/a.png", https))
        let lan = try XCTUnwrap(URL(string: "http://192.168.1.5:8080"))
        XCTAssertEqual(pinned("https://192.168.1.5:9000/a.png", lan), "http://192.168.1.5:8080/a.png")
        XCTAssertNil(pinned("http://192.168.1.6:8080/a.png", lan))
    }

    // MARK: Draw Things framing

    func testDrawThingsFramesAndInflationAreBounded() throws {
        var huge = Data([0, 0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertThrowsError(try DrawThingsFraming.drain(&huge))
        let small = Data((0..<5000).map { UInt8($0 % 251) })
        let deflated = try (small as NSData).compressed(using: .zlib) as Data
        XCTAssertEqual(DrawThingsFraming.inflateBounded(deflated, limit: 5000), small)
        XCTAssertNil(DrawThingsFraming.inflateBounded(deflated, limit: 100), "inflating past the limit gives up")
        let bomb = try (Data(count: 3_000_000) as NSData).compressed(using: .zlib) as Data
        XCTAssertNil(DrawThingsFraming.inflateBounded(bomb, limit: 1_000_000))
        XCTAssertNil(DrawThingsFraming.inflateBounded(Data(deflated.prefix(10)), limit: 5000), "truncated data is refused")
        let src = try source("Ari/DrawThings/DrawThingsGRPCClientV2.swift")
        XCTAssertTrue(src.contains("willPerformHTTPRedirection"))
    }

    /// Round 19: the cap follows the request, so a finished 49-frame 1280x720 float16 clip (about 271 MB) is accepted and a bomb is still refused.
    func testDrawThingsCapFollowsTheExpectedTensor() throws {
        let clip = 68 + 49 * 1280 * 720 * 6
        XCTAssertGreaterThan(clip, DrawThingsFraming.maxFrameBytes)
        let cap = DrawThingsFraming.frameCap(width: 1280, height: 720, frames: 49)
        XCTAssertGreaterThanOrEqual(cap, 2 * clip)
        var buffer = Data([0]); withUnsafeBytes(of: UInt32(clip).bigEndian) { buffer.append(contentsOf: $0) }
        buffer.append(Data(count: 16))   // only the header and the start of the body: the frame is incomplete, not refused
        XCTAssertEqual(try DrawThingsFraming.drain(&buffer, maxFrameBytes: cap).count, 0)
        var refused = Data([0]); withUnsafeBytes(of: UInt32(clip).bigEndian) { refused.append(contentsOf: $0) }
        XCTAssertThrowsError(try DrawThingsFraming.drain(&refused), "the default cap still refuses it")
        XCTAssertEqual(DrawThingsFraming.frameCap(width: 512, height: 512, frames: 1), DrawThingsFraming.maxFrameBytes, "a small expected output keeps the 256 MiB floor")
        XCTAssertEqual(DrawThingsFraming.frameCap(width: 16_384, height: 16_384, frames: 1_024, batch: 64), DrawThingsFraming.ceilingFrameBytes)
        var bomb = Data([0]); withUnsafeBytes(of: UInt32(DrawThingsFraming.maxFrameBytes + 1).bigEndian) { bomb.append(contentsOf: $0) }
        XCTAssertThrowsError(try DrawThingsFraming.drain(&bomb, maxFrameBytes: DrawThingsFraming.frameCap(width: 512, height: 512, frames: 1)))
    }

    // MARK: MCP placeholder

    func testStdioPlaceholderURLNeverFails() {
        for name in ["xcode", "My Server", "50%", "naïve", "日本語", "a/b", "", "  "] {
            let url = MCPServerConfig.stdioPlaceholderURL(name: name)
            XCTAssertEqual(url.scheme, "mcp")
            XCTAssertEqual(url.host, "stdio")
        }
        XCTAssertEqual(MCPServerConfig.stdioPlaceholderURL(name: "Xcode").absoluteString, "mcp://stdio/xcode")
    }

    // MARK: Peer frame length

    func testPeerFrameLengthIsReadUnaligned() throws {
        let src = try source("Ari/RemoteDispatch/LANPeerTransport.swift")
        XCTAssertFalse(src.contains("$0.load(as: UInt32.self)"))
        XCTAssertTrue(src.contains("loadUnaligned(as: UInt32.self)"))
        // the same read on a slice that does not start on a 4-byte boundary
        let backing = Data([9, 0, 0, 1, 0, 0])
        let slice = backing.subdata(in: 1..<5)
        XCTAssertEqual(slice.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }, 256)
    }

    // MARK: Observers

    func testChatViewObserversAreOwnedPerView() {
        let name = Notification.Name("ari-r18-observer-\(UUID().uuidString)")
        let a = UUID(), b = UUID()
        final class Hits: @unchecked Sendable { var list: [String] = [] }
        let hits = Hits()
        let observers = ChatViewObservers()
        observers.add(owner: a, NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in hits.list.append("a") })
        observers.add(owner: b, NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in hits.list.append("b") })
        observers.removeAll(owner: a)
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(hits.list, ["b"], "closing or re-appearing one view leaves the other window's observers")
        XCTAssertEqual(observers.count(owner: a), 0)
        XCTAssertEqual(observers.count(owner: b), 1)
        observers.removeAll(owner: b)
    }

    // MARK: LSP

    func testLSPReplacementIsStoredBeforeTheOldServerIsAwaited() throws {
        let src = try source("Ari/CodeSession/LSPManager.swift")
        let store = try XCTUnwrap(src.range(of: "instances[lang] = inst\n        await dead?.shutdown()"))
        XCTAssertFalse(src.contains("instances[lang] = nil   // the server died"))
        _ = store
        XCTAssertTrue(src.contains("let all = Array(instances.values)\n        instances = [:]"))
    }

    // MARK: First-seen table

    func testFullTableKeepsTheOldestEntryAgainstAFlood() {
        let now = Date(), legitSeen = now.addingTimeInterval(-3000), legit = UUID()
        var table: [UUID: Date] = [legit: legitSeen]
        for i in 0..<511 { table[UUID()] = now.addingTimeInterval(Double(-i)) }
        for _ in 0..<600 { _ = DispatchQueueProcessor.recordFirstSeen(&table, id: UUID(), now: now, timeout: 3600, capacity: 512) }
        XCTAssertEqual(table[legit], legitSeen)
        XCTAssertEqual(table.count, 512)
    }

    // MARK: SigV4

    func testSigV4CanonicalQueryFollowsTheAWSTestSuite() {
        let q = AWSSigV4Signer.canonicalQueryString
        XCTAssertEqual(q("Param2=value2&Param1=value1"), "Param1=value1&Param2=value2")        // get-vanilla-query-order-key-case
        XCTAssertEqual(q("Param1=value2&Param1=value1"), "Param1=value1&Param1=value2")        // get-vanilla-query-order-key
        XCTAssertEqual(q("Param1=value2&Param1=Value1"), "Param1=Value1&Param1=value2")        // get-vanilla-query-order-value
        XCTAssertEqual(q("%E1%88%B4=bar"), "%E1%88%B4=bar")                                    // get-vanilla-utf8-query
        XCTAssertEqual(q("typeEquals=SYSTEM_DEFINED&maxResults=1000&nextToken=a%2Bb%3D"),
                       "maxResults=1000&nextToken=a%2Bb%3D&typeEquals=SYSTEM_DEFINED")         // the Bedrock listing
        XCTAssertEqual(q(nil), "")
    }

    func testSigV4CanonicalURIEncodesEachSegmentAgain() {
        let p = AWSSigV4Signer.canonicalURI
        XCTAssertEqual(p(""), "/")
        XCTAssertEqual(p("/model/anthropic.claude-3-haiku/invoke"), "/model/anthropic.claude-3-haiku/invoke")
        XCTAssertEqual(p("/model/anthropic.claude-3:0/invoke"), "/model/anthropic.claude-3%3A0/invoke")
        XCTAssertEqual(p("/model/a%3A0/invoke"), "/model/a%253A0/invoke")
    }

    func testSigningAnOutOfOrderQueryMatchesTheSortedOne() throws {
        let creds = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", sessionToken: nil)
        let date = Date(timeIntervalSince1970: 1_440_938_160)
        func auth(_ s: String) throws -> String {
            var r = URLRequest(url: try XCTUnwrap(URL(string: s)))
            r.httpMethod = "GET"
            AWSSigV4Signer(credentials: creds, region: .usEast1).sign(request: &r, body: Data(), date: date)
            return try XCTUnwrap(r.value(forHTTPHeaderField: "Authorization"))
        }
        XCTAssertEqual(try auth("https://bedrock.us-east-1.amazonaws.com/inference-profiles?typeEquals=SYSTEM_DEFINED&maxResults=1000"),
                       try auth("https://bedrock.us-east-1.amazonaws.com/inference-profiles?maxResults=1000&typeEquals=SYSTEM_DEFINED"))
    }
}
