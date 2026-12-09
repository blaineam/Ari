import Foundation
import SwiftUI
#if os(macOS)
import Network
import SystemConfiguration
#endif

// MARK: - Self-host loopback
//
// A Mac cannot reach its own Tailscale Serve address. Its MagicDNS name and its
// 100.x / fd7a: tailnet IPs resolve fine, but connections to them from the same
// machine never arrive. The owner's settings point Draw Things and Ollama at
// `http://<mac>.<tailnet>.ts.net:<port>` because those settings sync to the
// iPhone, which needs the tailnet name. On the Mac that hosts the services, the
// same URL is a dead end.
//
// So, on macOS only, the *connection target* is rewritten to 127.0.0.1 on the
// same port when the configured host turns out to be this Mac. The stored URL
// never changes. HTTPS is left alone: rewriting the host would change the SNI
// and the name the certificate is checked against.
//
// Ollama also needs the rewrite rather than a mere route change: on 127.0.0.1
// it refuses requests whose Host header isn't a localhost name.

/// Pure decision logic. Everything it knows about the machine is injected, so
/// tests can describe any network without touching the real one.
struct SelfHostMatcher: Equatable {
    /// This machine's interface addresses, canonical form (see `canonicalHost`).
    var interfaceAddresses: Set<String>
    /// Names that mean this machine: the hostname, `<LocalHostName>.local`, and
    /// the MagicDNS names its tailnet addresses reverse-resolve to.
    var ownNames: Set<String>

    init(interfaceAddresses: [String], ownNames: [String]) {
        self.interfaceAddresses = Set(interfaceAddresses.map(SelfHostMatcher.canonicalHost))
        self.ownNames = Set(ownNames.map(SelfHostMatcher.canonicalHost).filter { !$0.isEmpty })
    }

    /// True when `host` names this machine.
    ///
    /// - Parameter resolvedAddresses: what `host` resolves to. Ignored for IP
    ///   literals. Pass `[]` when resolution failed.
    func isThisMac(host rawHost: String, resolvedAddresses: [String]) -> Bool {
        let host = Self.canonicalHost(rawHost)
        guard !host.isEmpty else { return false }

        if Self.isIPLiteral(host) {
            return interfaceAddresses.contains(host)
        }

        if ownNames.contains(host) { return true }

        let resolved = resolvedAddresses.map(Self.canonicalHost)
        if !resolved.isEmpty {
            // Resolution is the authority: a name that resolves somewhere
            // else is somewhere else, whatever it looks like.
            return resolved.contains { interfaceAddresses.contains($0) }
        }

        // Resolution failed. A bare MagicDNS short name ("macbook") still counts
        // when it is the first label of one of our own names.
        if !host.contains(".") {
            return ownNames.contains { $0.split(separator: ".").first.map(String.init) == host }
        }
        return false
    }

    // MARK: Helpers

    /// Lowercase, no trailing dot, no IPv6 brackets or zone id, and IPv6
    /// literals in one canonical spelling so `FD7A:115C::1` matches `fd7a:115c::1`.
    static func canonicalHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // Round 12: a zone id exists only on an IPv6 literal; `localhost%.evil.com` is a (public) name, not `localhost`.
        if let percent = host.firstIndex(of: "%"), host[..<percent].contains(":") {
            host = String(host[..<percent])
        }
        if host.contains(":") {
            var storage = in6_addr()
            if inet_pton(AF_INET6, host, &storage) == 1 {
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &storage, &buffer, socklen_t(buffer.count)) != nil {
                    host = String(cString: buffer)
                }
            }
        }
        return host
    }

    static func isIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// Loopback already — nothing to rewrite.
    static func isLoopback(_ rawHost: String) -> Bool {
        let host = canonicalHost(rawHost)
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return (UInt32(bigEndian: v4.s_addr) >> 24) == 127
        }
        return false
    }

    /// Tailscale's address ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
    static func isTailnetAddress(_ rawHost: String) -> Bool {
        let host = canonicalHost(rawHost)
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            return value & 0xFFC0_0000 == 0x6440_0000
        }
        return host.hasPrefix("fd7a:115c:a1e0:")
    }
}

enum SelfHostLoopback {
    static let loopbackHost = "127.0.0.1"

    /// The URL to connect to when the configured host is this Mac: same scheme,
    /// port, path and query, host swapped for 127.0.0.1. Returns nil when no
    /// rewrite applies — not this Mac, already loopback, or HTTPS (rewriting
    /// would break SNI and certificate validation).
    static func rewrite(_ url: URL, isThisMac: Bool) -> URL? {
        guard isThisMac,
              url.scheme?.lowercased() == "http",
              let host = url.host, !SelfHostMatcher.isLoopback(host),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.host = loopbackHost
        return components.url
    }

    /// Whether a URL is even a candidate (worth resolving its host for).
    static func isCandidate(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host else { return false }
        return !SelfHostMatcher.isLoopback(host)
    }
}

#if os(macOS)

/// Gathers the machine's identity, caches per-host verdicts, and drops the
/// cache whenever the network path changes (Tailscale up/down, Wi-Fi switch).
final class SelfHostDetector: @unchecked Sendable {
    static let shared = SelfHostDetector()

    /// How the detector sees the machine. Swapped out in tests.
    struct Environment: Sendable {
        var interfaceAddresses: @Sendable () -> [String]
        var localNames: @Sendable () -> [String]
        var resolve: @Sendable (String) -> [String]
        var reverseResolve: @Sendable (String) -> [String]

        static let live = Environment(
            interfaceAddresses: { SystemNetworkInfo.interfaceAddresses() },
            localNames: { SystemNetworkInfo.localNames() },
            resolve: { SystemNetworkInfo.resolve($0) },
            reverseResolve: { SystemNetworkInfo.reverseResolve($0) }
        )
    }

    private let environment: Environment
    private let lock = NSLock()
    private var matcher: SelfHostMatcher?
    private var verdicts: [String: Bool] = [:]
    private var generation = 0
    private var monitor: NWPathMonitor?

    init(environment: Environment = .live, monitorNetwork: Bool = true) {
        self.environment = environment
        if monitorNetwork {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in self?.invalidate() }
            monitor.start(queue: DispatchQueue(label: "ari.selfhost.path", qos: .utility))
            self.monitor = monitor
        }
    }

    deinit { monitor?.cancel() }

    /// Forget everything; the next lookup re-reads interfaces and re-resolves.
    func invalidate() {
        lock.lock()
        matcher = nil
        verdicts.removeAll()
        generation += 1
        lock.unlock()
    }

    /// The cached verdict for `host`, if one exists. Never blocks — for UI.
    func cachedVerdict(for host: String) -> Bool? {
        let key = SelfHostMatcher.canonicalHost(host)
        lock.lock(); defer { lock.unlock() }
        return verdicts[key]
    }

    /// Whether `host` is this Mac. Blocks on DNS on a cache miss, so call it
    /// off the main thread (`isThisMac(_:) async` does that for you).
    func isThisMacBlocking(_ host: String) -> Bool {
        let key = SelfHostMatcher.canonicalHost(host)
        lock.lock()
        if let cached = verdicts[key] { lock.unlock(); return cached }
        let startGeneration = generation
        let existing = matcher
        lock.unlock()

        let matcher = existing ?? buildMatcher()
        let resolved = SelfHostMatcher.isIPLiteral(key) ? [] : environment.resolve(key)
        let verdict = matcher.isThisMac(host: key, resolvedAddresses: resolved)

        lock.lock()
        // A network change mid-lookup makes this answer stale; don't cache it.
        if generation == startGeneration {
            if self.matcher == nil { self.matcher = matcher }
            verdicts[key] = verdict
        }
        lock.unlock()
        return verdict
    }

    func isThisMac(_ host: String) async -> Bool {
        if let cached = cachedVerdict(for: host) { return cached }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: self.isThisMacBlocking(host))
            }
        }
    }

    private func buildMatcher() -> SelfHostMatcher {
        let addresses = environment.interfaceAddresses()
        var names = environment.localNames()
        // Our MagicDNS name is whatever our own tailnet address reverse-resolves to.
        for address in addresses where SelfHostMatcher.isTailnetAddress(address) {
            names.append(contentsOf: environment.reverseResolve(address))
        }
        return SelfHostMatcher(interfaceAddresses: addresses, ownNames: names)
    }
}

/// Thin wrappers over getifaddrs / getaddrinfo / getnameinfo.
enum SystemNetworkInfo {
    static func interfaceAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            if let numeric = numericHost(address) { result.append(numeric) }
        }
        return result
    }

    static func localNames() -> [String] {
        var names: [String] = []
        var buffer = [CChar](repeating: 0, count: 256)
        if gethostname(&buffer, buffer.count) == 0 {
            names.append(String(cString: buffer))
        }
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? {
            names.append(local)
            names.append(local + ".local")
        }
        return names
    }

    static func resolve(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &head) == 0, let first = head else { return [] }
        defer { freeaddrinfo(head) }
        var result: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ai_next }) {
            if let address = pointer.pointee.ai_addr, let numeric = numericHost(address) {
                result.append(numeric)
            }
        }
        return result
    }

    static func reverseResolve(_ address: String) -> [String] {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &head) == 0, let info = head else { return [] }
        defer { freeaddrinfo(head) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen,
                          &buffer, socklen_t(buffer.count), nil, 0, NI_NAMEREQD) == 0 else {
            return []
        }
        return [String(cString: buffer)]
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
        let length = socklen_t(address.pointee.sa_family == AF_INET6
            ? MemoryLayout<sockaddr_in6>.size
            : MemoryLayout<sockaddr_in>.size)
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cString: buffer)
    }
}

#endif

// MARK: - Connection targets

extension EndpointValidator {
    /// Validates `urlString` like `validateLocalServiceURL`, then, on macOS,
    /// swaps a host that is this Mac for 127.0.0.1. Use this for anything that
    /// actually opens a connection; keep `validateLocalServiceURL` for checks
    /// and display.
    static func connectionURL(_ urlString: String) async -> URL? {
        guard let validated = validateLocalServiceURL(urlString) else { return nil }
        return await connectionTarget(for: validated)
    }

    /// The URL to connect to for an already-validated URL.
    static func connectionTarget(for url: URL) async -> URL {
        #if os(macOS)
        guard SelfHostLoopback.isCandidate(url), let host = url.host else { return url }
        let isThisMac = await SelfHostDetector.shared.isThisMac(host)
        return SelfHostLoopback.rewrite(url, isThisMac: isThisMac) ?? url
        #else
        return url
        #endif
    }

    /// True when connections to `urlString` go to this Mac over loopback,
    /// judged from the cache only (never blocks). Drives the status-row note.
    static func connectsToThisMacViaLoopback(_ urlString: String) -> Bool {
        #if os(macOS)
        guard let url = validateLocalServiceURL(urlString),
              SelfHostLoopback.isCandidate(url),
              let host = url.host else { return false }
        return SelfHostDetector.shared.cachedVerdict(for: host) == true
        #else
        return false
        #endif
    }
}

// MARK: - Status-row note

/// "Connected (this Mac, via localhost)" under an endpoint's status row when
/// the configured host is this Mac and Ari is reaching it over loopback.
/// Renders nothing on iOS or when the host is elsewhere.
struct ThisMacLoopbackNote: View {
    let urlString: String
    @State private var viaLoopback = false

    var body: some View {
        Group {
            if viaLoopback {
                Label("Connected (this Mac, via localhost)", systemImage: "desktopcomputer")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .help("This address is this Mac's own (for example its Tailscale name), which a Mac can't connect to itself. Ari connects to 127.0.0.1 on the same port instead; the saved address is unchanged so your other devices keep using it.")
            }
        }
        .task(id: urlString) {
            #if os(macOS)
            if EndpointValidator.connectsToThisMacViaLoopback(urlString) {
                viaLoopback = true
                return
            }
            guard let configured = EndpointValidator.validateLocalServiceURL(urlString) else {
                viaLoopback = false
                return
            }
            let target = await EndpointValidator.connectionTarget(for: configured)
            viaLoopback = target != configured
            #endif
        }
    }
}
