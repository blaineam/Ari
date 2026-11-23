//
//  LocalRunScheduler.swift
//  Ari
//
//  Fair rotation across conversations for backends that run one prompt at a time.
//

import Foundation
import CheckpointKit
import SwiftUI
import os

// MARK: - Fair scheduling for single-slot backends

/// Round-robins a backend that can only run one prompt at a time across every
/// conversation that wants it.
///
/// Before this existed, a conversation grabbed the provider for the duration of
/// a whole batch, so a 12-permutation template locked Ollama for all twelve runs
/// and a second conversation was simply refused with a "provider busy" dialog.
/// The slot is now taken per prompt: each conversation runs one, then yields to
/// the next in the cycle. A conversation that joins mid-run appends to the
/// rotation and waits at most one full cycle for its first turn.
///
/// Cloud providers are unaffected — they handle parallel requests, so
/// `isSerialized` returns false and every call goes straight through.
@MainActor
final class LocalRunScheduler: ObservableObject {

    static let shared = LocalRunScheduler()

    /// What a conversation should be told while it waits.
    struct Status: Equatable {
        /// True when this conversation currently holds the slot.
        var isRunning: Bool = false
        /// 1-based place in line; 0 when running or not waiting.
        var positionInLine: Int = 0
        /// How many conversations are contending for this backend.
        var contenders: Int = 0
    }

    private struct Waiter {
        let conversationID: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct ProviderState {
        /// Cycle order. Conversations are appended as they first ask.
        var rotation: [UUID] = []
        /// Who was served most recently — the cycle continues after them.
        var lastServed: UUID?
        var waiters: [Waiter] = []
        var holder: UUID?
        /// When the current holder took the slot, for the stuck-slot watchdog.
        var holderSince: Date?
        /// Rolling average of a single run, for ETA.
        var averageDuration: TimeInterval?
        /// How many runs each conversation still intends to submit.
        var remaining: [UUID: Int] = [:]
        /// Conversations with work pending whose total isn't knowable up front
        /// — a lazy template streams its permutations. They can't contribute a
        /// count to the ETA, but they absolutely count as "someone else wants a
        /// turn", which is what the yield below is asking.
        var unbounded: Set<UUID> = []
    }

    /// Bumped whenever the rotation changes so SwiftUI re-reads positions.
    @Published private(set) var revision = 0

    private var states: [ModelProvider: ProviderState] = [:]

    /// `print` from a GUI app doesn't reach the unified log, so scheduling
    /// decisions are logged here — `log show --predicate 'subsystem ==
    /// "com.blaineam.Ari" AND category == "scheduler"'` reproduces the exact
    /// sequence of turns after the fact.
    private let log = Logger(subsystem: "com.blaineam.Ari", category: "scheduler")

    private var watchdog: Task<Void, Never>?

    private init() { startWatchdog() }

    private func tag(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    private func snapshot(_ provider: ModelProvider) -> String {
        guard let state = states[provider] else { return "no-state" }
        let holder = state.holder.map(tag) ?? "-"
        let waiting = state.waiters.map { tag($0.conversationID) }.joined(separator: ",")
        let rotation = state.rotation.map(tag).joined(separator: ",")
        return "holder=\(holder) waiting=[\(waiting)] rotation=[\(rotation)] last=\(state.lastServed.map(tag) ?? "-")"
    }

    /// Backends that can only service one prompt at a time.
    static func isSerialized(_ provider: ModelProvider) -> Bool {
        switch provider {
        case .local, .ollama, .openAICompatible, .drawThings, .comfyUI, .localAI:
            return true
        case .claudeAgent:
            // Every turn is a subprocess, and two turns resuming the same CLI
            // session concurrently would fight over its transcript. Queue them.
            return true
        case .openai, .anthropic, .grok, .gemini, .bedrock, .appleIntelligence:
            return false
        }
    }

    // MARK: Slot handling

    /// Suspends until it's this conversation's turn on `provider`.
    /// Returns immediately for backends that allow parallel work.
    func acquire(provider: ModelProvider, conversationID: UUID) async {
        guard Self.isSerialized(provider) else {
            log.notice("acquire \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) — not serialized, passthrough")
            return
        }

        var state = states[provider] ?? ProviderState()
        if !state.rotation.contains(conversationID) {
            state.rotation.append(conversationID)
        }
        DispatchDiagnosticLog.log("slot REQUEST \(provider.rawValue) conv=\(conversationID.uuidString.prefix(8)) holder=\(state.holder?.uuidString.prefix(8).description ?? "-") waiters=\(state.waiters.count)")

        // Yield after your own turn. Taking the slot the instant it frees up
        // means the conversation that just ran wins the race against every
        // other loop, which hasn't had time to submit its next prompt yet — so
        // one conversation runs back-to-back and never actually queues.
        //
        // If someone else has declared pending work and we were the last to
        // run, park instead and let the cycle catch up. The grace kick below
        // hands the slot straight back if nobody else claims it, so a lone
        // conversation never stalls.
        let othersHavePendingWork = state.remaining.contains { conversation, count in
            conversation != conversationID && count > 0
        } || state.unbounded.contains { $0 != conversationID }
        let shouldYieldTurn = state.holder == nil
            && state.waiters.isEmpty
            && state.lastServed == conversationID
            && othersHavePendingWork

        if shouldYieldTurn {
            states[provider] = state
            revision &+= 1
            log.notice("YIELD \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) — just ran, letting the cycle catch up \(self.snapshot(provider), privacy: .public)")
            scheduleGraceKick(provider: provider)
            await withCheckedContinuation { continuation in
                var state = states[provider] ?? ProviderState()
                state.waiters.append(Waiter(conversationID: conversationID, continuation: continuation))
                states[provider] = state
            }
            log.notice("RESUMED \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) \(self.snapshot(provider), privacy: .public)")
            return
        }

        if state.holder == nil && state.waiters.isEmpty {
            state.holder = conversationID
            state.holderSince = Date()
            state.lastServed = conversationID
            states[provider] = state
            revision &+= 1
            log.notice("GRANT-immediate \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) \(self.snapshot(provider), privacy: .public)")
            return
        }

        states[provider] = state
        revision &+= 1
        log.notice("PARK \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) \(self.snapshot(provider), privacy: .public)")

        await withCheckedContinuation { continuation in
            var state = states[provider] ?? ProviderState()
            state.waiters.append(Waiter(conversationID: conversationID, continuation: continuation))
            states[provider] = state
        }
        log.notice("RESUMED \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) \(self.snapshot(provider), privacy: .public)")
    }

    /// Releases the slot and hands it to the next conversation in the cycle.
    /// `duration` feeds the ETA average; pass nil for runs that failed early.
    func release(provider: ModelProvider, conversationID: UUID, duration: TimeInterval? = nil) {
        guard Self.isSerialized(provider) else { return }
        DispatchDiagnosticLog.log("slot RELEASE \(provider.rawValue) conv=\(conversationID.uuidString.prefix(8))")
        guard var state = states[provider] else {
            log.error("RELEASE \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) — no state for provider")
            return
        }
        if state.holder != conversationID {
            log.error("RELEASE-MISMATCH \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) \(self.snapshot(provider), privacy: .public)")
        }
        log.notice("RELEASE \(provider.rawValue, privacy: .public) conv=\(self.tag(conversationID), privacy: .public) after=\(duration ?? -1, format: .fixed(precision: 1))s \(self.snapshot(provider), privacy: .public)")

        if state.holder == conversationID {
            state.holder = nil
            state.holderSince = nil
        }
        if let duration, duration > 0, duration < 24 * 3600 {
            state.averageDuration = state.averageDuration.map { $0 * 0.7 + duration * 0.3 } ?? duration
        }
        if let count = state.remaining[conversationID] {
            let next = count - 1
            if next > 0 { state.remaining[conversationID] = next }
            else { state.remaining.removeValue(forKey: conversationID) }
        }

        states[provider] = state
        grantNext(provider: provider)
    }

    /// Declares how many runs a conversation is about to submit, so waiting
    /// conversations can work out how long the cycle will take.
    func declareRemaining(provider: ModelProvider, conversationID: UUID, count: Int) {
        guard Self.isSerialized(provider) else { return }
        var state = states[provider] ?? ProviderState()
        if count > 0 {
            state.remaining[conversationID] = count
            if !state.rotation.contains(conversationID) {
                state.rotation.append(conversationID)
            }
        } else {
            state.remaining.removeValue(forKey: conversationID)
        }
        states[provider] = state
        revision &+= 1
    }

    /// Declares that a conversation has more runs coming but can't say how many
    /// — a lazy template, which discovers its permutations as it streams them.
    ///
    /// Without this such a batch was invisible to the yield check: a
    /// conversation that had just run saw `remaining` empty for everyone else,
    /// concluded nobody was waiting, and took the slot straight back. The lazy
    /// batch then only ever got a turn by winning a race it had no way to win,
    /// so it looked like the rotation had stopped working entirely.
    func declarePending(provider: ModelProvider, conversationID: UUID, active: Bool) {
        guard Self.isSerialized(provider) else { return }
        var state = states[provider] ?? ProviderState()
        if active {
            state.unbounded.insert(conversationID)
            if !state.rotation.contains(conversationID) {
                state.rotation.append(conversationID)
            }
        } else {
            state.unbounded.remove(conversationID)
        }
        states[provider] = state
        revision &+= 1
    }

    /// Drops a conversation from every rotation — call when it's cancelled or
    /// deleted so it stops counting toward everyone else's ETA.
    func forget(conversationID: UUID) {
        for provider in states.keys {
            guard var state = states[provider] else { continue }
            state.rotation.removeAll { $0 == conversationID }
            state.remaining.removeValue(forKey: conversationID)
            state.unbounded.remove(conversationID)
            if state.lastServed == conversationID { state.lastServed = nil }
            states[provider] = state
        }
        revision &+= 1
    }

    /// Clears every rotation and the learned durations. Tests only — the
    /// scheduler is a singleton, so without this one test's timing data skews
    /// the next one's ETA.
    func resetForTesting() {
        states.removeAll()
        revision &+= 1
    }

    /// Reclaims a slot whose holder never released it.
    ///
    /// Observed in the wild: a Draw Things run finished server-side and the
    /// client's task never resumed, so the slot was held indefinitely and every
    /// other conversation queued behind a phantom. This does not fix that hang
    /// — it stops one hang from wedging the backend for the rest of the session.
    func sweepStuckSlots(now: Date = Date()) {
        for provider in states.keys {
            guard var state = states[provider],
                  let holder = state.holder,
                  let since = state.holderSince else { continue }

            // Generous: video renders legitimately take many minutes.
            let ceiling = max(600, (state.averageDuration ?? 60) * 6)
            let held = now.timeIntervalSince(since)
            guard held > ceiling else { continue }

            log.error("SLOT-TIMEOUT \(provider.rawValue, privacy: .public) conv=\(self.tag(holder), privacy: .public) held=\(held, format: .fixed(precision: 0))s ceiling=\(ceiling, format: .fixed(precision: 0))s — force-releasing \(self.snapshot(provider), privacy: .public)")

            state.holder = nil
            state.holderSince = nil
            states[provider] = state
            grantNext(provider: provider)
        }
    }

    private func startWatchdog() {
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000) // 30s
                await MainActor.run { self?.sweepStuckSlots() }
            }
        }
    }

    /// After a yield, give other conversations a moment to submit; then grant
    /// to whoever is waiting — which may be the conversation that yielded.
    private func scheduleGraceKick(provider: ModelProvider) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            self?.grantNext(provider: provider)
        }
    }

    private func grantNext(provider: ModelProvider) {
        guard var state = states[provider], state.holder == nil else { return }

        // Conversations with nothing queued drop out of the cycle so they don't
        // hold a place they aren't using.
        let waiting = Set(state.waiters.map(\.conversationID))
        // Keep conversations that have declared pending work, even if nothing is
        // parked right now — the dispatch queue submits its next item a moment
        // after the previous one finishes, and dropping it from the cycle in
        // that gap is what let local batches monopolise the backend.
        state.rotation.removeAll {
            !waiting.contains($0) && (state.remaining[$0] ?? 0) == 0 && !state.unbounded.contains($0)
        }

        guard !state.waiters.isEmpty else {
            states[provider] = state
            revision &+= 1
            return
        }

        // Continue the cycle after whoever went last.
        let order = state.rotation
        var candidates: [UUID] = order
        if let lastServed = state.lastServed, let index = order.firstIndex(of: lastServed) {
            candidates = Array(order[(index + 1)...]) + Array(order[...index])
        }

        let next = candidates.first { conversation in
            state.waiters.contains { $0.conversationID == conversation }
        } ?? state.waiters[0].conversationID

        guard let waiterIndex = state.waiters.firstIndex(where: { $0.conversationID == next }) else {
            states[provider] = state
            return
        }
        let waiter = state.waiters.remove(at: waiterIndex)
        state.holder = next
        state.holderSince = Date()
        state.lastServed = next
        states[provider] = state
        revision &+= 1
        log.notice("GRANT-next \(provider.rawValue, privacy: .public) conv=\(self.tag(next), privacy: .public) \(self.snapshot(provider), privacy: .public)")

        waiter.continuation.resume()
    }

    // MARK: Introspection

    func status(provider: ModelProvider, conversationID: UUID) -> Status {
        guard Self.isSerialized(provider), let state = states[provider] else { return Status() }

        var status = Status()
        status.isRunning = state.holder == conversationID
        status.contenders = Set(state.rotation).union(state.waiters.map(\.conversationID)).count

        if !status.isRunning {
            // Position in the cycle, counting from whoever runs next.
            let order = state.rotation
            var candidates: [UUID] = order
            if let lastServed = state.lastServed, let index = order.firstIndex(of: lastServed) {
                candidates = Array(order[(index + 1)...]) + Array(order[...index])
            }
            let queued = candidates.filter { conversation in
                state.waiters.contains { $0.conversationID == conversation }
            }
            if let place = queued.firstIndex(of: conversationID) {
                status.positionInLine = place + 1
            }
        }
        return status
    }

    /// Average duration of a single run on this backend, once one has finished.
    func averageDuration(provider: ModelProvider) -> TimeInterval? {
        states[provider]?.averageDuration
    }

    /// Seconds until this conversation's remaining runs are all done, counting
    /// the turns other conversations take in between.
    ///
    /// With N runs left and the cycle interleaving one run each, the last one
    /// lands after N−1 of your own runs plus, for every other conversation, as
    /// many of theirs as fit into the gaps.
    func estimatedCompletion(provider: ModelProvider, conversationID: UUID) -> TimeInterval? {
        guard Self.isSerialized(provider), let state = states[provider],
              let average = state.averageDuration else { return nil }
        guard let mine = state.remaining[conversationID], mine > 0 else { return nil }

        let order = state.rotation
        let myIndex = order.firstIndex(of: conversationID)
        let lastIndex = state.lastServed.flatMap { order.firstIndex(of: $0) }

        var runsAhead = mine - 1
        for other in order where other != conversationID {
            // An unbounded batch always has another permutation ready, so it
            // fills every gap it is offered.
            let theirs = state.remaining[other] ?? (state.unbounded.contains(other) ? Int.max : 0)
            guard theirs > 0 else { continue }
            // A conversation earlier in the cycle than us gets one extra turn
            // before our final run.
            var slots = mine - 1
            if let myIndex, let otherIndex = order.firstIndex(of: other) {
                let pivot = lastIndex ?? -1
                let otherGoesFirst = position(of: otherIndex, after: pivot, count: order.count)
                    < position(of: myIndex, after: pivot, count: order.count)
                if otherGoesFirst { slots += 1 }
            }
            runsAhead += min(theirs, max(0, slots))
        }

        return average * Double(runsAhead + 1)
    }

    /// Distance from `pivot` forward through the cycle, so two conversations can
    /// be compared by who comes up sooner.
    private func position(of index: Int, after pivot: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (index - pivot - 1 + count * 2) % count
    }
}

/// Live Draw Things progress, keyed by conversation.
///
/// Deliberately separate from ChatView's own state: reading progress in the
/// chat's `body` meant every sampling step re-rendered the whole view, which
/// dismissed any menu the user had open. Only the leaf views that actually draw
/// progress observe this.
@MainActor
final class DrawThingsProgressStore: ObservableObject {
    static let shared = DrawThingsProgressStore()

    @Published private(set) var byConversation: [UUID: DrawThingsProgress] = [:]

    /// When each conversation's local progress was last written.
    ///
    /// The preview has two possible sources — this store for a generation
    /// running here, and `ImageProgressSync` for one running on another device
    /// — and it used to prefer this one unconditionally. A leftover local frame
    /// from an interrupted run therefore outranked the live remote frame
    /// forever. Comparing timestamps lets the preview show whichever side is
    /// actually generating right now.
    private var updatedAt: [UUID: Date] = [:]

    func lastUpdate(for conversationID: UUID) -> Date? {
        updatedAt[conversationID]
    }

    /// Drop any retained frame for a conversation.
    ///
    /// The store was only ever cleared on a `.finished` event, which an
    /// interrupted or cancelled run never sends — so the last latent of a dead
    /// generation stayed on screen indefinitely, and the next run appeared to
    /// be showing someone else's picture. Call this when a generation starts
    /// and when one is cancelled.
    func clear(for conversationID: UUID) {
        updatedAt.removeValue(forKey: conversationID)
        guard byConversation[conversationID] != nil else { return }
        byConversation.removeValue(forKey: conversationID)
    }

    func update(_ progress: DrawThingsProgress?, for conversationID: UUID) {
        if let progress {
            byConversation[conversationID] = progress
            updatedAt[conversationID] = Date()
        } else {
            byConversation.removeValue(forKey: conversationID)
            updatedAt.removeValue(forKey: conversationID)
        }
    }

    func progress(for conversationID: UUID) -> DrawThingsProgress? {
        byConversation[conversationID]
    }
}

// MARK: - Image progress across devices

/// Publishes Draw Things progress from the device that's executing so the
/// device that dispatched the prompt can show it.
///
/// Mirrors `RemoteCodeSessionMonitor`: a small file in `ConversationSync/`,
/// written every few seconds and polled at the same cadence. Deliberately not
/// part of `DispatchQueue.json` — that file is fully decrypted and rewritten on
/// every touch, and is already over the CloudKit signal payload cap once images
/// are attached.
struct ImageProgressPayload: Codable, Equatable {
    var conversationID: UUID
    var stage: String
    var step: Int
    var totalSteps: Int
    var fractionCompleted: Double
    var estimatedTimeRemaining: TimeInterval?
    /// Small JPEG of the latent preview. The latent is 1/8 scale, so this is a
    /// few KB — small enough to rewrite every few seconds.
    var previewJPEG: Data?
    var updatedAt: Date
    var isFinished: Bool

    /// Per-step cadence implied by the ETA, for a reader deciding whether this
    /// run has gone quiet. The payload carries no step duration of its own, and
    /// adding a field would make older devices' files unreadable.
    var impliedStepDuration: TimeInterval? {
        guard let estimatedTimeRemaining, estimatedTimeRemaining > 0 else { return nil }
        // The publisher's estimate is (remaining steps + 1) steps' worth.
        let stepsLeft = max(1, totalSteps - step + 1)
        return estimatedTimeRemaining / Double(stepsLeft)
    }

    static let filePrefix = "ImageProgressSync_"

    static func fileName(for conversationID: UUID) -> String {
        "\(filePrefix)\(conversationID.uuidString).json"
    }
}

/// Publishes image-generation progress from the executing device and reads it
/// on the device that dispatched the prompt.
///
/// Same shape as `RemoteCodeSessionMonitor`: a small file under
/// `ConversationSync/`, rewritten on a few-second cadence and polled at the same
/// rate. Kept out of `DispatchQueue.json` on purpose — that file is decrypted
/// and rewritten in full on every touch, and is already past the CloudKit signal
/// payload cap once images are attached.
@MainActor
final class ImageProgressSync: ObservableObject {

    static let shared = ImageProgressSync()

    /// Progress reported by a remote device, keyed by conversation.
    @Published private(set) var remote: [UUID: ImageProgressPayload] = [:]

    private var lastWrite: [UUID: Date] = [:]
    private var throttles: [UUID: ProgressThrottle] = [:]
    /// When each conversation's last generation finished, so a straggler frame
    /// from it cannot repopulate the preview after the fact.
    private var finishedAt: [UUID: Date] = [:]
    /// Newest payload timestamp ever ACCEPTED for a conversation.
    ///
    /// Tracked separately from `remote` because `remote` gets cleared — on
    /// finish, on cancel, and (formerly) whenever an iCloud read failed. The
    /// staleness check read `remote[id]`, so every clear reopened the door to
    /// an older frame, and a stale file payload would be accepted, then
    /// overwritten by the live push, then accepted again on the next poll. That
    /// is what made the preview flip between the current generation and a ghost
    /// of a dead one. A high-water mark that survives clears makes this
    /// receiver genuinely monotonic, which is what the multi-transport design
    /// requires: the same payload arrives over LAN, CloudKit and the file
    /// poller, in no particular order.
    private var lastAcceptedAt: [UUID: Date] = [:]
    private var pollTimer: Timer?
    private var watched: Set<UUID> = []

    private let log = Logger(subsystem: "com.blaineam.Ari", category: "image-sync")

    /// Every step would be near-continuous iCloud writes.
    /// About once a second: often enough for the step count, ETA and preview
    /// on the other device to read as live, rare enough for iCloud Drive.
    private let writeInterval: TimeInterval = 1

    /// Time source for the write throttle; tests step it by hand.
    var clock: () -> Date = Date.init

    /// Where an encoded payload goes: the LAN first, then CloudKit, in the
    /// app; a recorder in tests.
    var deliver: @MainActor (_ payload: Data, _ conversationID: UUID) -> Void = { data, conversationID in
        LANPeerTransport.shared.broadcast(type: "imageProgress", payload: data)
        CloudKitSignalService.shared.sendSignal(
            type: "imageProgress",
            contextID: conversationID.uuidString,
            payloadJSON: data
        )
    }

    private static func syncDirectory() -> URL {
        Storage.getCloudURL().appendingPathComponent("ConversationSync", isDirectory: true)
    }

    private static func fileURL(for conversationID: UUID) -> URL {
        syncDirectory().appendingPathComponent(ImageProgressPayload.fileName(for: conversationID))
    }

    // MARK: Executing side

    /// Publishes a progress update for a conversation being run on this device.
    func publish(_ progress: DrawThingsProgress, conversationID: UUID, isPrivate: Bool) {
        let now = clock()
        let finished = progress.stage == .finished
        var throttle = throttles[conversationID] ?? ProgressThrottle(interval: writeInterval)
        let emit = throttle.shouldEmit(at: now.timeIntervalSinceReferenceDate, force: finished)
        throttles[conversationID] = throttle
        guard emit else { return }
        lastWrite[conversationID] = now

        // The latent preview is 1/8 scale, so a JPEG of it is a few KB — small
        // enough to ship every few seconds.
        let previewJPEG = progress.previewPNG.flatMap { png -> Data? in
            guard let image = CGImage.create(from: png) else { return nil }
            return image.drawThingsJPEGData(quality: 0.7)
        }

        let payload = ImageProgressPayload(
            conversationID: conversationID,
            stage: progress.stage.rawValue,
            step: progress.step,
            totalSteps: progress.totalSteps,
            fractionCompleted: progress.fractionCompleted,
            estimatedTimeRemaining: progress.estimatedTimeRemaining,
            previewJPEG: previewJPEG,
            updatedAt: now,
            isFinished: finished
        )

        log.notice("PUBLISH conv=\(conversationID.uuidString.prefix(8), privacy: .public) stage=\(payload.stage, privacy: .public) step=\(payload.step, privacy: .public)/\(payload.totalSteps, privacy: .public) preview=\(previewJPEG?.count ?? 0, privacy: .public)B")
        DispatchDiagnosticLog.log("image progress conv=\(conversationID.uuidString.prefix(8)) step=\(payload.step)/\(payload.totalSteps) preview=\(previewJPEG?.count ?? 0)B")

        // Push is the real transport. The iCloud Drive file stays as a fallback
        // for a device that missed a signal, but it is far too slow to drive a
        // few-second cadence on its own.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let signalData = try? encoder.encode(payload) {
            // LAN FIRST, then CloudKit.
            //
            // The queue, heartbeats and assistant deltas already go over the
            // local link; image progress did not, so the single
            // highest-frequency and most latency-visible payload in the app —
            // the preview the user is watching — took a full CloudKit round
            // trip on top of its own few-second cadence, on two machines
            // sitting on the same network. That is what "syncing feels
            // sluggish" is.
            //
            // Sending over both is safe and deliberate: `apply` is monotonic on
            // a high-water mark, so whichever copy arrives second is dropped,
            // and a device that is not on the LAN still gets the cloud copy.
            deliver(signalData, conversationID)
        }

        Task.detached(priority: .utility) {
            await ImageProgressSync.write(payload, isPrivate: isPrivate)
        }
    }

    /// Drop a conversation's retained remote progress — used when a run is
    /// cancelled, which produces no `isFinished` payload of its own.
    func clear(conversationID: UUID) {
        remote.removeValue(forKey: conversationID)
        finishedAt[conversationID] = Date()
        lastAcceptedAt[conversationID] = Date()
        // Delete the on-disk payload too. Leaving it lets the poller resurrect
        // a dead run's last frame minutes later.
        let url = Self.fileURL(for: conversationID)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Apply a payload from ANY source — push or file poll — with the
    /// staleness and finished guards that keep a dead run's last frame from
    /// coming back.
    func apply(_ payload: ImageProgressPayload) {
        // Compared against the high-water mark, NOT against `remote` — see
        // `lastAcceptedAt`. Anything at or before what we already took is a
        // duplicate from one of the other transports, or a leftover file.
        if let ceiling = lastAcceptedAt[payload.conversationID],
           payload.updatedAt < ceiling {
            DispatchDiagnosticLog.log("preview REJECTED (older) conv=\(payload.conversationID.uuidString.prefix(8)) step=\(payload.step)/\(payload.totalSteps)")
            return
        }
        if payload.isFinished {
            remote.removeValue(forKey: payload.conversationID)
            finishedAt[payload.conversationID] = payload.updatedAt
            lastAcceptedAt[payload.conversationID] = payload.updatedAt
            return
        }
        if let finished = finishedAt[payload.conversationID],
           payload.updatedAt <= finished {
            DispatchDiagnosticLog.log("preview REJECTED (after finish) conv=\(payload.conversationID.uuidString.prefix(8)) step=\(payload.step)/\(payload.totalSteps)")
            return
        }
        lastAcceptedAt[payload.conversationID] = payload.updatedAt
        DispatchDiagnosticLog.log("preview accepted conv=\(payload.conversationID.uuidString.prefix(8)) step=\(payload.step)/\(payload.totalSteps) bytes=\(payload.previewJPEG?.count ?? 0)")
        remote[payload.conversationID] = payload
    }

    /// Applies a payload pushed from the executing device.
    func applyRemote(_ data: Data?) {
        guard let data else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(ImageProgressPayload.self, from: data) else {
            log.error("SIGNAL decode failed (\(data.count, privacy: .public)B)")
            return
        }
        log.notice("SIGNAL conv=\(payload.conversationID.uuidString.prefix(8), privacy: .public) stage=\(payload.stage, privacy: .public) step=\(payload.step, privacy: .public)/\(payload.totalSteps, privacy: .public) finished=\(payload.isFinished, privacy: .public)")

        // One guarded path for every transport. This used to carry its own copy
        // of the staleness and finished checks, which then drifted from the
        // one the file poller used.
        apply(payload)
    }

    /// Removes the sync file once a generation is done, so a stale preview can't
    /// linger on the sending device.
    func finish(conversationID: UUID) {
        lastWrite.removeValue(forKey: conversationID)
        throttles.removeValue(forKey: conversationID)

        let done = ImageProgressPayload(
            conversationID: conversationID,
            stage: DrawThingsStage.finished.rawValue,
            step: 0, totalSteps: 0, fractionCompleted: 1,
            estimatedTimeRemaining: nil, previewJPEG: nil,
            updatedAt: clock(), isFinished: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let signalData = try? encoder.encode(done) {
            // Same two-transport delivery as `publish` — the end of a
            // generation should clear the preview as promptly as the frames
            // arrived.
            deliver(signalData, conversationID)
        }

        let url = Self.fileURL(for: conversationID)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func write(_ payload: ImageProgressPayload, isPrivate: Bool) async {
        let directory = syncDirectory()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(payload) else { return }

        // Private conversations get the same treatment as the rest of their
        // content — a preview frame is conversation content.
        if isPrivate, let encrypted = try? EncryptionManager.shared.encrypt(data) {
            data = encrypted
        }
        let url = fileURL(for: payload.conversationID)
        do {
            try data.write(to: url, options: .atomic)
            shared.log.notice("WROTE \(data.count, privacy: .public)B -> \(url.path, privacy: .public)")
        } catch {
            // Silently swallowing this is how the whole feature looked like it
            // simply didn't exist.
            shared.log.error("WRITE-FAILED \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Dispatching side

    /// Starts polling for conversations whose prompts are running elsewhere.
    func watch(_ conversationIDs: Set<UUID>) {
        guard watched != conversationIDs else { return }
        watched = conversationIDs

        pollTimer?.invalidate()
        pollTimer = nil
        guard !conversationIDs.isEmpty else {
            remote.removeAll()
            return
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: writeInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        poll()
    }

    private func poll() {
        for conversationID in watched {
            let url = Self.fileURL(for: conversationID)
            Task.detached(priority: .utility) {
                // A file that won't read is NOT evidence the run ended. This
                // used to drop the live payload, which both blanked the preview
                // and — because the staleness check read `remote` — cleared the
                // guard that keeps an older frame out. Pushes are the real
                // transport; the file is only a fallback, and its absence says
                // nothing. `finish` and `clear` are what end a preview.
                guard let raw = await iCloudRetry.readWithRetry(url: url) else { return }
                var data = raw
                if let decrypted = try? EncryptionManager.shared.decrypt(raw) { data = decrypted }

                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard let payload = try? decoder.decode(ImageProgressPayload.self, from: data) else { return }

                // Route through the SAME guarded path as a pushed payload.
                //
                // This used to assign `remote[...]` directly, bypassing the
                // staleness and finished checks — so a leftover file from an
                // interrupted run was re-read every few seconds and overwrote
                // the live payload, flipping the preview between the current
                // generation and a ghost of the dead one and making the step
                // count oscillate between the two.
                await MainActor.run {
                    ImageProgressSync.shared.apply(payload)
                }
            }
        }
    }
}
