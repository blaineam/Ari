//
//  LANPeerTransport.swift
//  Ari
//
//  Direct device-to-device transport for remote dispatch, over the local
//  network, bypassing Apple's servers entirely when both devices are on the
//  same Wi-Fi.
//
//  WHY THIS EXISTS
//  iCloud Drive is not a streaming transport — it propagates a rewritten file
//  on its own schedule, which is anywhere from seconds to minutes. CloudKit
//  push is far better (a few hundred ms) but it is still a round trip to a
//  datacenter and back, and it is rate-limited and quota-bearing. On the same
//  Wi-Fi, a direct TCP connection delivers in single-digit milliseconds, which
//  is the difference between "remote dispatch shows progress" and "remote
//  dispatch feels local".
//
//  RELATIONSHIP TO THE CLOUD PATHS
//  This is a pure accelerator and never the system of record. Every payload it
//  carries is also published over CloudKit or written to the iCloud container,
//  and receivers are idempotent (sequence numbers on stream deltas, id-keyed
//  merges on conversations), so a message arriving twice — once over LAN, once
//  over CloudKit — is harmless, and a LAN message never arriving costs nothing
//  but latency.
//
//  WHAT IT CARRIES
//  `heartbeat` (device presence), `queue` (dispatch prompts), `assistantDelta`
//  (streaming tokens), `imageProgress`, `codeSession` (executor metrics),
//  `conversationSync` (a conversation id: "your copy is stale, re-read the
//  file"), `conversationPayload` (the conversation itself) and the three
//  attachment messages — `attachmentManifest`, `attachmentRequest`,
//  `attachmentChunk` — that carry the bytes a conversation's messages point at.
//
//  `conversationPayload` is the one place where the LAN carries content that
//  no other transport carries in full: CloudKit's 90KB record budget can't hold
//  a conversation with any history, so over the cloud the content only ever
//  travels as the iCloud Drive file, which propagates on its own schedule.
//  `ConversationPayloadSync` owns the format and the merge; the poke ships
//  alongside every payload so a peer that can't apply one still re-reads.
//
//  `AttachmentLANSync` owns the attachment half. It is the only thing here
//  that moves bulk data, and it does it under its own rules: a 16MB per-file
//  ceiling above which iCloud is left to it, 128KB chunks sent one at a time
//  and gated on the transport reporting the previous one processed, and a
//  content hash the receiver checks before anything is written into place.
//
//  WHAT IT DELIBERATELY DOES NOT CARRY
//  Whole files in one frame, and anything a peer didn't ask for. Conversation
//  payloads are capped at 512KB and trimmed to a trailing window of messages
//  before they get near that; drafts — unsent typing — are stripped, because
//  they belong to the device they were typed on; generation progress has its
//  own metadata-only path (`imageProgress`). Attachment bytes move only after
//  the receiving device has said which files it is missing, so nothing is ever
//  pushed twice. Anything that won't fit falls back to the poke and the file.
//
//  SECURITY
//  Connections are TLS with a pre-shared key held in the iCloud Keychain
//  (`kSecAttrSynchronizable`), so the key is present on exactly the devices
//  signed into the user's iCloud account and nowhere else. A device that can't
//  produce the key fails the TLS handshake and never reaches the message layer.
//  This is the same trust boundary the iCloud-container transport already
//  assumes, enforced cryptographically rather than by reachability.
//

import Foundation
import Network
import CryptoKit
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Wire format

/// One framed message. Mirrors the CloudKit signal shape so both transports
/// feed the same receivers.
private struct LANMessage: Codable {
    var type: String
    var sourceDeviceID: String
    /// Base64 so arbitrary payload bytes survive JSON.
    var payloadBase64: String?

    var payload: Data? {
        guard let payloadBase64 else { return nil }
        return Data(base64Encoded: payloadBase64)
    }
}

// MARK: - Transport

final class LANPeerTransport {

    static let shared = LANPeerTransport()

    /// Users who don't want the app touching the local network at all can turn
    /// this off; everything then runs on CloudKit + iCloud Drive exactly as
    /// before. Defaults on — the app already declares local-network use for
    /// Ollama/LM Studio, so this adds no new permission surface in practice.
    static let enabledDefaultsKey = "LANPeerTransportEnabled"

    private static let serviceType = "_ari-dispatch._tcp"
    private static let pskKeychainKey = "ari-lan-psk"

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "lan-transport")
    private let queue = DispatchQueue(label: "com.ari.lan-transport")

    private var lastBroadcastHadPeers: Bool?
    private var restartPending = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    /// Established outbound + inbound connections, keyed by an opaque local id.
    private var connections: [UUID: NWConnection] = [:]
    /// Peers we already have a connection to, so browse updates don't stack up
    /// duplicate dials to the same device.
    private var dialedEndpoints: Set<String> = []
    /// Round 15: outbound dials are bounded. A device on the same Wi-Fi can advertise hundreds of `_ari-dispatch._tcp` services under made-up names; each
    /// was dialed, failed its TLS-PSK handshake, was forgotten and dialed again on the next browse update (a standing handshake loop).
    static let maxOutboundDials = 8
    /// Round 16: outbound dials that have not reached `.ready`, by peer name. ONLY these count against `maxOutboundDials` (round 15 counted every entry of
    /// `dialedEndpoints`, so eight advertised services that accept TCP and stall pinned every slot for good) and every one has a deadline
    /// (`handshakeDeadline`); when the table is full the oldest stalled dial older than `minDialAgeToEvict` makes room for a newcomer.
    private var dialing: [String: (id: UUID, since: Date, connection: NWConnection)] = [:]
    static let minDialAgeToEvict: TimeInterval = 2
    /// Pure: whether a new dial is admitted and which stalled dial (oldest first, at least `minAge` old) is cancelled to make room.
    static func admitDial(dialing: [(name: String, age: TimeInterval)], max: Int = maxOutboundDials, minAge: TimeInterval = minDialAgeToEvict) -> (admit: Bool, evict: String?) {
        if dialing.count < max { return (true, nil) }
        if let victim = dialing.filter({ $0.age >= minAge }).max(by: { $0.age < $1.age }) { return (true, victim.name) }
        return (false, nil)
    }
    /// Failed handshakes per peer name and the earliest time that name may be dialed again.
    private var dialFailures: [String: Int] = [:]
    private var dialNotBefore: [String: Date] = [:]
    /// 30 s after the first failure, doubling, at most 10 minutes.
    static func dialBackoff(failures: Int) -> TimeInterval { min(600, 30 * pow(2, Double(max(0, min(failures, 10) - 1)))) }
    /// A Bonjour service name Ari dials: a device id (UUID).
    static func isDialableName(_ name: String) -> Bool { UUID(uuidString: name) != nil }
    private var isStarted = false
    private var psk: Data?

    /// Delivered on the main actor. Set by `start()` to the same callbacks the
    /// CloudKit signals use.
    var onMessage: ((String, Data?) -> Void)?

    /// Identity and key, normally this device's and the iCloud Keychain's.
    /// A test instance carries its own of both, never advertises over Bonjour,
    /// never routes into the app's receivers, and listens on loopback only, so
    /// two of them can talk to each other inside one test process.
    private let injectedDeviceID: String?
    private let injectedPSK: Data?
    private let isAppInstance: Bool
    private var deviceID: String { injectedDeviceID ?? DeviceIdentification.deviceID }

    private init() {
        injectedDeviceID = nil
        injectedPSK = nil
        isAppInstance = true
    }

    /// Test seam: a transport that is not the app's. `onMessage` is the only
    /// place what it receives goes.
    init(deviceID: String, psk: Data, onMessage: @escaping (String, Data?) -> Void) {
        injectedDeviceID = deviceID
        injectedPSK = psk
        isAppInstance = false
        self.onMessage = onMessage
    }

    /// The port the listener was given, once it is ready.
    var listeningPort: UInt16? {
        queue.sync { listener?.port?.rawValue }
    }

    /// How many peer connections are live.
    var connectedPeerCount: Int {
        queue.sync { connections.count }
    }

    /// Whether a dial to this peer name is outstanding or connected.
    func hasDialed(_ peerName: String) -> Bool {
        queue.sync { dialedEndpoints.contains(peerName) }
    }

    /// Dial a peer at a known address instead of one found by browsing.
    /// Goes through exactly the rules a browse result does — never ourselves,
    /// one connection per peer, and only the smaller id dials.
    func connect(toHost host: String, port: UInt16, peerName: String) {
        guard let port = NWEndpoint.Port(rawValue: port) else { return }
        queue.async { [self] in
            considerDial(peerName: peerName, endpoint: .hostPort(host: NWEndpoint.Host(host), port: port))
        }
    }

    /// Which side of a pair opens the connection. Both devices see each other
    /// and would otherwise dial simultaneously, leaving two half-used
    /// connections; the lexicographically smaller id dials, the other listens.
    static func shouldDial(localID: String, peerName: String) -> Bool {
        localID < peerName
    }

    // MARK: Lifecycle

    /// Tear down and re-establish the listener and browser.
    ///
    /// There was no lifecycle handling here at all. iOS tears down NWBrowser
    /// and NWListener when the app backgrounds — which surfaces as
    /// `DefunctConnection` and a reset socket — and because `start()` returns
    /// early on `isStarted`, which stays true, nothing ever re-established
    /// them. The LAN path worked immediately after launch and then died at the
    /// first backgrounding, permanently, silently falling back to CloudKit.
    func restart() {
        queue.async { [self] in
            guard isStarted else { return }
            listener?.cancel(); listener = nil
            browser?.cancel(); browser = nil
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            lastBroadcastHadPeers = nil
            startListener()
            if isAppInstance { startBrowser() }
            DispatchDiagnosticLog.log("LAN restarted")
        }
    }

    /// Restart only when there is nothing live. Coming back to the foreground
    /// with a healthy listener and a connected peer needs no intervention, and
    /// restarting anyway drops a working connection.
    private func restartIfUnhealthy() {
        queue.async { [self] in
            guard isStarted else { return }
            if listener != nil, browser != nil, !connections.isEmpty { return }
            restart()
        }
    }

    /// Coalesced restart, so a burst of failures produces one attempt.
    private func scheduleRestart() {
        queue.async { [self] in
            guard !restartPending else { return }
            restartPending = true
            queue.asyncAfter(deadline: .now() + 2) { [self] in
                restartPending = false
                restart()
            }
        }
    }

    /// Re-establish when the app comes back to the foreground.
    private func observeLifecycle() {
        // ONE notification. Observing both didBecomeActive and
        // willEnterForeground restarted the transport twice within seconds of
        // each foreground, tearing down a working connection to rebuild it.
        #if os(iOS)
        let name = UIApplication.didBecomeActiveNotification
        #else
        let name = NSApplication.didBecomeActiveNotification
        #endif
        NotificationCenter.default.addObserver(
            forName: name, object: nil, queue: .main
        ) { [weak self] _ in
            self?.restartIfUnhealthy()
        }
    }

    func start() {
        // Screenshot mode: no LAN advertising/browsing, and no PSK (keychain).
        if AriScreenshotMode.isActive { return }
        queue.async { [self] in
            guard !isStarted else { return }
            guard UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) == nil
                    || UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey) else {
                log.notice("DISABLED by user preference")
                DispatchDiagnosticLog.log("LAN NOT started: disabled by user preference")
                return
            }
            guard let key = injectedPSK ?? Self.loadOrCreatePSK() else {
                // No iCloud Keychain access (locked device, no account). The
                // cloud paths still work; try again on the next launch.
                log.notice("NO-PSK — LAN transport not started, using CloudKit only")
                DispatchDiagnosticLog.log("LAN NOT started: no pre-shared key (iCloud Keychain unavailable) — CloudKit only")
                return
            }
            psk = key
            isStarted = true
            guard isAppInstance else {
                startListener()
                return
            }
            DispatchQueue.main.async { [weak self] in self?.observeLifecycle() }

            // Route into the same handlers the CloudKit signals feed.
            onMessage = { type, payload in
                Self.routeIncoming(type: type, payload: payload)
            }

            startListener()
            startBrowser()
            log.notice("STARTED device=\(self.deviceID, privacy: .public)")
            DispatchDiagnosticLog.log("LAN started, device=\(self.deviceID)")
        }
    }

    /// Hand a frame received from a peer to the handler for its type — the
    /// same handlers the CloudKit signals feed. Static so the routing table can
    /// be exercised without a Bonjour-advertising transport.
    static func routeIncoming(type: String, payload: Data?) {
        // Attachment traffic is handled entirely off the main actor,
        // before the hop below. A 128KB chunk decoded and appended on
        // the main thread several times a second is exactly the cost
        // this transport exists to avoid imposing on the UI, and none
        // of it needs `ChatModel` — only the filesystem.
        switch type {
        case "attachmentManifest", "attachmentRequest", "attachmentChunk":
            AttachmentLANSync.shared.handle(type: type, payload: payload)
            return
        default:
            break
        }
        Task { @MainActor in
            switch type {
            case "assistantDelta":
                AssistantStreamSync.shared.applyRemote(payload)
            case "queue":
                await DispatchQueueProcessor.shared.handleSignalWithPayload(payload)
            case "heartbeat":
                await AriHelpersRegistry.shared.handleHeartbeatSignal(payload)
            case "imageProgress":
                ImageProgressSync.shared.applyRemote(payload)
            case "conversationSync":
                guard let payload,
                      let contextID = String(data: payload, encoding: .utf8) else { return }
                NotificationCenter.default.post(
                    name: .cloudKitConversationSyncSignal,
                    object: nil,
                    userInfo: ["contextID": contextID]
                )
            case "conversationPayload":
                ConversationPayloadSync.shared.applyRemote(payload)
            case "codeSession":
                var userInfo: [String: Any] = [:]
                if let payload { userInfo["payloadData"] = payload }
                NotificationCenter.default.post(
                    name: .cloudKitCodeSessionSignal,
                    object: nil,
                    userInfo: userInfo.isEmpty ? nil : userInfo
                )
            case TerminalMirrorSettings.outputType, TerminalMirrorSettings.snapshotType:
                RemoteTerminalDirectory.shared.applyRemote(type: type, payload: payload)
            case TerminalMirrorSettings.inputType, TerminalMirrorSettings.resizeType, TerminalMirrorSettings.resyncType:
                #if os(macOS)
                TerminalMirrorPublisher.shared.handleIncoming(type: type, payload: payload)
                #endif
            default:
                break
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            browser?.cancel()
            browser = nil
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            dialedEndpoints.removeAll()
            for d in dialing.values { d.connection.cancel() }
            dialing.removeAll()
            isStarted = false
            log.notice("STOPPED")
        }
    }

    // MARK: Sending

    /// Fire-and-forget send to every connected peer.
    ///
    /// Safe to call from any thread and safe to call when the transport never
    /// started — it simply does nothing, and the CloudKit publish that always
    /// accompanies it carries the message instead.
    /// Whether a peer connection is live right now. Lets callers that throttle
    /// for CloudKit's sake publish at a LAN-appropriate cadence instead.
    var hasConnectedPeers: Bool {
        queue.sync { !connections.isEmpty }
    }

    /// Fire-and-forget, or completion-gated when the caller passes one.
    ///
    /// `completion` runs once the transport has processed the frame for every
    /// peer (immediately when there are none). Bulk senders use it to keep
    /// exactly one frame in the send queue instead of dumping a whole file's
    /// worth in at once — an interactive frame then waits behind one chunk
    /// rather than behind a hundred of them.
    func broadcast(type: String, payload: Data?, completion: (() -> Void)? = nil) {
        queue.async { [self] in
            guard isStarted, !connections.isEmpty else {
                completion?()
                return
            }

            let message = LANMessage(
                type: type,
                sourceDeviceID: deviceID,
                payloadBase64: payload?.base64EncodedString()
            )
            guard let body = try? JSONEncoder().encode(message) else {
                completion?()
                return
            }

            // 4-byte big-endian length prefix, then the body.
            var frame = Data()
            var length = UInt32(body.count).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(body)

            // Counted on the transport queue, which every completion hops back
            // to, so `completion` fires exactly once and only after the last
            // peer's send is through. The queue is captured directly rather
            // than through `self`: a completion that never fires because the
            // transport went away would stall a chunked transfer forever, and
            // "the send stopped halfway" is not a failure worth inventing.
            let completionQueue = queue
            var outstanding = connections.count
            for (id, connection) in connections {
                connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.log.error("SEND-FAILED: \(error.localizedDescription, privacy: .public)")
                        self?.drop(id)
                    }
                    guard let completion else { return }
                    completionQueue.async {
                        outstanding -= 1
                        if outstanding <= 0 { completion() }
                    }
                })
            }
            log.debug("BROADCAST type=\(type, privacy: .public) peers=\(self.connections.count, privacy: .public) bytes=\(frame.count, privacy: .public)")
            // The failure mode that looks like "LAN is on but nothing is fast":
            // started, listening, connected to nobody, so every payload quietly
            // falls back to the cloud. Say so, once per transition.
            let hasPeers = self.connections.count > 0
            if hasPeers != self.lastBroadcastHadPeers {
                self.lastBroadcastHadPeers = hasPeers
                DispatchDiagnosticLog.log(hasPeers
                    ? "LAN broadcasting to \(self.connections.count) peer(s)"
                    : "LAN has NO peers — every message is going over CloudKit instead")
            }
        }
    }

    // MARK: Listener

    private func startListener() {
        do {
            let parameters = makeParameters()
            if !isAppInstance {
                // A test instance is reachable from this machine only.
                parameters.requiredInterfaceType = .loopback
            }
            let listener = try NWListener(using: parameters)
            if isAppInstance {
                listener.service = NWListener.Service(
                    name: DeviceIdentification.deviceID,
                    type: Self.serviceType
                )
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.adopt(connection, outbound: false)
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let error):
                    self?.log.error("LISTENER-FAILED: \(error.localizedDescription, privacy: .public)")
                case .ready:
                    self?.log.notice("LISTENER-READY")
                    DispatchDiagnosticLog.log("LAN listener ready")
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log.error("LISTENER-INIT-FAILED: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Browser

    private func startBrowser() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(
            for: .bonjour(type: Self.serviceType, domain: nil),
            using: parameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            DispatchDiagnosticLog.log("LAN browser sees \(results.count) peer service(s)")
            self?.handleBrowse(results)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.log.error("BROWSER-FAILED: \(error.localizedDescription, privacy: .public)")
                DispatchDiagnosticLog.log("LAN browser FAILED: \(error.localizedDescription) — restarting")
                self?.scheduleRestart()
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func handleBrowse(_ results: Set<NWBrowser.Result>) {
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint, Self.isDialableName(name) else { continue }
            considerDial(peerName: name, endpoint: result.endpoint)
        }
    }

    /// Dial a discovered peer if the rules say this side should. Runs on the
    /// transport queue.
    private func considerDial(peerName name: String, endpoint: NWEndpoint) {
        // Never dial ourselves. The listener advertises under this device's
        // own id, so without this the app connects to itself and every
        // broadcast echoes straight back into its own receivers.
        guard name != deviceID else { return }

        // One connection per peer. Browse results are re-delivered in full
        // on every change, so an unguarded dial here opens a new socket
        // every time any device on the network appears or disappears.
        guard !dialedEndpoints.contains(name) else { return }

        // Deterministic tie-break: both devices see each other and would
        // otherwise dial simultaneously, leaving two half-used connections.
        // The lexicographically smaller id dials; the other one listens.
        guard Self.shouldDial(localID: deviceID, peerName: name) else { return }

        // Round 15: at most `maxOutboundDials` in flight, and a name whose handshake failed waits out its backoff.
        if let notBefore = dialNotBefore[name], notBefore > Date() { return }
        let now = Date()
        let verdict = Self.admitDial(dialing: dialing.map { (name: $0.key, age: now.timeIntervalSince($0.value.since)) })
        guard verdict.admit else { return }
        if let victim = verdict.evict { abandonDial(victim) }

        dialedEndpoints.insert(name)
        let connection = NWConnection(to: endpoint, using: makeParameters())
        adopt(connection, outbound: true, peerName: name)
    }

    /// Cancels a dial that never reached `.ready` and makes its name wait out a backoff (a stalled or silent service is not retried at once).
    private func abandonDial(_ name: String) {
        guard let d = dialing.removeValue(forKey: name) else { return }
        dialedEndpoints.remove(name)
        if dialFailures.count < 256 || dialFailures[name] != nil {
            let n = (dialFailures[name] ?? 0) + 1
            dialFailures[name] = n
            dialNotBefore[name] = Date().addingTimeInterval(Self.dialBackoff(failures: n))
        }
        DispatchDiagnosticLog.log("LAN peer dial abandoned (no handshake in time) \(name)")
        d.connection.cancel()
    }

    // MARK: Connections

    /// Inbound connections that have not finished the TLS-PSK handshake. Anyone on the LAN can open a TCP connection
    /// without a key; each one used to be kept forever, so thousands of silent connections exhausted file descriptors.
    private var pendingInbound: Set<UUID> = []
    /// The same connections in arrival order, with where they came from and the connection to cancel on eviction.
    private var pendingOrder: [(id: UUID, host: String, since: Date, connection: NWConnection)] = []
    static let maxPendingInbound = 8
    /// One address may hold this many unfinished handshakes: eight silent sockets from one host used to lock every
    /// real peer out of the inbound side for as long as it kept reconnecting.
    static let maxPendingPerHost = 2

    /// A connection younger than this is not evicted to make room (round 10): an attacker that opens connections from rotating
    /// IPv6 addresses used to evict the real peer's mid-handshake socket with every new one.
    static let minPendingAgeToEvict: TimeInterval = 2
    /// Pending connections allowed per IPv6 /64 (the devices of one home share it); an IPv4 address is `maxPendingPerHost`.
    static let maxPendingPerIPv6Prefix = 4

    /// The key unauthenticated connections are counted under: an IPv4 address as is, an IPv6 address by its /64 prefix (the scope id
    /// stripped, `::ffff:a.b.c.d` read as the IPv4 address), so one machine cannot spread over unlimited source addresses.
    static func hostKey(_ host: String) -> String {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%"), h[..<pct].contains(":") { h = String(h[..<pct]) }
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        guard h.contains(":") else { return h }
        if h.hasPrefix("::ffff:"), h.contains(".") { return String(h.dropFirst("::ffff:".count)) }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, h, &addr) == 1 else { return h }
        let bytes = withUnsafeBytes(of: &addr) { Array($0) }
        return "v6:" + bytes.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Unchanged signature (ages unknown, so every connection may be evicted).
    static func admitInbound(waiting: [(id: UUID, host: String)], from host: String, maxTotal: Int = maxPendingInbound, maxPerHost: Int = maxPendingPerHost) -> (admit: Bool, evict: UUID?) {
        admitInbound(waitingWithAge: waiting.map { (id: $0.id, host: $0.host, age: TimeInterval.infinity) }, from: host, maxTotal: maxTotal, maxPerHost: maxPerHost)
    }

    /// Decides whether a new unauthenticated inbound connection from `host` is admitted, and which waiting one (if any)
    /// is dropped to make room. Hosts are counted by `hostKey`. A key over its cap loses its OLDEST waiting connection; when
    /// the whole table is full the oldest connection of the key with the MOST waiting connections goes (the flooder, never the
    /// lone real peer). A connection younger than `minPendingAgeToEvict` is never the victim: when every candidate is young the
    /// NEWCOMER is refused instead. Pure: tested without a network.
    static func admitInbound(waitingWithAge waiting: [(id: UUID, host: String, age: TimeInterval)], from host: String, maxTotal: Int = maxPendingInbound, maxPerHost: Int = maxPendingPerHost,
                             minAge: TimeInterval = minPendingAgeToEvict) -> (admit: Bool, evict: UUID?) {
        let key = hostKey(host)
        let keyed = waiting.map { (id: $0.id, key: hostKey($0.host), age: $0.age) }
        let mine = keyed.filter { $0.key == key }
        let cap = key.hasPrefix("v6:") ? max(maxPerHost, maxPendingPerIPv6Prefix) : maxPerHost
        if mine.count >= cap {
            // `waiting` is oldest first.
            if let victim = mine.first(where: { $0.age >= minAge }) { return (true, victim.id) }
            return (false, nil)
        }
        if waiting.count >= maxTotal {
            var counts: [String: Int] = [:]
            for k in keyed { counts[k.key, default: 0] += 1 }
            let heavy = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
            for k in heavy {
                if let victim = keyed.first(where: { $0.key == k && $0.age >= minAge }) { return (true, victim.id) }
            }
            return (false, nil)
        }
        return (true, nil)
    }
    private static func hostString(_ endpoint: NWEndpoint) -> String {
        if case .hostPort(let h, _) = endpoint { return "\(h)" }
        return "unknown"
    }
    static let maxEstablished = 32
    static let handshakeDeadline: TimeInterval = 10

    private func adopt(_ connection: NWConnection, outbound: Bool, peerName: String? = nil) {
        let id = UUID()
        if !outbound {
            guard connections.count < Self.maxEstablished else {
                connection.cancel()
                return
            }
            let host = Self.hostString(connection.endpoint)
            let now = Date()
            let verdict = Self.admitInbound(waitingWithAge: pendingOrder.map { (id: $0.id, host: $0.host, age: now.timeIntervalSince($0.since)) }, from: host)
            guard verdict.admit else { connection.cancel(); return }
            if let evict = verdict.evict, let i = pendingOrder.firstIndex(where: { $0.id == evict }) {
                let old = pendingOrder.remove(at: i)
                pendingInbound.remove(old.id)
                old.connection.cancel()
            }
            pendingInbound.insert(id)
            pendingOrder.append((id: id, host: host, since: Date(), connection: connection))
            queue.asyncAfter(deadline: .now() + Self.handshakeDeadline) { [weak self] in
                guard let self, self.pendingInbound.contains(id) else { return }
                self.pendingInbound.remove(id); self.pendingOrder.removeAll { $0.id == id }
                if self.connections[id] == nil { connection.cancel() }
            }
        }
        if outbound, let peerName {
            dialing[peerName] = (id: id, since: Date(), connection: connection)
            queue.asyncAfter(deadline: .now() + Self.handshakeDeadline) { [weak self] in
                guard let self, let d = self.dialing[peerName], d.id == id else { return }
                self.abandonDial(peerName)
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if outbound, let peerName, let d = self.dialing[peerName], d.id == id {
                switch state {
                case .ready, .failed, .cancelled: self.dialing.removeValue(forKey: peerName)
                default: break
                }
            }
            switch state {
            case .ready:
                self.pendingInbound.remove(id); self.pendingOrder.removeAll { $0.id == id }
                self.log.notice("PEER-READY outbound=\(outbound, privacy: .public) name=\(peerName ?? "inbound", privacy: .public)")
                // Registered BEFORE the log line: reading the count first
                // printed "peers now 0" on every successful connection, which
                // reads as a failure to register and sent me looking for a bug
                // that wasn't there.
                self.connections[id] = connection
                if let peerName { self.dialFailures[peerName] = nil; self.dialNotBefore[peerName] = nil }
                DispatchDiagnosticLog.log("LAN peer CONNECTED (\(outbound ? "outbound" : "inbound")) \(peerName ?? "-") — peers now \(self.connections.count)")
                // A peer that just arrived holds none of the attachments this
                // device has already offered. Watching a peer COUNT would miss
                // a reconnect — 1 → 0 → 1 leaves it where it started — so the
                // connection itself is what says "offer it all again".
                if self.isAppInstance { AttachmentLANSync.shared.peerConnected() }
                self.receiveFrame(on: connection, id: id)
            case .failed(let error):
                self.pendingInbound.remove(id); self.pendingOrder.removeAll { $0.id == id }
                self.log.error("PEER-FAILED: \(error.localizedDescription, privacy: .public)")
                DispatchDiagnosticLog.log("LAN peer FAILED: \(error.localizedDescription)")
                self.drop(id, peerName: peerName)
            case .cancelled:
                self.pendingInbound.remove(id); self.pendingOrder.removeAll { $0.id == id }
                self.drop(id, peerName: peerName)
            case .waiting(let error):
                // A handshake the other side rejects (a key that has not
                // synced yet) leaves the dialing side WAITING, never failed.
                // The connection is not in `connections` yet, so nothing else
                // would ever cancel it, and the peer's name would stay marked
                // as dialed for good: no retry once the keys converge.
                if case .tls = error {
                    self.log.error("PEER-REJECTED: \(error.localizedDescription, privacy: .public)")
                    DispatchDiagnosticLog.log("LAN peer handshake rejected \(peerName ?? "-"): \(error.localizedDescription)")
                    if let peerName, self.dialFailures.count < 256 || self.dialFailures[peerName] != nil {
                        let n = (self.dialFailures[peerName] ?? 0) + 1
                        self.dialFailures[peerName] = n
                        self.dialNotBefore[peerName] = Date().addingTimeInterval(Self.dialBackoff(failures: n))
                    }
                    connection.cancel()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func drop(_ id: UUID, peerName: String? = nil) {
        queue.async { [self] in
            connections[id]?.cancel()
            connections.removeValue(forKey: id)
            if let peerName { dialedEndpoints.remove(peerName) }
        }
    }

    /// Length-prefixed framing: read exactly 4 bytes, then exactly that many.
    private func receiveFrame(on connection: NWConnection, id: UUID) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.drop(id)
                return
            }
            guard let header, header.count == 4 else {
                self.drop(id)
                return
            }
            let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            // Sanity bound — a peer that can complete the TLS handshake is
            // trusted, but a corrupt length would still try to allocate wildly.
            guard length > 0, length <= 4_000_000 else {
                self.drop(id)
                return
            }

            connection.receive(minimumIncompleteLength: Int(length), maximumLength: Int(length)) { body, _, isComplete, error in
                if error != nil || isComplete {
                    self.drop(id)
                    return
                }
                if let body, let message = try? JSONDecoder().decode(LANMessage.self, from: body) {
                    if message.sourceDeviceID != self.deviceID {
                        self.log.debug("RECV type=\(message.type, privacy: .public) from=\(message.sourceDeviceID.prefix(8), privacy: .public)")
                        self.onMessage?(message.type, message.payload)
                    }
                }
                self.receiveFrame(on: connection, id: id)
            }
        }
    }

    // MARK: TLS-PSK parameters

    private func makeParameters() -> NWParameters {
        let tlsOptions = NWProtocolTLS.Options()

        if let psk {
            let keyData = psk.withUnsafeBytes { DispatchData(bytes: $0) }
            let identity = Data("ari-dispatch".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(
                tlsOptions.securityProtocolOptions,
                keyData as __DispatchData,
                identity as __DispatchData
            )
            // PSK requires an explicitly selected ciphersuite:
            // TLS_PSK_WITH_AES_128_GCM_SHA256, IANA 0x00AB.
            //
            // Spelled as a literal rather than the SDK constant ON PURPOSE. That
            // symbol is declared TWICE — as UInt16 by Network's
            // `tls_ciphersuite_t` and as UInt32 by Security's legacy
            // `SSLCipherSuite` — and which declaration wins depends on the
            // Xcode/SDK version and on member-import-visibility. Both local
            // Xcodes resolved it to UInt16 while Xcode Cloud's toolchain
            // resolved it to UInt32, so the macOS archive failed with "Cannot
            // convert value of type 'SSLCipherSuite' to expected argument type
            // 'UInt16'" on a commit that built green locally on two Xcodes.
            // `tls_ciphersuite_t` is UInt16-backed on every SDK, so the literal
            // is unambiguous everywhere.
            if let pskSuite = tls_ciphersuite_t(rawValue: 0x00AB) {
                sec_protocol_options_append_tls_ciphersuite(
                    tlsOptions.securityProtocolOptions,
                    pskSuite
                )
            }
        }

        let parameters = NWParameters(tls: tlsOptions, tcp: .init())
        parameters.includePeerToPeer = true
        return parameters
    }

    // MARK: Pre-shared key

    /// Fetch the shared key from the iCloud Keychain, generating it on first
    /// use. Because `KeychainManager` writes synchronizable items, the value
    /// propagates to the user's other devices on its own.
    ///
    /// Two devices can race to create it before iCloud Keychain has converged.
    /// That resolves itself: the loser's key is overwritten by sync, the
    /// mismatched pair simply fails its TLS handshake in the meantime, and both
    /// keep running on the CloudKit path until they agree. `refreshKey()` picks
    /// up the settled value.
    private static func loadOrCreatePSK() -> Data? {
        if let existing = KeychainManager.shared.getString(forKey: pskKeychainKey),
           let data = Data(base64Encoded: existing), data.count == 32 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let generated = Data(bytes)
        guard KeychainManager.shared.setString(generated.base64EncodedString(), forKey: pskKeychainKey) else {
            return nil
        }
        // Re-read: if another device's key arrived via iCloud Keychain between
        // our miss and our write, that one wins and we adopt it.
        if let settled = KeychainManager.shared.getString(forKey: pskKeychainKey),
           let data = Data(base64Encoded: settled), data.count == 32 {
            return data
        }
        return generated
    }

    /// Re-read the shared key and restart if it changed under us (iCloud
    /// Keychain converging after a first-launch race). Cheap; call on foreground.
    func refreshKey() {
        queue.async { [self] in
            guard isStarted else {
                start()
                return
            }
            guard let current = injectedPSK ?? Self.loadOrCreatePSK(), current != psk else { return }
            log.notice("PSK-CHANGED — restarting transport")
            let restart = { [weak self] in self?.start() }
            stopInternal()
            queue.asyncAfter(deadline: .now() + 0.5) { restart() }
        }
    }

    private func stopInternal() {
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        dialedEndpoints.removeAll()
        for d in dialing.values { d.connection.cancel() }
        dialing.removeAll()
        isStarted = false
    }
}
