//
//  ServerWake.swift
//  Ari
//
//  Wake-on-LAN for self-hosted AI servers. Before a generation or chat
//  request, a ComfyUI, LocalAI or Ollama server on the user's own network
//  that doesn't answer is sent a magic packet, and Ari waits for it.
//
//  Mac only: the packet has to be broadcast (a sleeping computer doesn't
//  reliably receive one addressed to its IP), and iOS allows broadcast only
//  with Apple's multicast entitlement, which Ari deliberately doesn't request.
//
//  Connection checks and model refreshes never wake anything.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum ServerWakeSettings {
    static let macAddressKey = "Server_Wake_MAC_Address"

    static var macAddress: String {
        get { UserDefaults.standard.string(forKey: macAddressKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: macAddressKey) }
    }
}

/// The Wake-on-LAN "magic packet": six 0xFF bytes, then the target's
/// hardware address sixteen times.
enum MagicPacket {
    /// Six bytes from `38:87:D5:DB:6A:B9`, `38-87-D5-DB-6A-B9` or the same
    /// without separators.
    static func hardwareAddress(_ text: String) -> [UInt8]? {
        let hex = text.filter { !":-. ".contains($0) }
        guard hex.count == 12, hex.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        guard bytes.contains(where: { $0 != 0 }), !bytes.allSatisfy({ $0 == 0xFF }) else { return nil }
        return bytes
    }

    static func packet(for address: [UInt8]) -> Data {
        Data([UInt8](repeating: 0xFF, count: 6) + Array([[UInt8]](repeating: address, count: 16).joined()))
    }

    /// Broadcasts the packet on every local network this computer is on.
    /// Returns whether at least one copy left.
    @discardableResult
    static func broadcast(_ packet: Data) -> Bool {
        let socketHandle = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketHandle >= 0 else { return false }
        defer { close(socketHandle) }
        var on: Int32 = 1
        setsockopt(socketHandle, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))

        var sent = false
        for destination in broadcastAddresses() {
            for port: UInt16 in [9, 7] {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr.s_addr = destination
                let count = packet.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(socketHandle, bytes.baseAddress, bytes.count, 0, $0,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if count == packet.count { sent = true }
            }
        }
        return sent
    }

    /// 255.255.255.255 plus each active interface's own broadcast address, so
    /// a Mac on both Wi-Fi and Ethernet reaches either. VPN tunnels have no
    /// broadcast address and are skipped.
    private static func broadcastAddresses() -> [in_addr_t] {
        var result: [in_addr_t] = [in_addr_t(0xFFFF_FFFF)]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let broadcast = entry.pointee.ifa_dstaddr else { continue }
            let value = broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if value != 0, !result.contains(value) { result.append(value) }
        }
        return result
    }
}

enum ServerWakeError: LocalizedError {
    case noAnswer

    var errorDescription: String? {
        String(localized: "Ari sent a wake signal, but the server didn't answer. Check that the computer can wake from your network and that its AI server is running.")
    }
}

struct ServerWake {
    enum Outcome: Equatable {
        /// Wake isn't set up, doesn't apply here, or the server answered.
        case notNeeded
        case woke
        case noAnswer
    }

    var isSupported: Bool = {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }()
    var macAddress: String = ServerWakeSettings.macAddress
    var waitLimit: TimeInterval = 90
    var pollDelay: TimeInterval = 2
    var resendInterval: TimeInterval = 10
    /// Whether anything at the address answered.
    var answers: (URL) async -> Bool = ServerWake.serverAnswers
    var send: (Data) -> Void = { MagicPacket.broadcast($0) }

    /// Only a server elsewhere on the user's own network can be woken.
    static func canWake(host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return false }
        return EndpointValidator.isLocalOrPrivateHost(host)
    }

    @discardableResult
    func wakeIfAsleep(_ server: URL, onWaking: @escaping () async -> Void = {}) async throws -> Outcome {
        guard isSupported, let address = MagicPacket.hardwareAddress(macAddress),
              let host = server.host, Self.canWake(host: host) else { return .notNeeded }
        if await answers(server) { return .notNeeded }
        try Task.checkCancellation()
        await onWaking()

        let packet = MagicPacket.packet(for: address)
        let started = Date()
        var lastSent = Date.distantPast
        while Date().timeIntervalSince(started) < waitLimit {
            if Date().timeIntervalSince(lastSent) >= resendInterval {
                send(packet)
                lastSent = Date()
            }
            try await Task.sleep(nanoseconds: UInt64(pollDelay * 1_000_000_000))
            if await answers(server) { return .woke }
        }
        return .noAnswer
    }

    /// `wakeIfAsleep`, failing with an explanation when nothing came back.
    func prepare(_ server: URL, onWaking: @escaping () async -> Void = {}) async throws {
        if try await wakeIfAsleep(server, onWaking: onWaking) == .noAnswer { throw ServerWakeError.noAnswer }
    }

    /// A failure that means the computer itself may be asleep. A refused or
    /// dropped connection means it is awake with the server stopped, which a
    /// wake signal can't help.
    static func suggestsAsleep(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotFindHost, .dnsLookupFailed:
            return true
        case .cannotConnectToHost:
            let code = (error as NSError).userInfo["_kCFStreamErrorCodeKey"] as? Int
            return code != Int(ECONNREFUSED)
        default:
            return false
        }
    }

    private static func serverAnswers(_ server: URL) async -> Bool {
        var request = URLRequest(url: server)
        request.timeoutInterval = 4
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            _ = try await UnpinnedSession.shared.data(for: request)
            return true
        } catch {
            return !suggestsAsleep(error)
        }
    }
}
