//
//  SecurityRescan16Tests.swift
//  AriTests
//
//  Regression tests for the sixteenth security round: program-running config keys are judged by their EXACT stock spelling (`gpg.program = ./gpg`
//  runs a workspace executable on `git log`), symlinked subfolders are probed, the subfolder cap counts folders only, SHA-256 indexes are parsed
//  with their own layout, stalled LAN dials cannot pin the dial slots, a future-dated in-flight prompt is neither reaped at once nor immortal, and
//  malformed Bedrock frames are refused. The same corpus runs against the real /usr/bin/git in scripts/harness/run_trust.sh, where it fails on a5325bb.
//

import XCTest
import CryptoKit
@testable import Ari

@MainActor
final class SecurityRescan16Tests: XCTestCase {

    override func setUp() {
        super.setUp()
        WorkspaceTrust.usesMemoryStore = true
    }

    private func tempDir(_ name: String) -> String {
        let p = WorkspaceSeatbelt.realPath(NSTemporaryDirectory()) + "/\(name)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }

    // MARK: Exact spellings

    func testProgramAndPagerKeysNeedTheExactStockSpelling() {
        for evil in ["[gpg]\n\tprogram = ./gpg\n", "[gpg]\n\tprogram = /tmp/gpg\n", "[gpg]\n\tprogram = gpg --evil\n", "[gpg \"ssh\"]\n\tprogram = ./ssh-keygen\n",
                     "[core]\n\tpager = less $(touch x)\n", "[core]\n\tpager = ./less\n", "[core]\n\tpager = less -R | evil\n", "[pager]\n\tdiff = ./delta\n",
                     "[lfs \"extension.foo\"]\n\tclean = ./evil %f\n", "[core]\n\tsmudge = ./evil\n", "[diff]\n\tprocess = ./evil\n", "[protocol \"ext\"]\n\tallow = user\n"] {
            XCTAssertTrue(GitIntegrity.configRunsPrograms(evil), evil)
        }
        for fine in ["[gpg]\n\tprogram = gpg\n", "[gpg]\n\tprogram = gpg2\n", "[gpg \"ssh\"]\n\tprogram = ssh-keygen\n", "[core]\n\tpager = less -FRX\n", "[pager]\n\tdiff = delta\n",
                     "[bash]\n\tshowDirtyState = false\n", "[oh-my-zsh]\n\thide-status = 1\n", "[annex]\n\tuuid = x\n", "[protocol \"ext\"]\n\tallow = never\n"] {
            XCTAssertFalse(GitIntegrity.configRunsPrograms(fine), fine)
        }
    }

    // MARK: Subfolder probe

    func testSymlinkedEmbeddedRepositoryIsProbedAndOutsideLinksAreUnvouchable() throws {
        let fm = FileManager.default
        let outside = tempDir("ari-r16-evil")
        let proj = tempDir("ari-r16-proj")
        defer { try? fm.removeItem(atPath: outside); try? fm.removeItem(atPath: proj) }
        try fm.createDirectory(atPath: outside + "/.git", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: proj + "/link", withDestinationPath: outside)
        XCTAssertEqual(WorkspaceTrust.fingerprint(root: proj), "unvouchable")
        let entries = WorkspaceTrust.repositoryEntries(root: proj)
        XCTAssertEqual(entries?.count, 1)
        // control: a link to a folder holding no repository
        let plain = tempDir("ari-r16-plain"), proj2 = tempDir("ari-r16-proj2")
        defer { try? fm.removeItem(atPath: plain); try? fm.removeItem(atPath: proj2) }
        try fm.createSymbolicLink(atPath: proj2 + "/link", withDestinationPath: plain)
        XCTAssertEqual(WorkspaceTrust.fingerprint(root: proj2), "norepo")
    }

    func testTheSubfolderCapCountsFoldersNotFiles() throws {
        let root = tempDir("ari-r16-flat")
        defer { try? FileManager.default.removeItem(atPath: root) }
        for i in 0..<(WorkspaceTrust.maxSubfolders + 100) { FileManager.default.createFile(atPath: root + "/f\(i).dat", contents: nil) }
        XCTAssertEqual(WorkspaceTrust.fingerprint(root: root), "norepo")
    }

    // MARK: Index hash size

    private func makeIndex(hashSize: Int, entries: [(mode: UInt32, name: String)]) -> Data {
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        var d = Data("DIRC".utf8)
        d.append(contentsOf: be32(2)); d.append(contentsOf: be32(UInt32(entries.count)))
        for e in entries.sorted(by: { $0.name < $1.name }) {
            var entry = [UInt8](repeating: 0, count: 24)
            entry += be32(e.mode) + be32(0) + be32(0) + be32(0)
            entry += [UInt8](repeating: 1, count: hashSize)
            let n = Array(e.name.utf8)
            entry += [UInt8(n.count >> 8), UInt8(n.count & 0xff)] + n
            entry += [UInt8](repeating: 0, count: 8 - (entry.count % 8))
            d.append(contentsOf: entry)
        }
        d.append(hashSize == 20 ? Data(Insecure.SHA1.hash(data: d)) : Data(SHA256.hash(data: d)))
        return d
    }

    func testSha256IndexIsParsedWithItsOwnLayout() throws {
        let root = tempDir("ari-r16-idx")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeIndex(hashSize: 32, entries: [(0o100644, "a.txt"), (0o100644, "b/c.txt")]).write(to: URL(fileURLWithPath: root + "/ok"))
        XCTAssertFalse(WorkspaceTrust.indexHasGitlink(root + "/ok"))
        try makeIndex(hashSize: 32, entries: [(0o100644, "a.txt"), (0o160000, "vendor/x")]).write(to: URL(fileURLWithPath: root + "/link"))
        XCTAssertTrue(WorkspaceTrust.indexHasGitlink(root + "/link"))
        var bad = makeIndex(hashSize: 32, entries: [(0o100644, "a.txt")]); bad[bad.count - 1] ^= 0xFF
        try bad.write(to: URL(fileURLWithPath: root + "/bad"))
        XCTAssertTrue(WorkspaceTrust.indexHasGitlink(root + "/bad"), "a checksum that fits neither hash fails closed")
    }

    // MARK: LAN dials

    func testStalledDialsAreEvictedAndYoungOnesAreNot() {
        let full = (0..<LANPeerTransport.maxOutboundDials).map { (name: "ffffffff-ffff-ffff-ffff-ffffffffff0\($0)", age: TimeInterval(3 + $0)) }
        let v = LANPeerTransport.admitDial(dialing: full)
        XCTAssertTrue(v.admit)
        XCTAssertEqual(v.evict, "ffffffff-ffff-ffff-ffff-ffffffffff07", "the oldest stalled dial makes room")
        let young = full.map { (name: $0.name, age: TimeInterval(0.5)) }
        XCTAssertFalse(LANPeerTransport.admitDial(dialing: young).admit, "dials younger than the minimum age are not evicted")
        XCTAssertTrue(LANPeerTransport.admitDial(dialing: Array(full.prefix(3))).admit)
        XCTAssertNil(LANPeerTransport.admitDial(dialing: Array(full.prefix(3))).evict)
    }

    // MARK: Stale in-flight prompts

    func testFutureDatedInFlightPromptIsNeitherReapedAtOnceNorImmortal() {
        var p = QueuedPrompt(prompt: "x")
        p.status = .processing
        let now = Date()
        p.startedAt = now.addingTimeInterval(3600)
        p.lastActivityAt = nil
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(p, now: now), "first sight: the full timeout still runs")
        XCTAssertTrue(DispatchQueueProcessor.isStaleInFlight(p, now: now.addingTimeInterval(DispatchQueueProcessor.inFlightPromptTimeout + 5)), "not immortal")
        var fresh = QueuedPrompt(prompt: "y")
        fresh.status = .processing
        fresh.startedAt = now.addingTimeInterval(3600)
        fresh.lastActivityAt = now
        XCTAssertFalse(DispatchQueueProcessor.isStaleInFlight(fresh, now: now.addingTimeInterval(120)), "a fresh heartbeat keeps it alive")
    }

    // MARK: Bedrock frames

    func testBedrockFrameLengthsAreBounded() {
        XCTAssertFalse(CloudModelClient.bedrockFrameLengthsValid(totalLength: 0, headersLength: 0))
        XCTAssertFalse(CloudModelClient.bedrockFrameLengthsValid(totalLength: 15, headersLength: 0))
        XCTAssertFalse(CloudModelClient.bedrockFrameLengthsValid(totalLength: Int(UInt32.max), headersLength: 0))
        XCTAssertFalse(CloudModelClient.bedrockFrameLengthsValid(totalLength: 100, headersLength: 90))
        XCTAssertTrue(CloudModelClient.bedrockFrameLengthsValid(totalLength: 100, headersLength: 20))
    }
}
