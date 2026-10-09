//
//  SelfHostLoopbackTests.swift
//  AriTests
//
//  A Mac can't reach its own Tailscale Serve address, so on macOS Ari swaps a
//  configured host that is this Mac for 127.0.0.1. These cover the own-host
//  decision (with injected interfaces and resolver answers) and the rewrite.
//

import XCTest
@testable import Ari

final class SelfHostLoopbackTests: XCTestCase {

    // This Mac: LAN 192.168.1.20, tailnet 100.122.152.113 / fd7a:115c:a1e0::cd39:b2c,
    // MagicDNS name macbook.hawk-bowfin.ts.net, LocalHostName Blaines-MacBook-Pro.
    private let matcher = SelfHostMatcher(
        interfaceAddresses: [
            "127.0.0.1", "::1", "fe80::1%lo0",
            "192.168.1.20", "fe80::1c2a:3bff:fe4d:5e6f%en0",
            "100.122.152.113", "fd7a:115c:a1e0::cd39:b2c"
        ],
        ownNames: [
            "Blaines-MacBook-Pro.local", "Blaines-MacBook-Pro",
            "macbook.hawk-bowfin.ts.net."
        ]
    )

    // MARK: Own-host detection

    func testOwnTailnetIPv4IsThisMac() {
        XCTAssertTrue(matcher.isThisMac(host: "100.122.152.113", resolvedAddresses: []))
    }

    func testOwnTailnetIPv6IsThisMacInAnySpelling() {
        XCTAssertTrue(matcher.isThisMac(host: "fd7a:115c:a1e0::cd39:b2c", resolvedAddresses: []))
        XCTAssertTrue(matcher.isThisMac(host: "[FD7A:115C:A1E0:0:0:0:CD39:0B2C]", resolvedAddresses: []))
    }

    func testOwnMagicDNSNameByResolution() {
        XCTAssertTrue(matcher.isThisMac(host: "some-alias.hawk-bowfin.ts.net",
                                        resolvedAddresses: ["100.122.152.113"]))
    }

    func testOwnMagicDNSNameByNameEvenWhenResolutionFails() {
        XCTAssertTrue(matcher.isThisMac(host: "macbook.hawk-bowfin.ts.net", resolvedAddresses: []))
        XCTAssertTrue(matcher.isThisMac(host: "MacBook.Hawk-Bowfin.ts.net.", resolvedAddresses: []))
    }

    func testMagicDNSShortNameWhenUnresolved() {
        XCTAssertTrue(matcher.isThisMac(host: "macbook", resolvedAddresses: []))
    }

    func testShortNameThatResolvesElsewhereIsNotThisMac() {
        XCTAssertFalse(matcher.isThisMac(host: "macbook", resolvedAddresses: ["192.168.1.77"]))
    }

    func testLocalHostnameAndBonjourName() {
        XCTAssertTrue(matcher.isThisMac(host: "blaines-macbook-pro.local", resolvedAddresses: []))
        XCTAssertTrue(matcher.isThisMac(host: "Blaines-MacBook-Pro", resolvedAddresses: []))
    }

    func testOtherTailnetHostsAreNotThisMac() {
        XCTAssertFalse(matcher.isThisMac(host: "100.101.102.103", resolvedAddresses: []))
        XCTAssertFalse(matcher.isThisMac(host: "fd7a:115c:a1e0::1", resolvedAddresses: []))
        XCTAssertFalse(matcher.isThisMac(host: "nas.hawk-bowfin.ts.net",
                                         resolvedAddresses: ["100.101.102.103", "fd7a:115c:a1e0::1"]))
        XCTAssertFalse(matcher.isThisMac(host: "nas.hawk-bowfin.ts.net", resolvedAddresses: []))
    }

    func testLANAddresses() {
        XCTAssertTrue(matcher.isThisMac(host: "192.168.1.20", resolvedAddresses: []))
        XCTAssertFalse(matcher.isThisMac(host: "192.168.1.42", resolvedAddresses: []))
        XCTAssertFalse(matcher.isThisMac(host: "mac-studio.local", resolvedAddresses: ["192.168.1.42"]))
        XCTAssertTrue(matcher.isThisMac(host: "my-alias.lan", resolvedAddresses: ["192.168.1.20"]))
    }

    func testLinkLocalWithZoneMatches() {
        XCTAssertTrue(matcher.isThisMac(host: "fe80::1c2a:3bff:fe4d:5e6f%en0", resolvedAddresses: []))
    }

    func testTailnetRanges() {
        XCTAssertTrue(SelfHostMatcher.isTailnetAddress("100.64.0.1"))
        XCTAssertTrue(SelfHostMatcher.isTailnetAddress("100.127.255.254"))
        XCTAssertFalse(SelfHostMatcher.isTailnetAddress("100.128.0.1"))
        XCTAssertFalse(SelfHostMatcher.isTailnetAddress("100.63.255.255"))
        XCTAssertTrue(SelfHostMatcher.isTailnetAddress("fd7a:115c:a1e0::cd39:b2c"))
        XCTAssertFalse(SelfHostMatcher.isTailnetAddress("fd00::1"))
        XCTAssertFalse(SelfHostMatcher.isTailnetAddress("192.168.1.20"))
    }

    // MARK: Rewrite

    func testRewriteKeepsSchemePortPathAndQuery() {
        let url = URL(string: "http://macbook.hawk-bowfin.ts.net:11434/api/tags?x=1")!
        XCTAssertEqual(SelfHostLoopback.rewrite(url, isThisMac: true)?.absoluteString,
                       "http://127.0.0.1:11434/api/tags?x=1")
    }

    func testRewriteDrawThingsAndIPv6Host() {
        XCTAssertEqual(SelfHostLoopback.rewrite(URL(string: "http://macbook.hawk-bowfin.ts.net:7888")!,
                                                isThisMac: true)?.absoluteString,
                       "http://127.0.0.1:7888")
        XCTAssertEqual(SelfHostLoopback.rewrite(URL(string: "http://[fd7a:115c:a1e0::cd39:b2c]:7888/v1")!,
                                                isThisMac: true)?.absoluteString,
                       "http://127.0.0.1:7888/v1")
    }

    func testNoRewriteForOtherHosts() {
        XCTAssertNil(SelfHostLoopback.rewrite(URL(string: "http://nas.hawk-bowfin.ts.net:11434")!,
                                              isThisMac: false))
    }

    func testNoRewriteForHTTPS() {
        let url = URL(string: "https://macbook.hawk-bowfin.ts.net/v1")!
        XCTAssertNil(SelfHostLoopback.rewrite(url, isThisMac: true))
        XCTAssertFalse(SelfHostLoopback.isCandidate(url))
    }

    func testNoRewriteWhenAlreadyLoopback() {
        for raw in ["http://localhost:11434", "http://127.0.0.1:7888", "http://[::1]:1234", "http://127.0.0.2:80"] {
            XCTAssertNil(SelfHostLoopback.rewrite(URL(string: raw)!, isThisMac: true), raw)
            XCTAssertFalse(SelfHostLoopback.isCandidate(URL(string: raw)!), raw)
        }
    }

    #if os(macOS)
    // MARK: Detector (injected environment)

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func detector(resolves: Counter = Counter()) -> SelfHostDetector {
        SelfHostDetector(
            environment: .init(
                interfaceAddresses: { ["127.0.0.1", "192.168.1.20", "100.122.152.113"] },
                localNames: { ["Blaines-MacBook-Pro", "Blaines-MacBook-Pro.local"] },
                resolve: { host in
                    resolves.bump()
                    switch host {
                    case "macbook.hawk-bowfin.ts.net": return ["100.122.152.113"]
                    case "nas.hawk-bowfin.ts.net": return ["100.101.102.103"]
                    default: return []
                    }
                },
                reverseResolve: { address in
                    address == "100.122.152.113" ? ["macbook.hawk-bowfin.ts.net."] : []
                }
            ),
            monitorNetwork: false
        )
    }

    func testDetectorUsesReverseDNSForTailscaleName() {
        let d = detector()
        XCTAssertTrue(d.isThisMacBlocking("macbook"))          // short name, unresolved
        XCTAssertTrue(d.isThisMacBlocking("macbook.hawk-bowfin.ts.net"))
        XCTAssertFalse(d.isThisMacBlocking("nas.hawk-bowfin.ts.net"))
    }

    func testDetectorCachesAndInvalidates() {
        let resolves = Counter()
        let d = detector(resolves: resolves)
        XCTAssertNil(d.cachedVerdict(for: "macbook.hawk-bowfin.ts.net"))
        XCTAssertTrue(d.isThisMacBlocking("macbook.hawk-bowfin.ts.net"))
        XCTAssertTrue(d.isThisMacBlocking("MACBOOK.hawk-bowfin.ts.net."))
        XCTAssertEqual(resolves.count, 1)
        XCTAssertEqual(d.cachedVerdict(for: "macbook.hawk-bowfin.ts.net"), true)

        d.invalidate()
        XCTAssertNil(d.cachedVerdict(for: "macbook.hawk-bowfin.ts.net"))
        XCTAssertTrue(d.isThisMacBlocking("macbook.hawk-bowfin.ts.net"))
        XCTAssertEqual(resolves.count, 2)
    }

    func testIPLiteralsSkipDNS() {
        let resolves = Counter()
        let d = detector(resolves: resolves)
        XCTAssertTrue(d.isThisMacBlocking("100.122.152.113"))
        XCTAssertFalse(d.isThisMacBlocking("100.101.102.103"))
        XCTAssertEqual(resolves.count, 0)
    }

    /// The real machine: its own interface addresses are its own, and a
    /// public address is not.
    func testLiveInterfacesIncludeLoopbackAndRejectPublic() {
        let addresses = SystemNetworkInfo.interfaceAddresses()
        XCTAssertTrue(addresses.contains("127.0.0.1"))
        let live = SelfHostMatcher(interfaceAddresses: addresses, ownNames: [])
        XCTAssertFalse(live.isThisMac(host: "8.8.8.8", resolvedAddresses: []))
    }
    #endif
}
