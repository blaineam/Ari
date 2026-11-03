//
//  TerminalMirrorPublisher.swift
//  Ari
//
//  Executor side of terminal mirroring (see TerminalMirrorSync.swift for the
//  shape). Watches `TerminalSessionStore` for PTY terminals, streams their
//  output to LAN peers as sequence-numbered chunks, keeps a snapshot file per
//  terminal in the iCloud container for devices off the LAN, and applies
//  input / resize / resync requests that come back.
//
//  Publishes nothing unless `TerminalMirrorSettings.isEnabled` is on.
//

import Foundation
import Combine
import os

#if os(macOS)

@MainActor
final class TerminalMirrorPublisher {
    static let shared = TerminalMirrorPublisher()

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "terminal-mirror")

    /// Output chunks are folded together for this long before a LAN frame
    /// goes out. A shell can emit hundreds of tiny writes a second; one frame
    /// per write would saturate the transport with envelopes.
    private let coalesceInterval: TimeInterval = 0.04
    /// Snapshot cadence for the iCloud file + CloudKit push. Matches the code
    /// session metrics mirror; only written when something changed.
    private let snapshotInterval: TimeInterval = 3.0

    private var cancellables: Set<AnyCancellable> = []
    private var perTerminal: [UUID: AnyCancellable] = [:]
    private var tapped: Set<UUID> = []
    private var pending: [UUID: (firstSeq: UInt64, seq: UInt64, bytes: Data)] = [:]
    private var flushScheduled = false
    private var snapshotTimer: Timer?
    private var lastSnapshotSeq: [UUID: UInt64] = [:]
    private var lastSnapshotMeta: [UUID: TerminalMirrorMeta] = [:]
    private var started = false

    private init() {}

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        let store = TerminalSessionStore.shared
        store.$sessions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                Task { @MainActor [weak self] in self?.reconcile(sessions) }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.settingChanged() }
            }
            .store(in: &cancellables)

        snapshotTimer = Timer.scheduledTimer(withTimeInterval: snapshotInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.snapshotTick() }
        }
        reconcile(store.sessions)
        log.notice("STARTED enabled=\(TerminalMirrorSettings.isEnabled, privacy: .public)")
    }

    private var wasEnabled: Bool?

    private func settingChanged() {
        let enabled = TerminalMirrorSettings.isEnabled
        guard enabled != wasEnabled else { return }
        wasEnabled = enabled
        if enabled {
            for item in TerminalSessionStore.shared.sessions where !item.isPrimary {
                publishSnapshot(for: item.pty, force: true)
            }
        } else {
            // Nothing stays in iCloud once the user turns mirroring off.
            for id in tapped { removeSnapshotFile(for: id) }
            pending.removeAll()
            for item in TerminalSessionStore.shared.sessions { item.pty.clearRemoteViewerSize() }
        }
        log.notice("TOGGLE enabled=\(enabled, privacy: .public)")
    }

    private func reconcile(_ sessions: [TerminalSessionItem]) {
        let live = Set(sessions.filter { !$0.isPrimary }.map(\.id))
        for item in sessions where !item.isPrimary && !tapped.contains(item.id) {
            tap(item.pty)
        }
        for id in tapped.subtracting(live) {
            tapped.remove(id)
            perTerminal.removeValue(forKey: id)
            pending.removeValue(forKey: id)
            lastSnapshotSeq.removeValue(forKey: id)
            lastSnapshotMeta.removeValue(forKey: id)
            removeSnapshotFile(for: id)
        }
    }

    private func tap(_ pty: PTYShellSession) {
        tapped.insert(pty.id)
        pty.onMirrorOutput = { [weak self, weak pty] data, seq in
            guard let self, let pty, TerminalMirrorSettings.isEnabled else { return }
            self.enqueue(pty: pty, data: data, seq: seq)
        }
        // Liveness and title changes ship straight away, so the phone's list
        // flips to "ended" when the shell exits rather than on the next tick.
        let id = pty.id
        perTerminal[id] = Publishers.CombineLatest3(pty.$isAlive, pty.$title, pty.$cwdDisplay)
            .dropFirst()
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self, weak pty] _ in
                guard let self, let pty else { return }
                Task { @MainActor in self.publishSnapshot(for: pty, force: false) }
            }
    }

    // MARK: Output → LAN

    private func enqueue(pty: PTYShellSession, data: Data, seq: UInt64) {
        if var p = pending[pty.id] {
            p.seq = seq
            p.bytes.append(data)
            pending[pty.id] = p
        } else {
            pending[pty.id] = (seq, seq, data)
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + coalesceInterval) { [weak self] in
            Task { @MainActor [weak self] in self?.flush() }
        }
    }

    private func flush() {
        flushScheduled = false
        guard TerminalMirrorSettings.isEnabled else { pending.removeAll(); return }
        let transport = LANPeerTransport.shared
        guard transport.hasConnectedPeers else {
            // No one to stream to; the snapshot file carries it instead.
            pending.removeAll()
            return
        }
        let store = TerminalSessionStore.shared
        let encoder = TerminalMirrorCoding.encoder()
        for (id, p) in pending {
            guard let pty = store.sessions.first(where: { $0.id == id })?.pty else { continue }
            let payload = TerminalOutputPayload(meta: meta(for: pty), firstSeq: p.firstSeq, seq: p.seq,
                                                bytes: p.bytes, sentAt: Date())
            if let data = try? encoder.encode(payload) {
                transport.broadcast(type: TerminalMirrorSettings.outputType, payload: data)
            }
        }
        pending.removeAll()
    }

    private func meta(for pty: PTYShellSession) -> TerminalMirrorMeta {
        TerminalMirrorMeta(
            terminalID: pty.id,
            executorDeviceID: DeviceIdentification.deviceID,
            conversationID: CodeSessionManager.shared.activeConversationID,
            cols: pty.cols, rows: pty.rows,
            title: pty.title, cwd: pty.cwdDisplay,
            isAlive: pty.isAlive
        )
    }

    // MARK: Snapshots → iCloud file + CloudKit push (+ LAN on request)

    private func snapshotTick() {
        guard TerminalMirrorSettings.isEnabled else { return }
        for item in TerminalSessionStore.shared.sessions where !item.isPrimary {
            publishSnapshot(for: item.pty, force: false)
        }
    }

    /// Write the snapshot file and push it. `force` skips the changed check.
    /// `lanOnly` answers a resync request without touching iCloud.
    private func publishSnapshot(for pty: PTYShellSession, force: Bool, lanOnly: Bool = false) {
        guard TerminalMirrorSettings.isEnabled else { return }
        let meta = meta(for: pty)
        let seq = pty.outputSequence
        if !force && !lanOnly, lastSnapshotSeq[pty.id] == seq, lastSnapshotMeta[pty.id] == meta { return }
        // A terminal that never produced output has nothing to show; still
        // publish once it is alive so the phone lists it.
        guard seq > 0 || meta.isAlive else { return }

        let replay = pty.replayBuffer.suffix(TerminalMirrorSettings.snapshotReplayBytes)
        let snapshot = TerminalSnapshotPayload(meta: meta, seq: seq, replay: Data(replay), updatedAt: Date())
        guard let data = try? TerminalMirrorCoding.encoder().encode(snapshot) else { return }

        LANPeerTransport.shared.broadcast(type: TerminalMirrorSettings.snapshotType, payload: data)
        if lanOnly { return }

        lastSnapshotSeq[pty.id] = seq
        lastSnapshotMeta[pty.id] = meta
        CloudKitSignalService.shared.sendSignal(type: TerminalMirrorSettings.snapshotType,
                                                contextID: pty.id.uuidString, payloadJSON: data)
        let url = TerminalMirrorSettings.snapshotDirectory()
            .appendingPathComponent(TerminalMirrorSettings.snapshotFileName(for: pty.id))
        CloudIO.queue.async {
            let dir = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func removeSnapshotFile(for id: UUID) {
        let url = TerminalMirrorSettings.snapshotDirectory()
            .appendingPathComponent(TerminalMirrorSettings.snapshotFileName(for: id))
        CloudIO.queue.async { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Viewer → executor

    /// Entry point for LAN frames and the iCloud `codeSessionControl` fallback.
    /// The LAN path is authenticated by TLS-PSK; the queue path has already
    /// passed `isAuthorizedForControl` by the time it gets here.
    func handleIncoming(type: String, payload: Data?) {
        guard TerminalMirrorSettings.isEnabled, let payload else { return }
        let decoder = TerminalMirrorCoding.decoder()
        let me = DeviceIdentification.deviceID
        switch type {
        case TerminalMirrorSettings.inputType:
            guard let input = try? decoder.decode(TerminalInputPayload.self, from: payload),
                  input.targetDeviceID == me, let pty = pty(for: input.terminalID) else { return }
            if let bytes = input.bytes { pty.write(bytes) }
            if let key = input.keyName { pty.sendKey(key) }
        case TerminalMirrorSettings.resizeType:
            guard let resize = try? decoder.decode(TerminalResizePayload.self, from: payload),
                  resize.targetDeviceID == me, let pty = pty(for: resize.terminalID) else { return }
            pty.resizeFromRemote(cols: resize.cols, rows: resize.rows)
        case TerminalMirrorSettings.resyncType:
            guard let req = try? decoder.decode(TerminalResyncPayload.self, from: payload),
                  req.targetDeviceID == me else { return }
            if let id = req.terminalID {
                if let pty = pty(for: id) { publishSnapshot(for: pty, force: true, lanOnly: true) }
            } else {
                for item in TerminalSessionStore.shared.sessions where !item.isPrimary {
                    publishSnapshot(for: item.pty, force: true, lanOnly: true)
                }
            }
        default:
            break
        }
    }

    private func pty(for id: UUID) -> PTYShellSession? {
        TerminalSessionStore.shared.sessions.first(where: { $0.id == id && !$0.isPrimary })?.pty
    }
}

#endif
