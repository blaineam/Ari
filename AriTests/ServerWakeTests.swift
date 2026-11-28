//
//  ServerWakeTests.swift
//  AriTests
//
//  Wake-on-LAN: the packet, which servers qualify, which failures mean
//  "asleep", and the send-and-wait loop. No test touches the network.
//

import XCTest
@testable import Ari

final class ServerWakeTests: XCTestCase {

    private let server = URL(string: "http://gpu.local:8188")!

    /// A stand-in server that starts answering on the nth look.
    private final class Server: @unchecked Sendable {
        var looks = 0
        var sent: [Data] = []
        let answersFrom: Int?
        init(answersFrom: Int?) { self.answersFrom = answersFrom }
        func look() -> Bool {
            looks += 1
            return answersFrom.map { looks >= $0 } ?? false
        }
    }

    private func wake(_ fake: Server, supported: Bool = true, mac: String = "38:87:D5:DB:6A:B9") -> ServerWake {
        var wake = ServerWake()
        wake.isSupported = supported
        wake.macAddress = mac
        wake.pollDelay = 0.001
        wake.waitLimit = 0.05
        wake.resendInterval = 0.01
        wake.answers = { _ in fake.look() }
        wake.send = { fake.sent.append($0) }
        return wake
    }

    func testHardwareAddressAcceptsTheUsualSpellings() {
        let expected: [UInt8] = [0x38, 0x87, 0xD5, 0xDB, 0x6A, 0xB9]
        for text in ["38:87:D5:DB:6A:B9", "38-87-d5-db-6a-b9", "3887D5DB6AB9", " 3887.d5db.6ab9 "] {
            XCTAssertEqual(MagicPacket.hardwareAddress(text), expected, text)
        }
        for text in ["", "38:87:D5:DB:6A", "38:87:D5:DB:6A:B9:00", "38:87:D5:DB:6A:BG",
                     "00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF", "10.0.0.218"] {
            XCTAssertNil(MagicPacket.hardwareAddress(text), text)
        }
    }

    func testMagicPacketIsSixFFThenTheAddressSixteenTimes() {
        let address: [UInt8] = [1, 2, 3, 4, 5, 6]
        let packet = [UInt8](MagicPacket.packet(for: address))
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(Array(packet[0..<6]), [UInt8](repeating: 0xFF, count: 6))
        for repeatIndex in 0..<16 {
            let start = 6 + repeatIndex * 6
            XCTAssertEqual(Array(packet[start..<start + 6]), address)
        }
    }

    func testOnlyAnotherMachineOnTheLocalNetworkCanBeWoken() {
        for host in ["gpu.local", "10.0.0.218", "192.168.1.20", "gaming-rig", "pc.tail1234.ts.net"] {
            XCTAssertTrue(ServerWake.canWake(host: host), host)
        }
        for host in ["localhost", "127.0.0.1", "::1", "api.openai.com", "8.8.8.8"] {
            XCTAssertFalse(ServerWake.canWake(host: host), host)
        }
    }

    func testOnlySilenceCountsAsAsleep() {
        for code in [URLError.Code.timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost] {
            XCTAssertTrue(ServerWake.suggestsAsleep(URLError(code)), "\(code)")
        }
        let refused = URLError(.cannotConnectToHost, userInfo: ["_kCFStreamErrorCodeKey": Int(ECONNREFUSED)])
        XCTAssertFalse(ServerWake.suggestsAsleep(refused), "refused means awake with the server stopped")
        for code in [URLError.Code.networkConnectionLost, .notConnectedToInternet, .badServerResponse, .cancelled] {
            XCTAssertFalse(ServerWake.suggestsAsleep(URLError(code)), "\(code)")
        }
    }

    func testAnAwakeServerIsLeftAlone() async throws {
        let fake = Server(answersFrom: 1)
        var announced = false
        let outcome = try await wake(fake).wakeIfAsleep(server) { announced = true }
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertTrue(fake.sent.isEmpty)
        XCTAssertFalse(announced)
    }

    func testASleepingServerIsSentThePacketAndAwaited() async throws {
        let fake = Server(answersFrom: 4)
        var announced = 0
        let outcome = try await wake(fake).wakeIfAsleep(server) { announced += 1 }
        XCTAssertEqual(outcome, .woke)
        XCTAssertEqual(announced, 1)
        XCTAssertEqual(fake.sent.first?.count, 102)
        XCTAssertEqual(fake.looks, 4)
    }

    func testASilentServerGetsRepeatedPacketsThenAnExplanation() async {
        let fake = Server(answersFrom: nil)
        do {
            try await wake(fake).prepare(server)
            XCTFail("expected an error")
        } catch ServerWakeError.noAnswer {
            XCTAssertGreaterThan(fake.sent.count, 1)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testNothingHappensWithoutSupportAnAddressOrALocalServer() async throws {
        let fake = Server(answersFrom: nil)
        let unsupported = try await wake(fake, supported: false).wakeIfAsleep(server)
        let unset = try await wake(fake, mac: "").wakeIfAsleep(server)
        let remote = try await wake(fake).wakeIfAsleep(URL(string: "https://api.openai.com")!)
        let local = try await wake(fake).wakeIfAsleep(URL(string: "http://127.0.0.1:11434")!)
        XCTAssertEqual([unsupported, unset, remote, local], [.notNeeded, .notNeeded, .notNeeded, .notNeeded])
        XCTAssertEqual(fake.looks, 0)
        XCTAssertTrue(fake.sent.isEmpty)
    }

    func testStoppingEndsTheWait() async throws {
        let fake = Server(answersFrom: nil)
        var wake = wake(fake)
        wake.waitLimit = 30
        let server = self.server
        let task = Task { [wake] in try await wake.wakeIfAsleep(server) }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
    }
}
