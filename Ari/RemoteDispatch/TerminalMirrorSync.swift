//
//  TerminalMirrorSync.swift
//  Ari
//
//  The Mac's interactive terminals, visible and controllable from another
//  device over Remote Dispatch.
//
//  SHAPE
//  Output travels executor → viewer as sequence-numbered raw VT byte chunks
//  (`terminalOutput`) over the LAN, with a periodic snapshot (`terminalSnapshot`:
//  the tail of the PTY's replay buffer plus metadata) written to the iCloud
//  container as `ConversationSync/TerminalSync_<terminalID>.json` and pushed
//  as a CloudKit signal, so a phone off the LAN still gets a (slower) picture.
//  Same shape as `AssistantStreamSync`: push is the live path, the file is the
//  catch-up path, and every receiver is idempotent.
//
//  Input travels viewer → executor as `terminalInput` / `terminalResize` /
//  `terminalResync` LAN frames, falling back to a `QueuedPrompt` with a
//  `codeSessionControl` of the same name when no LAN peer is connected — so
//  keystrokes work through iCloud too, just slower.
//
//  This file holds everything both platforms compile: the wire payloads, the
//  viewer-side `RemoteTerminalSession` (a `TerminalByteStream` the shared
//  `TerminalEmulatorView` can attach to) and the `RemoteTerminalDirectory`
//  that owns one per terminal on the executor. The executor side lives in
//  `TerminalMirrorPublisher.swift` (macOS only).
//
//  SECURITY
//  Nothing is published unless the user turns on "Mirror terminals to my
//  other devices" (`TerminalMirrorSettings.isEnabled`, off by default). The
//  shell's environment is already scrubbed of secret-looking variables before
//  it starts (`PTYShellSession`); what crosses here is whatever the user has
//  chosen to put on the screen. The LAN is TLS-PSK, and the iCloud fallback
//  runs through the same device authorization as every other code-session
//  control.
//

import Foundation
import Combine
import os

// MARK: - Settings

enum TerminalMirrorSettings {
    /// "Mirror terminals to my other devices". Off by default.
    static let enabledKey = "TerminalMirrorEnabled"
    /// "Let remote viewers resize" — grow the PTY to the larger of the local
    /// and remote viewers. Off by default: the remote view follows the Mac.
    static let remoteResizeKey = "TerminalMirrorRemoteResize"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var remoteResizeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: remoteResizeKey) }
        set { UserDefaults.standard.set(newValue, forKey: remoteResizeKey) }
    }

    /// How much of the replay buffer a snapshot carries. Base64 in a JSON
    /// envelope must stay under `CloudKitSignalService.maxPayloadSize`.
    static let snapshotReplayBytes = 48 * 1024

    /// iCloud file name for a terminal's snapshot, under `ConversationSync/`.
    static func snapshotFileName(for terminalID: UUID) -> String {
        "TerminalSync_\(terminalID.uuidString).json"
    }
    static let snapshotFilePrefix = "TerminalSync_"

    static func snapshotDirectory() -> URL {
        Storage.getCloudURL().appendingPathComponent("ConversationSync")
    }

    // Wire type names, shared by the LAN transport and the CloudKit signal
    // service so a rename cannot drift between the two.
    static let outputType = "terminalOutput"
    static let snapshotType = "terminalSnapshot"
    static let inputType = "terminalInput"
    static let resizeType = "terminalResize"
    static let resyncType = "terminalResync"
}

// MARK: - Wire payloads

/// Static facts about a terminal that every executor → viewer message carries.
struct TerminalMirrorMeta: Codable, Equatable {
    var terminalID: UUID
    var executorDeviceID: String
    /// The code session this terminal belongs to, when one is active.
    var conversationID: UUID?
    var cols: Int
    var rows: Int
    var title: String
    var cwd: String
    var isAlive: Bool
}

/// One or more consecutive output chunks. `firstSeq…seq` is the inclusive
/// range of `PTYShellSession.outputSequence` values folded into `bytes`, so a
/// receiver can tell a coalesced burst from a gap.
struct TerminalOutputPayload: Codable, Equatable {
    var meta: TerminalMirrorMeta
    var firstSeq: UInt64
    var seq: UInt64
    var bytes: Data
    var sentAt: Date
}

/// Tail of the replay buffer as of `seq`. Latest-wins; replaces whatever the
/// viewer holds when it is newer than what it has applied.
struct TerminalSnapshotPayload: Codable, Equatable {
    var meta: TerminalMirrorMeta
    var seq: UInt64
    var replay: Data
    var updatedAt: Date
}

/// Keystrokes for a terminal: raw bytes, or a key name `PTYShellSession.sendKey`
/// understands ("ctrl-c", "up", "escape"…).
struct TerminalInputPayload: Codable, Equatable {
    var targetDeviceID: String
    var sourceDeviceID: String
    var terminalID: UUID
    var bytes: Data?
    var keyName: String?
}

struct TerminalResizePayload: Codable, Equatable {
    var targetDeviceID: String
    var sourceDeviceID: String
    var terminalID: UUID
    var cols: Int
    var rows: Int
}

/// "Send me a snapshot" — for one terminal, or every live one when nil.
struct TerminalResyncPayload: Codable, Equatable {
    var targetDeviceID: String
    var sourceDeviceID: String
    var terminalID: UUID?
}

enum TerminalMirrorCoding {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

// MARK: - Viewer → executor sending

/// Sends input-direction messages: LAN when a peer is connected, otherwise an
/// iCloud `QueuedPrompt` carrying the same JSON in a `codeSessionControl`.
@MainActor
enum TerminalMirrorInputSender {
    private static let log = Logger(subsystem: "com.blaineam.Ari", category: "terminal-mirror")

    static func send<P: Encodable>(type: String, payload: P, targetDeviceID: String,
                                   controlAction: QueuedPrompt.CodeSessionControl.Action) {
        guard let data = try? TerminalMirrorCoding.encoder().encode(payload) else { return }
        let transport = LANPeerTransport.shared
        if transport.hasConnectedPeers {
            transport.broadcast(type: type, payload: data)
            return
        }
        // Off-LAN: the queue path. Its CloudKit "queue" signal carries the
        // prompt payload, so this is still a push, just a datacenter away.
        guard let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueueProcessor.sendCodeSessionControl(
            .init(action: controlAction, stringValue: json),
            targetDeviceID: targetDeviceID
        )
        log.notice("QUEUE-FALLBACK type=\(type, privacy: .public)")
    }
}

// MARK: - Viewer-side session

/// A terminal that lives on another device, presented through the same
/// `TerminalByteStream` protocol the local PTY uses, so `TerminalEmulatorView`
/// renders it without knowing the difference.
///
/// Chunks are applied strictly in sequence. Anything that arrives early is
/// parked; a gap that does not close within a short grace period triggers a
/// snapshot request, and the snapshot — a full-reset escape followed by the
/// replay tail — rebuilds the screen from scratch.
@MainActor
final class RemoteTerminalSession: ObservableObject, Identifiable, TerminalByteStream {
    let id: UUID
    let executorDeviceID: String

    @Published private(set) var title: String = ""
    @Published private(set) var cwd: String = ""
    @Published private(set) var cols: Int = 80
    @Published private(set) var rows: Int = 24
    @Published private(set) var isAlive: Bool = false
    @Published private(set) var conversationID: UUID?
    @Published private(set) var lastUpdate: Date = .distantPast
    /// Highest output sequence rendered so far. 0 = nothing yet.
    @Published private(set) var appliedSeq: UInt64 = 0
    /// True between noticing a gap and the snapshot that heals it.
    @Published private(set) var isResyncing = false

    var onOutput: ((Data) -> Void)?
    private(set) var replayBuffer = Data()
    private let replayLimit = 256 * 1024

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "terminal-mirror")
    private var parked: [UInt64: TerminalOutputPayload] = [:]
    private var gapTimer: Timer?
    private var lastResyncRequest: Date = .distantPast
    private var lastSentSize: (Int, Int)?

    init(id: UUID, executorDeviceID: String) {
        self.id = id
        self.executorDeviceID = executorDeviceID
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if !cwd.isEmpty { return URL(fileURLWithPath: cwd).lastPathComponent }
        return "Terminal \(id.uuidString.prefix(4))"
    }

    // MARK: Applying executor messages

    func apply(meta: TerminalMirrorMeta) {
        if title != meta.title { title = meta.title }
        if cwd != meta.cwd { cwd = meta.cwd }
        if cols != meta.cols { cols = meta.cols }
        if rows != meta.rows { rows = meta.rows }
        if isAlive != meta.isAlive { isAlive = meta.isAlive }
        if conversationID != meta.conversationID { conversationID = meta.conversationID }
    }

    func apply(chunk: TerminalOutputPayload) {
        apply(meta: chunk.meta)
        lastUpdate = chunk.sentAt
        guard chunk.seq > appliedSeq else { return } // duplicate or stale

        if appliedSeq == 0 && replayBuffer.isEmpty {
            // First contact over the LAN with no snapshot yet: render from
            // here and ask for the history behind it.
            feed(chunk.bytes, upTo: chunk.seq)
            requestResync(reason: "first-contact")
            return
        }

        if chunk.firstSeq <= appliedSeq + 1 {
            feed(chunk.bytes, upTo: chunk.seq)
            drainParked()
            return
        }

        // Gap. Park it and give the missing frames a moment to arrive before
        // asking for a snapshot — LAN frames are ordered per connection, so a
        // real gap here usually means a dropped connection, not reordering.
        parked[chunk.firstSeq] = chunk
        if gapTimer == nil {
            gapTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.gapTimer = nil
                    if !self.parked.isEmpty { self.requestResync(reason: "gap") }
                }
            }
        }
    }

    func apply(snapshot: TerminalSnapshotPayload) {
        apply(meta: snapshot.meta)
        lastUpdate = snapshot.updatedAt
        guard snapshot.seq >= appliedSeq || replayBuffer.isEmpty else {
            // Older than what the live stream already showed — but it may be
            // the answer to a resync for a gap that has since closed.
            if isResyncing && parked.isEmpty { isResyncing = false }
            return
        }
        parked.removeAll()
        gapTimer?.invalidate()
        gapTimer = nil
        isResyncing = false

        // RIS: full terminal reset, then the replay tail, so the emulator
        // ends up on the same screen as the Mac rather than appending the
        // snapshot after whatever it had.
        var out = Data("\u{1B}c".utf8)
        out.append(snapshot.replay)
        replayBuffer = out
        appliedSeq = snapshot.seq
        onOutput?(out)
        drainParked()
    }

    private func feed(_ data: Data, upTo seq: UInt64) {
        replayBuffer.append(data)
        if replayBuffer.count > replayLimit {
            replayBuffer.removeFirst(replayBuffer.count - replayLimit)
        }
        appliedSeq = seq
        onOutput?(data)
    }

    private func drainParked() {
        while let next = parked.keys.filter({ $0 <= appliedSeq + 1 }).min() {
            let chunk = parked.removeValue(forKey: next)!
            if chunk.seq > appliedSeq { feed(chunk.bytes, upTo: chunk.seq) }
        }
        if parked.isEmpty {
            gapTimer?.invalidate()
            gapTimer = nil
        }
    }

    /// Ask the executor for a fresh snapshot. Throttled: a burst of gaps asks once.
    func requestResync(reason: String) {
        let now = Date()
        guard now.timeIntervalSince(lastResyncRequest) > 1.5 else { return }
        lastResyncRequest = now
        isResyncing = true
        log.notice("RESYNC term=\(self.id.uuidString.prefix(8), privacy: .public) reason=\(reason, privacy: .public)")
        TerminalMirrorInputSender.send(
            type: TerminalMirrorSettings.resyncType,
            payload: TerminalResyncPayload(targetDeviceID: executorDeviceID,
                                           sourceDeviceID: DeviceIdentification.deviceID,
                                           terminalID: id),
            targetDeviceID: executorDeviceID,
            controlAction: .terminalResync
        )
    }

    // MARK: TerminalByteStream (input direction)

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        TerminalMirrorInputSender.send(
            type: TerminalMirrorSettings.inputType,
            payload: TerminalInputPayload(targetDeviceID: executorDeviceID,
                                          sourceDeviceID: DeviceIdentification.deviceID,
                                          terminalID: id, bytes: data, keyName: nil),
            targetDeviceID: executorDeviceID,
            controlAction: .terminalInput
        )
    }

    func sendKey(_ name: String) {
        TerminalMirrorInputSender.send(
            type: TerminalMirrorSettings.inputType,
            payload: TerminalInputPayload(targetDeviceID: executorDeviceID,
                                          sourceDeviceID: DeviceIdentification.deviceID,
                                          terminalID: id, bytes: nil, keyName: name),
            targetDeviceID: executorDeviceID,
            controlAction: .terminalInput
        )
    }

    /// The viewer's size. The executor decides whether to honour it (off by
    /// default: the remote follows the Mac), so this is advisory.
    func resize(cols: Int, rows: Int) {
        guard cols > 1, rows > 1 else { return }
        if let last = lastSentSize, last == (cols, rows) { return }
        lastSentSize = (cols, rows)
        TerminalMirrorInputSender.send(
            type: TerminalMirrorSettings.resizeType,
            payload: TerminalResizePayload(targetDeviceID: executorDeviceID,
                                           sourceDeviceID: DeviceIdentification.deviceID,
                                           terminalID: id, cols: cols, rows: rows),
            targetDeviceID: executorDeviceID,
            controlAction: .terminalResize
        )
    }
}

// MARK: - Viewer-side directory

/// Every mirrored terminal this device knows about, keyed by terminal id.
///
/// Fed by LAN frames and CloudKit signals as they arrive (both land in
/// `applyRemote`), and by polling the `TerminalSync_*.json` files for the
/// device being monitored, which is the only path that works off the LAN
/// when a CloudKit push was missed.
@MainActor
final class RemoteTerminalDirectory: ObservableObject {
    static let shared = RemoteTerminalDirectory()

    @Published private(set) var sessions: [RemoteTerminalSession] = []

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "terminal-mirror")
    private var monitoredDeviceID: String?
    private var pollTimer: Timer?
    private var watcher: UbiquitousDirectoryWatcher?
    private var pollInFlight = false

    /// Terminals on one executor, live ones first.
    func sessions(on executorDeviceID: String?) -> [RemoteTerminalSession] {
        let all = executorDeviceID.map { id in sessions.filter { $0.executorDeviceID == id } } ?? sessions
        return all.sorted { a, b in
            if a.isAlive != b.isAlive { return a.isAlive }
            return a.lastUpdate > b.lastUpdate
        }
    }

    func session(id: UUID, executorDeviceID: String) -> RemoteTerminalSession {
        if let existing = sessions.first(where: { $0.id == id }) { return existing }
        let s = RemoteTerminalSession(id: id, executorDeviceID: executorDeviceID)
        sessions.append(s)
        return s
    }

    // MARK: Incoming (LAN + CloudKit)

    func applyRemote(type: String, payload: Data?) {
        guard let payload else { return }
        let decoder = TerminalMirrorCoding.decoder()
        switch type {
        case TerminalMirrorSettings.outputType:
            guard let chunk = try? decoder.decode(TerminalOutputPayload.self, from: payload) else { return }
            guard chunk.meta.executorDeviceID != DeviceIdentification.deviceID else { return }
            session(id: chunk.meta.terminalID, executorDeviceID: chunk.meta.executorDeviceID).apply(chunk: chunk)
        case TerminalMirrorSettings.snapshotType:
            guard let snap = try? decoder.decode(TerminalSnapshotPayload.self, from: payload) else { return }
            guard snap.meta.executorDeviceID != DeviceIdentification.deviceID else { return }
            session(id: snap.meta.terminalID, executorDeviceID: snap.meta.executorDeviceID).apply(snapshot: snap)
        default:
            break
        }
    }

    // MARK: Monitoring an executor (iCloud catch-up path)

    /// Poll the executor's snapshot files and ask it for live snapshots.
    func startMonitoring(executorDeviceID: String) {
        if monitoredDeviceID == executorDeviceID, pollTimer != nil { return }
        stopMonitoring()
        monitoredDeviceID = executorDeviceID

        let dir = TerminalMirrorSettings.snapshotDirectory()
        let watcher = UbiquitousDirectoryWatcher(directory: dir,
                                                 filePattern: "\(TerminalMirrorSettings.snapshotFilePrefix)*")
        watcher.onChange = { [weak self] in
            Task { @MainActor [weak self] in await self?.poll() }
        }
        watcher.start()
        self.watcher = watcher

        Task { @MainActor [weak self] in await self?.poll() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.poll() }
        }
        requestAllSnapshots()
    }

    func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        watcher?.stop()
        watcher = nil
        monitoredDeviceID = nil
    }

    /// Ask the executor for a snapshot of every live terminal — on first open,
    /// and whenever the LAN comes back.
    func requestAllSnapshots() {
        guard let target = monitoredDeviceID else { return }
        TerminalMirrorInputSender.send(
            type: TerminalMirrorSettings.resyncType,
            payload: TerminalResyncPayload(targetDeviceID: target,
                                           sourceDeviceID: DeviceIdentification.deviceID,
                                           terminalID: nil),
            targetDeviceID: target,
            controlAction: .terminalResync
        )
    }

    nonisolated private static func readSnapshots(in dir: URL) -> [Data] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [Data] = []
        for name in names where name.hasPrefix(TerminalMirrorSettings.snapshotFilePrefix) && name.hasSuffix(".json") {
            let url = dir.appendingPathComponent(name)
            if let rv = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey]),
               rv.isUbiquitousItem == true, rv.ubiquitousItemDownloadingStatus != .current {
                try? fm.startDownloadingUbiquitousItem(at: url)
            }
            if let data = try? Data(contentsOf: url) { out.append(data) }
        }
        return out
    }

    private func poll() async {
        guard PollingPolicy.allowsPolling, !pollInFlight else { return }
        pollInFlight = true
        defer { pollInFlight = false }
        guard let target = monitoredDeviceID else { return }
        let dir = TerminalMirrorSettings.snapshotDirectory()
        let blobs = await CloudIO.run { Self.readSnapshots(in: dir) }
        let decoder = TerminalMirrorCoding.decoder()
        var seen = Set<UUID>()
        for blob in blobs {
            guard let snap = try? decoder.decode(TerminalSnapshotPayload.self, from: blob),
                  snap.meta.executorDeviceID == target else { continue }
            seen.insert(snap.meta.terminalID)
            let s = session(id: snap.meta.terminalID, executorDeviceID: target)
            // The live stream is ahead of the file whenever the LAN is up;
            // only let a file snapshot replace the screen when it is newer.
            if snap.seq > s.appliedSeq { s.apply(snapshot: snap) } else { s.apply(meta: snap.meta) }
        }
        // A terminal whose file is gone and that nothing live has touched for
        // a while was closed on the Mac.
        let cutoff = Date().addingTimeInterval(-30)
        sessions.removeAll { s in
            s.executorDeviceID == target && !seen.contains(s.id) && !s.isAlive && s.lastUpdate < cutoff
        }
    }
}
