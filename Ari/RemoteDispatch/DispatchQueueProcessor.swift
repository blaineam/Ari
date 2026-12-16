//
//  DispatchQueueProcessor.swift
//  Ari
//
//  Monitors and processes queued prompts from iCloud sync
//

import Foundation
import Combine

@MainActor
class DispatchQueueProcessor: ObservableObject {
    static let shared = DispatchQueueProcessor()

    /// True while ANY dispatched prompt is in flight on this device. Kept as a
    /// stored mirror of `inFlightPrompts` because the UI binds to it.
    @Published var isProcessing = false
    /// The most recently claimed prompt — UI only. Fairness and the dispatch
    /// gate read `processingConversations`, which knows about all of them.
    @Published var currentPrompt: QueuedPrompt?

    /// Conversations whose dispatched work is in flight here.
    ///
    /// A dispatched `.template` or `.repeat` runs every iteration inside ONE
    /// `processPrompt` call. While that was also the only thing the device
    /// would run, a single queue entry owned the machine from its first
    /// permutation to its last: `pickAndProcessNext`'s round-robin sort never
    /// got to run again, so a second conversation's repeats waited for the
    /// whole batch. Rotating queue ENTRIES is not enough when one entry is a
    /// hundred prompts.
    ///
    /// Batches from different conversations now overlap here, and the actual
    /// model runs are still serialized one at a time downstream by
    /// `LocalRunScheduler` — which rotates per prompt, not per batch, and is
    /// the thing that was always meant to arbitrate this.
    @Published private(set) var processingConversations: Set<UUID> = []

    /// In-flight prompts by id, with the task running each so a local prompt
    /// can preempt a single.
    private var inFlightPrompts: [UUID: QueuedPrompt] = [:]

    /// How many dispatched batches may be in flight at once. Small: every one
    /// of them still queues for the same single model slot, so more than a
    /// handful only deepens the line.
    private static let maxConcurrentBatches = 3
    @Published var isRunning = false
    @Published var queueItems: [QueuedPrompt] = []

    /// Callback to execute a prompt — set by ChatView to integrate with Bot/LLM
    var onExecutePrompt: ((QueuedPrompt, UUID) async -> String?)?

    /// Callback when a prompt THIS device sent completes on a remote device
    /// ChatView sets this to reload the conversation from iCloud
    var onRemotePromptCompleted: ((QueuedPrompt) -> Void)?

    /// Callback fired every 3 seconds while remote prompts are actively processing
    /// ChatView sets this to periodically reload conversations for real-time visibility
    var onRemotePromptProcessing: (() -> Void)?

    /// Track prompt IDs we've already handled completion for (avoid duplicate reloads)
    private var handledCompletions: Set<UUID> = []
    /// Fallback dedup key (prompt IDs can change across decodes if missing from JSON)
    private var handledCompletionKeys: Set<String> = []

    private var checkTimer: Timer?
    private var pruneTimer: Timer?
    private var iCloudResolvedObserver: NSObjectProtocol?
    private var lastLoggedQueueSignature: String?
    /// Legacy single-file store, migrated away from on first run. See
    /// `migrateFromSharedQueueFile()`.
    private let legacyQueueFilename = "DispatchQueue.json"
    private let queueDirectoryName = "DispatchQueue"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Watches the queue directory so a peer's write is noticed immediately
    /// instead of on the next poll tick.
    private var directoryWatcher: UbiquitousDirectoryWatcher?

    private init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Lifecycle

    func startMonitoring() {
        // Screenshot mode: a demo instance must never poll — let alone claim —
        // the owner's real dispatch queue.
        if AriScreenshotMode.isActive { return }
        guard !isRunning else { return }
        isRunning = true

        Task { await migrateFromSharedQueueFile() }

        // Prune terminal prompts. Nothing called `cleanup()` before, so this
        // directory grew without bound — one device reached 1009 files, and
        // because every poll enumerates it through FileProvider (a SYNCHRONOUS
        // XPC round-trip per file for the ubiquitous-download status), each
        // 3-second tick took far longer than 3 seconds. Remote dispatch stopped
        // dead with a queue full of prompts that were never even claimed.
        Task { await pruneTerminalPrompts() }
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.pruneTerminalPrompts() }
        }

        // Check for work every 3 seconds (CloudKit push accelerates when available)
        checkTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForWork()
            }
        }

        // NSMetadataQuery is the only API that actually reports ubiquitous file
        // changes. Enumerating the directory on a timer — what this used to rely
        // on exclusively — never asks the sync daemon for anything, so a peer's
        // write could sit unnoticed for as long as iCloud felt like taking.
        attachDirectoryWatcher()

        // `startMonitoring()` runs from ChatView's onAppear, which happens
        // BEFORE the iCloud container URL resolves — the log shows several
        // "iCloud URL not yet resolved, using local storage temporarily" lines
        // ahead of "container URL resolved". The watcher therefore attached to
        // the temporary LOCAL directory and never saw a single peer write for
        // the rest of the session. Re-attach once the real container appears.
        iCloudResolvedObserver = NotificationCenter.default.addObserver(
            forName: iCloudManager.iCloudURLResolvedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.attachDirectoryWatcher()
                // Prune HERE too. `startMonitoring()` runs before the container
                // resolves, so the startup prune ran against the temporary
                // local directory, found nothing, and said nothing — on iOS,
                // where the app is relaunched or suspended long before the
                // 30-minute timer, it therefore never ran at all. One device
                // reached 1756 files that way, which is enough enumeration to
                // trip the scene-update watchdog.
                await self?.pruneTerminalPrompts()
                await self?.checkForWork()
            }
        }

        DispatchDiagnosticLog.log("processor started — binary \(DispatchDiagnosticLog.buildStamp), device \(DeviceIdentification.deviceID), passphrase \(PassphraseManager.shared.passphraseFingerprint())")
    }

    /// (Re)point the ubiquitous watcher at the current queue directory.
    /// Safe to call repeatedly — the previous watcher is torn down first.
    private func attachDirectoryWatcher() {
        guard let directory = queueDirectory() else { return }
        if let existing = directoryWatcher, existing.directory == directory { return }
        directoryWatcher?.stop()
        let watcher = UbiquitousDirectoryWatcher(directory: directory, filePattern: "*.json")
        watcher.onChange = { [weak self] in
            Task { @MainActor in await self?.checkForWork() }
        }
        watcher.start()
        directoryWatcher = watcher
        DispatchDiagnosticLog.log("watching \(directory.path)")
    }

    func stopMonitoring() {
        checkTimer?.invalidate()
        checkTimer = nil
        pruneTimer?.invalidate()
        pruneTimer = nil
        if let observer = iCloudResolvedObserver {
            NotificationCenter.default.removeObserver(observer)
            iCloudResolvedObserver = nil
        }
        directoryWatcher?.stop()
        directoryWatcher = nil
        isRunning = false
        for (_, task) in executionTasks { task.cancel() }
        executionTasks.removeAll()
        inFlightPrompts.removeAll()
        processingConversations.removeAll()
        isProcessing = false
        currentPrompt = nil
        print("🔄 DispatchQueueProcessor stopped")
    }

    // MARK: - Queue File I/O

    // MARK: Per-prompt file store
    //
    // One file per prompt (`DispatchQueue/<promptID>.json`) rather than a single
    // shared `DispatchQueue.json`.
    //
    // The shared file was read-modify-write from every device: `updatePrompt`
    // loaded the whole queue, changed one entry and rewrote the lot. Two devices
    // touching the queue at once — which is the normal case, since the executor
    // is writing status transitions while the dispatcher is writing cancels —
    // meant last-writer-wins across EVERY prompt, silently discarding the other
    // device's changes. That is the single biggest source of "sometimes it works
    // and sometimes it doesn't": completions that never registered, cancels that
    // didn't take, prompts that reverted to `queued`.
    //
    // Per-prompt files make concurrent writes touch disjoint objects, so there
    // is nothing to clobber. `AriHelpersRegistry` already made exactly this move
    // for heartbeats and for exactly this reason.

    /// Test seam: a stand-in for the iCloud container, so the queue's
    /// file-level behaviour (per-prompt files, delete-by-absence, encryption at
    /// rest) can be exercised in a temp directory. Always nil in the app.
    var queueContainerOverride: URL?

    private func queueDirectory() -> URL? {
        guard let containerURL = queueContainerOverride ?? iCloudManager.shared.getICloudContainerURL() else {
            return nil
        }
        let directory = containerURL.appendingPathComponent(queueDirectoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    private func promptURL(for id: UUID) -> URL? {
        queueDirectory()?.appendingPathComponent("\(id.uuidString).json")
    }

    /// Whether this prompt still has a file in the shared queue directory.
    ///
    /// A prompt removed from the directory is GONE — deleted deliberately, or
    /// pruned — and must never run. `freshestCopy` falls back to the in-memory
    /// copy when it cannot read the file, so a deleted prompt read back as
    /// whatever a peer last pushed, which is typically `queued`: deleting a
    /// stuck prompt made it look eligible instead of finished, and it was
    /// claimed on every tick. A dataless placeholder still reports as existing,
    /// so this does not mistake "not downloaded yet" for "deleted".
    private func promptFileExists(_ id: UUID) -> Bool {
        guard let url = promptURL(for: id) else { return true }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func loadQueue() -> [QueuedPrompt] {
        guard let queue = loadQueueSafe() else { return queueItems }
        return queue
    }

    /// Returns nil when the directory itself is unreadable, so callers keep
    /// last-known state. An individual prompt that fails to decode (mid-sync
    /// partial write) is skipped rather than failing the whole read — with one
    /// file per prompt, one bad file no longer blinds us to all the others.
    /// Async form of `loadQueueSafe` that keeps the blocking iCloud reads off the
    /// main actor. Decryption stays main-actor because it reaches the keychain.
    private func loadQueueOffMain() async -> [QueuedPrompt]? {
        guard let directory = queueDirectory() else { return nil }

        // Reads AND decryption both happen off the main actor. Decryption was
        // the more expensive half: each prompt can cost a full AES-GCM pass per
        // historical passphrase, and this runs every 3 seconds.
        return await CloudIO.run { [self] () -> [QueuedPrompt]? in
            guard let raw = Self.readQueueFiles(in: directory) else { return nil }
            var prompts = raw.map { decryptIfNeeded($0) }
            // Stable order so `queueItems` comparisons don't churn SwiftUI purely
            // because the filesystem handed the directory back differently.
            prompts.sort { ($0.batchIndex ?? 0, $0.createdAt) < ($1.batchIndex ?? 0, $1.createdAt) }
            return prompts
        }
    }

    private func loadQueueSafe() -> [QueuedPrompt]? {
        guard let directory = queueDirectory() else { return nil }

        ensureDownloaded(directory)

        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey],
                options: .skipsHiddenFiles
            )
        } catch {
            return nil
        }

        var prompts: [QueuedPrompt] = []
        for file in files where file.pathExtension == "json" {
            ensureDownloaded(file)
            guard let data = try? Data(contentsOf: file), !data.isEmpty else { continue }
            guard let prompt = try? decoder.decode(QueuedPrompt.self, from: data) else { continue }
            prompts.append(decryptIfNeeded(prompt))
        }
        // Stable order so `queueItems` comparisons don't churn SwiftUI purely
        // because the filesystem handed the directory back differently.
        prompts.sort { ($0.batchIndex ?? 0, $0.createdAt) < ($1.batchIndex ?? 0, $1.createdAt) }
        return prompts
    }

    /// Fold the legacy shared file into per-prompt files, once.
    private func migrateFromSharedQueueFile() async {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else { return }
        let legacyURL = containerURL.appendingPathComponent(legacyQueueFilename)
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }

        ensureDownloaded(legacyURL)
        if let data = try? Data(contentsOf: legacyURL), !data.isEmpty,
           let prompts = try? decoder.decode([QueuedPrompt].self, from: data) {
            for prompt in prompts {
                // Already-encrypted prompts stay as they are — writePrompt
                // re-encrypts only what isn't.
                writePrompt(prompt, signal: false)
            }
            print("🔄 Migrated \(prompts.count) prompts from DispatchQueue.json to per-prompt files")
        }
        try? FileManager.default.removeItem(at: legacyURL)
    }

    /// Trigger iCloud download if the file is a cloud-only stub
    /// Reads the per-prompt queue files WITHOUT touching the main actor.
    ///
    /// These files live in iCloud, so `Data(contentsOf:)` blocks for as long as
    /// the sync daemon needs to materialize each one — unbounded, and on a phone
    /// that has never downloaded them, many seconds. `DispatchQueueProcessor` is
    /// `@MainActor`, so doing this inline stalled scene updates and iOS killed
    /// the app with 0x8BADF00D "scene-update watchdog transgression: exhausted
    /// real (wall clock) time allowance of 10.00 seconds" — while burning only
    /// 0.034s of app CPU, because it was parked in `read`, not computing.
    /// Decoding stays here too; only the (main-actor) decryption hops back.
    nonisolated static func readQueueFiles(in directory: URL) -> [QueuedPrompt]? {
        Self.ensureDownloadedNonisolated(directory)

        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey],
                options: .skipsHiddenFiles
            )
        } catch {
            return nil
        }

        // MUST match the encoder, which writes `.iso8601`. This used to be a
        // bare `JSONDecoder()`, whose default date strategy expects a NUMERIC
        // timestamp — so every prompt file failed to decode, each was silently
        // `continue`d, and this returned an EMPTY array instead of an error.
        // `loadQueueOffMain` is the only path `checkForWork` uses, so the device
        // saw an empty queue on every tick and never claimed anything. Remote
        // dispatch looked completely dead with no error logged anywhere.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var prompts: [QueuedPrompt] = []
        for file in files where file.pathExtension == "json" {
            Self.ensureDownloadedNonisolated(file)
            guard let data = try? Data(contentsOf: file), !data.isEmpty else { continue }
            guard let prompt = try? decoder.decode(QueuedPrompt.self, from: data) else { continue }
            prompts.append(prompt)
        }
        return prompts
    }

    nonisolated static func ensureDownloadedNonisolated(_ url: URL) {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem == true,
               resourceValues.ubiquitousItemDownloadingStatus != .current {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
        } catch {
            // Not an iCloud file or already downloaded — fine
        }
    }

    private func ensureDownloaded(_ url: URL) {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem == true {
                let status = resourceValues.ubiquitousItemDownloadingStatus
                if status != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
            }
        } catch {
            // Not an iCloud file or already downloaded — fine
        }
    }

    /// Bring one prompt's file up to date before making a decision about it.
    ///
    /// Replaces the old `forceRefreshQueueFile()`, which evicted the shared
    /// queue file and re-downloaded it, blocking up to 3 seconds — before EVERY
    /// prompt and between EVERY iteration of a template/repeat/retry batch. A
    /// 20-item batch spent up to a minute doing nothing but that, and eviction
    /// could also race an upload of the very file being evicted.
    ///
    /// Cancel and pause no longer need it at all: those arrive as CloudKit/LAN
    /// pushes (`handleSignalWithPayload`), so the in-memory queue is already
    /// current. This is now just a cheap nudge for the file the sync daemon may
    /// not have fetched yet.
    private func refreshPromptFile(_ id: UUID) {
        guard let url = promptURL(for: id) else { return }
        ensureDownloaded(url)
    }

    /// Best available copy of one prompt: its own file if readable, otherwise
    /// whatever the last push left in memory.
    ///
    /// Reads a single small file instead of the whole queue — the control-flow
    /// checks below run per iteration of a batch, and decrypting every prompt in
    /// the queue just to read one flag is what made pause/cancel feel sluggish.
    private func freshestCopy(of id: UUID) -> QueuedPrompt? {
        if let url = promptURL(for: id),
           let data = try? Data(contentsOf: url), !data.isEmpty,
           let prompt = try? decoder.decode(QueuedPrompt.self, from: data) {
            return decryptIfNeeded(prompt)
        }
        return queueItems.first(where: { $0.id == id })
    }

    /// Check if any prompt in the same batch has been cancelled or paused
    /// Returns true if the batch should be stopped
    func isBatchCancelledOrPaused(_ prompt: QueuedPrompt) -> Bool {
        guard let batchID = prompt.batchID else { return false }
        let queue = loadQueue()
        let batchMates = queue.filter { $0.batchID == batchID }
        return batchMates.contains { $0.cancelRequested || $0.status == .cancelled || $0.pauseRequested }
    }

    /// Cancel all remaining queued prompts in a batch
    func cancelBatch(_ batchID: UUID) {
        let pending = loadQueue()
            .filter { $0.batchID == batchID && ($0.status == .queued || $0.status == .assigned) }
            .map(\.id)
        guard !pending.isEmpty else { return }
        cancelPrompts(pending)
        print("🛑 Cancelled all remaining prompts in batch \(batchID)")
    }

    /// Write a set of prompts, one file each, and push only what changed.
    ///
    /// Prompts we were holding that are absent from `queue` are deleted, so
    /// `cleanup()` still works through this entry point.
    func saveQueue(_ queue: [QueuedPrompt]) {
        guard queueDirectory() != nil else { return }

        // Collapse any duplicate ids before writing, so a duplicate can't
        // survive a round trip and reappear on the next merge.
        let queue = Self.deduplicated(queue)

        // `uniqueKeysWithValues` TRAPS on a duplicate key, and `queueItems` can
        // legitimately hold two entries with the same id: the signal fast path
        // merges pushed prompts into what we already have, and any slip there
        // produces a duplicate rather than an overwrite. That made this line a
        // latent crash — one that only started firing regularly once
        // `pruneTerminalPrompts()` began calling saveQueue on a timer.
        // Last one wins, which matches the merge's own intent.
        let previous = Dictionary(queueItems.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var changed: [QueuedPrompt] = []

        for prompt in queue {
            // Only rewrite what actually differs. The old code rewrote the whole
            // queue on every touch, which on a 20-item batch meant 20x the
            // iCloud traffic per status transition.
            if previous[prompt.id] != prompt {
                writePrompt(prompt, signal: false)
                changed.append(prompt)
            }
        }

        // Delete only prompts we KNOWINGLY dropped — ids we were holding that
        // aren't in the new queue.
        //
        // Deliberately NOT "every file in the directory that isn't in `queue`".
        // `loadQueueSafe` skips a file it can't decode, which happens routinely
        // while iCloud is mid-write, so a directory-scan deletion would treat a
        // momentarily-unreadable prompt as removed and destroy live work.
        let liveIDs = Set(queue.map(\.id))
        for id in previous.keys where !liveIDs.contains(id) {
            // Never delete work that hasn't finished. Deletion here is inferred
            // from ABSENCE, and absence is not proof of intent — a caller that
            // passes a filtered subset rather than the whole queue would
            // otherwise destroy queued prompts. Absence-as-removal only holds
            // for prompts that already reached a terminal state.
            if let holding = previous[id],
               holding.status != .completed,
               holding.status != .cancelled,
               holding.status != .failed {
                DispatchDiagnosticLog.log("refusing to delete \(id): status \(holding.status.rawValue), absent from the queue passed to saveQueue")
                continue
            }
            if let url = promptURL(for: id) {
                try? FileManager.default.removeItem(at: url)
            }
        }

        queueItems = queue
        if !changed.isEmpty { publish(changed) }
    }

    /// Write a single prompt to its own file.
    func savePrompt(_ prompt: QueuedPrompt) {
        writePrompt(prompt, signal: true)
        if let index = queueItems.firstIndex(where: { $0.id == prompt.id }) {
            queueItems[index] = prompt
        } else {
            queueItems.append(prompt)
        }
    }

    private func writePrompt(_ prompt: QueuedPrompt, signal: Bool) {
        guard let url = promptURL(for: prompt.id) else { return }
        do {
            // Carry forward the flags the DISPATCHER owns.
            //
            // Per-prompt files stopped devices clobbering each OTHER'S prompts,
            // but not fields within one prompt written by a different device.
            // The executor writes its whole copy on every status transition, so
            // a cancel the dispatcher set while a prompt was mid-flight was
            // overwritten back to false and the prompt kept running — leaving
            // exactly one item alive and the Stop button looking like it would
            // not stick. These two flags are requests FROM the dispatcher; a
            // writer that did not intend to change them must never clear them.
            // Read the flags from the IN-MEMORY queue, never from the file.
            //
            // `writePrompt` is @MainActor, and `freshestCopy` does a
            // synchronous `Data(contentsOf:)` against an iCloud file — a
            // blocking FileProvider XPC round trip. Doing that on every write
            // is precisely what parks the main thread past the 10s
            // scene-update watchdog (0x8BADF00D), which this app has already
            // been killed for. `queueItems` is refreshed every 3s and on every
            // signal, so it learns a peer's cancel promptly and costs nothing.
            var outgoing = prompt
            if let known = queueItems.first(where: { $0.id == prompt.id }) {
                if known.cancelRequested { outgoing.cancelRequested = true }
                // Pause is a toggle: keep whichever pause edit is newer. Re-applying any known
                // pause here undid every resume — the play button wrote pause=false and this
                // line wrote it straight back to true from the not-yet-refreshed memory copy.
                let pause = QueuedPrompt.newerPause(known, outgoing)
                outgoing.pauseRequested = pause.requested
                outgoing.pauseChangedAt = pause.changedAt
            }
            let data = try encoder.encode(try encryptIfPrivate(outgoing))
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            if signal { publish([outgoing]) }
        } catch {
            print("❌ Failed to save dispatch prompt \(prompt.id): \(error)")
        }
    }

    /// Push changed prompts to the other devices.
    ///
    /// Payload is now just the prompts that changed rather than the entire
    /// queue, which is what kept it under the CloudKit record cap: a queue with
    /// any attached image blew past 90KB and silently degraded to a
    /// payload-free poke, forcing every receiver back onto the slow file read.
    private func publish(_ prompts: [QueuedPrompt]) {
        // A prompt that cannot be encrypted is not sent at all (see encryptIfPrivate).
        let encrypted = prompts.compactMap { try? encryptIfPrivate($0) }
        guard !encrypted.isEmpty, let data = try? encoder.encode(encrypted) else { return }
        CloudKitSignalService.shared.sendSignal(
            type: "queue",
            payloadJSON: data.count < CloudKitSignalService.maxPayloadSize ? data : nil
        )
        LANPeerTransport.shared.broadcast(type: "queue", payload: data)
    }

    // MARK: - Private Conversation Encryption
    // Private conversation prompts/results are encrypted before writing to iCloud
    // so sensitive data never sits in plaintext in a prompt file — or in a
    // CloudKit record, or in a LAN frame.

    /// Encrypt sensitive fields of a QueuedPrompt if it belongs to a private conversation
    /// Safe to call multiple times — skips if already encrypted
    ///
    /// Throws when the prompt text cannot be encrypted (key unavailable: locked
    /// or not-yet-synced keychain). This used to fall through with the text
    /// still in plaintext and `isEncrypted = true` set anyway — so a private
    /// prompt landed in the shared iCloud folder (and CloudKit / LAN payloads)
    /// readable by anyone with the file, while every reader failed to "decrypt"
    /// it and it never ran. Refusing to write is the only safe outcome.
    private func encryptIfPrivate(_ prompt: QueuedPrompt) throws -> QueuedPrompt {
        guard prompt.isPrivateConversation, !prompt.isEncrypted else { return prompt }
        var encrypted = prompt
        encrypted.prompt = try EncryptionManager.shared.encrypt(prompt.prompt).base64EncodedString()
        // Result and error: encrypted, or dropped — never left in plaintext.
        encrypted.result = prompt.result.flatMap { try? EncryptionManager.shared.encrypt($0).base64EncodedString() }
        encrypted.error = prompt.error.flatMap { try? EncryptionManager.shared.encrypt($0).base64EncodedString() }
        // Mark as encrypted so we know to decrypt on read
        encrypted.isEncrypted = true
        return encrypted
    }

    /// Decrypt sensitive fields of a QueuedPrompt if it was encrypted.
    ///
    /// `nonisolated` on purpose: `EncryptionManager` is a plain singleton with no
    /// actor isolation, and every call here can walk the passphrase history —
    /// a full AES-GCM pass per historical key. Running that on the main actor for
    /// each queued prompt, on a 3-second timer, freezes the UI in visible bursts.
    nonisolated private func decryptIfNeeded(_ prompt: QueuedPrompt) -> QueuedPrompt {
        guard prompt.isEncrypted else { return prompt }
        var decrypted = prompt

        // The prompt text is the one field that MUST decrypt. This used to
        // assign only on success but clear `isEncrypted` unconditionally, so a
        // failed decrypt left base64 ciphertext in the field and marked it
        // plaintext — the ciphertext then went to the model as the prompt, got
        // rendered in the conversation, and produced a garbage image. A key
        // mismatch between devices has to surface as a failure, not as output.
        guard let data = Data(base64Encoded: prompt.prompt),
              let plaintext = try? EncryptionManager.shared.decryptToString(data) else {
            print("🔐 [Queue] Could not decrypt prompt \(prompt.id) — leaving it encrypted for a device that holds the key")
            return prompt   // stays isEncrypted = true; callers must not run it
        }
        decrypted.prompt = plaintext

        // Result and error are best-effort: a prompt that decrypts but whose
        // result doesn't is still a usable record, and blanking is safer than
        // showing ciphertext.
        if let result = prompt.result {
            if let data = Data(base64Encoded: result),
               let text = try? EncryptionManager.shared.decryptToString(data) {
                decrypted.result = text
            } else {
                decrypted.result = nil
            }
        }
        if let error = prompt.error {
            if let data = Data(base64Encoded: error),
               let text = try? EncryptionManager.shared.decryptToString(data) {
                decrypted.error = text
            } else {
                decrypted.error = nil
            }
        }

        decrypted.isEncrypted = false
        return decrypted
    }

    // MARK: - Queue Operations

    func enqueue(_ prompt: QueuedPrompt) {
        // Miller Suite backstop: every sender (chat, App Intents, code-session control) funnels through here.
        // The entry points show the paywall; this only keeps a locked install from sending.
        guard AriSuite.shared.isPro else {
            DispatchDiagnosticLog.log("BLOCKED \(prompt.id): Remote Dispatch needs Miller Suite or the Ari unlock")
            return
        }
        var newPrompt = prompt
        newPrompt.sourceDeviceID = DeviceIdentification.deviceID
        // Round 20: every queue file is signed by its sender and checked before it runs. No key (iCloud Keychain not available or not synced yet)
        // means the prompt is recorded as failed with the reason, never sent unsigned.
        if !newPrompt.sign() {
            newPrompt.status = .failed
            newPrompt.error = "Not sent: this device could not sign the request (iCloud Keychain is unavailable or has not synced yet). Check that iCloud Keychain is on, then try again."
            newPrompt.completedAt = Date()
            DispatchDiagnosticLog.log("FAILED \(newPrompt.id): could not sign (no device signing key)")
        }
        admitThroughStopMarker(newPrompt)
        savePrompt(newPrompt)  // savePrompt handles encryption for private conversations
        print("📤 Enqueued prompt: \(prompt.prompt.prefix(50))... (encrypted: \(prompt.isPrivateConversation))")
    }

    /// This device is executing the prompt right now (never reaped as abandoned, whatever its age).
    private func isRunningHere(_ prompt: QueuedPrompt) -> Bool {
        inFlightPrompts[prompt.id] != nil || (prompt.conversationID.map { processingConversations.contains($0) } ?? false)
    }

    // Round 20 (replay): `status`, `assignedDeviceID` and `completedAt` are not covered by the signature, so someone who can write the
    // container could set a finished signed prompt back to `queued`. This device remembers every prompt it saw finish and never runs it again.
    static let finishedPromptsKey = "DispatchQueue_FinishedPromptIDs"
    private static let finishedPromptsLimit = 2000

    private var finishedPromptIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.finishedPromptsKey) ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(Self.finishedPromptsLimit)), forKey: Self.finishedPromptsKey) }
    }

    private func noteFinishedIfTerminal(_ prompt: QueuedPrompt) {
        guard prompt.status == .completed || prompt.status == .failed || prompt.status == .cancelled else { return }
        var known = finishedPromptIDs
        let id = prompt.id.uuidString
        guard !known.contains(id) else { return }
        known.append(id)
        finishedPromptIDs = known
    }

    private var awaitingSigningKeyLogged = Set<UUID>()

    /// A preempted prompt is requeued on purpose: it must not look finished (the chat handler may have written a terminal state while it unwound).
    func forgetFinished(_ id: UUID) {
        finishedPromptIDs = finishedPromptIDs.filter { $0 != id.uuidString }
    }

    func hasAlreadyFinished(_ id: UUID) -> Bool { finishedPromptIDs.contains(id.uuidString) }

    func updatePrompt(_ prompt: QueuedPrompt) {
        var prompt = prompt
        if prompt.status == .processing || prompt.status == .assigned { prompt.lastActivityAt = Date() }
        noteFinishedIfTerminal(prompt)
        // Writes only this prompt's own file. No read-modify-write of a shared
        // document, so a status update from the executor can no longer stomp a
        // cancel the dispatcher wrote a moment earlier.
        savePrompt(prompt)
    }

    /// Cancel everything still live for a conversation, reading the queue from
    /// DISK rather than the in-memory snapshot.
    ///
    /// Every Stop button filtered `queueItems`, which on the SENDING device is
    /// whatever the last signal merge happened to leave there — frequently
    /// stale, and empty after a relaunch. The button then cancelled nothing and
    /// felt dead while the batch kept running on the other machine. Reading the
    /// files makes Stop mean stop.
    ///
    /// Batch mates are included: cancelling one item of a template run while
    /// its siblings keep going is never what the button means.
    /// When the user last stopped each conversation.
    ///
    /// Cancelling only the prompts currently VISIBLE is not enough: reads of
    /// the queue directory return different subsets from one tick to the next,
    /// because a file iCloud has not materialised yet is skipped. A device
    /// holding a backlog therefore surfaces stale active prompts one at a time
    /// — cancel one, the next read reveals another, and the banner returns no
    /// matter how many times Stop is pressed. Recording the moment of the stop
    /// makes it apply to everything queued before it, including prompts this
    /// device cannot see yet.
    static let stoppedConversationsKey = "DispatchQueue_StoppedAt"

    private var stoppedAt: [UUID: Date] {
        get {
            guard let raw = UserDefaults.standard.dictionary(forKey: Self.stoppedConversationsKey) as? [String: Double] else { return [:] }
            return raw.reduce(into: [:]) { result, pair in
                if let id = UUID(uuidString: pair.key) {
                    result[id] = Date(timeIntervalSince1970: pair.value)
                }
            }
        }
        set {
            let raw = newValue.reduce(into: [String: Double]()) { result, pair in
                result[pair.key.uuidString] = pair.value.timeIntervalSince1970
            }
            UserDefaults.standard.set(raw, forKey: Self.stoppedConversationsKey)
        }
    }

    /// Batches the user has stopped.
    ///
    /// The timestamp rule alone was not enough. Starting a new run in the same
    /// conversation used to clear the conversation's stop marker, which
    /// un-suppressed every prompt the stop had not managed to cancel on disk —
    /// so the stopped batch simply carried on and the new batch's permutations
    /// were appended behind it, with the banner's total counting both. A batch
    /// id is exact and permanent: once stopped, a batch is never eligible
    /// again, no matter what is queued afterwards.
    static let stoppedBatchesKey = "DispatchQueue_StoppedBatches"

    /// Bounded so a long-lived install cannot accumulate these without limit;
    /// oldest entries fall off the front.
    private static let stoppedBatchesLimit = 500

    private var stoppedBatches: [UUID] {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: Self.stoppedBatchesKey) ?? []
            return raw.compactMap(UUID.init(uuidString:))
        }
        set {
            let trimmed = newValue.suffix(Self.stoppedBatchesLimit)
            UserDefaults.standard.set(trimmed.map(\.uuidString), forKey: Self.stoppedBatchesKey)
        }
    }

    private func noteStoppedBatches(_ batchIDs: Set<UUID>) {
        guard !batchIDs.isEmpty else { return }
        var known = stoppedBatches
        let existing = Set(known)
        known.append(contentsOf: batchIDs.filter { !existing.contains($0) })
        stoppedBatches = known
    }

    /// True when this prompt belongs to work the user has stopped, and so
    /// should be treated as cancelled on sight.
    func isSuppressedByStop(_ prompt: QueuedPrompt) -> Bool {
        if let batchID = prompt.batchID, stoppedBatches.contains(batchID) { return true }
        guard let conversationID = prompt.conversationID,
              let stopped = stoppedAt[conversationID] else { return false }
        return prompt.createdAt <= stopped
    }

    /// Let a NEWLY queued prompt through a conversation's stop marker without
    /// reopening the door for everything the stop covered.
    ///
    /// The marker used to be deleted outright when new work was queued, which
    /// resurrected every prompt the stop had not reached on disk. The marker
    /// stays; it is only lowered, and only if this prompt would otherwise fall
    /// under it — which takes clock skew between two devices to happen at all,
    /// since a prompt queued now is normally created after the stop.
    private func admitThroughStopMarker(_ prompt: QueuedPrompt) {
        guard let conversationID = prompt.conversationID,
              let stopped = stoppedAt[conversationID] else { return }
        // The queue file stores `createdAt` as ISO-8601, which drops the
        // fraction. Judge the prompt by the value the executor will read back:
        // a prompt created 300 ms after the stop reads back as the start of
        // that second, which is <= the stop, and was cancelled unrun.
        let stored = Date(timeIntervalSince1970: prompt.createdAt.timeIntervalSince1970.rounded(.down))
        guard stored <= stopped else { return }
        var map = stoppedAt
        map[conversationID] = stored.addingTimeInterval(-1)
        stoppedAt = map
        DispatchDiagnosticLog.log("stop marker lowered for conv=\(conversationID.uuidString.prefix(8)) to admit a prompt created before it (clock skew)")
    }

    @discardableResult
    func cancelActivePrompts(conversationID: UUID) -> Int {
        // Record the stop FIRST, so prompts that surface later are covered.
        var map = stoppedAt
        map[conversationID] = Date()
        stoppedAt = map

        let live = loadQueue().filter { prompt in
            prompt.status == .queued || prompt.status == .assigned || prompt.status == .processing
        }
        let mine = live.filter { $0.conversationID == conversationID }
        guard !mine.isEmpty else {
            DispatchDiagnosticLog.log("stop: nothing live for conversation \(conversationID.uuidString.prefix(8))")
            return 0
        }
        let batchIDs = Set(mine.compactMap(\.batchID))
        noteStoppedBatches(batchIDs)
        let targets = live.filter { prompt in
            prompt.conversationID == conversationID
                || (prompt.batchID.map { batchIDs.contains($0) } ?? false)
        }
        DispatchDiagnosticLog.log("stop: cancelling \(targets.count) prompt(s) in \(batchIDs.count) batch(es) for conversation \(conversationID.uuidString.prefix(8))")
        cancelPrompts(targets.map(\.id))
        return targets.count
    }

    /// Write the cancel for anything the user stopped that is still live on
    /// disk.
    ///
    /// Stop can only cancel the prompts it can SEE, and a read of the queue
    /// directory returns whatever iCloud has materialised at that moment. The
    /// rest stay `queued`, and suppression is local state — the device actually
    /// executing knows nothing about it and keeps running them, which is how a
    /// stopped batch carried on and a new run appeared to append behind it.
    ///
    /// Running this on every queue read converges: each pass cancels whatever
    /// has surfaced since the last one, and a cancelled file is something the
    /// executing device does understand.
    ///
    /// Operates on the queue the caller already loaded — no extra iCloud read
    /// on the main actor.
    private func enforceStops(on queue: [QueuedPrompt]) {
        let stragglers = queue.filter { prompt in
            guard prompt.status == .queued
                    || prompt.status == .assigned
                    || prompt.status == .processing else { return false }
            // Written ONCE per prompt. Cancelling is idempotent in effect but
            // not in cost: each one is an AES pass plus a synchronous iCloud
            // write, on the main actor. Without this the same set was rewritten
            // on every 3-second tick — the in-memory queue still said `queued`,
            // so the work never looked done — and on a private conversation,
            // where every write also encrypts, that was enough to lock the
            // whole app up.
            guard !enforcedStops.contains(prompt.id) else { return false }
            return isSuppressedByStop(prompt)
        }
        guard !stragglers.isEmpty else { return }
        DispatchDiagnosticLog.log("stop: cancelling \(stragglers.count) prompt(s) that surfaced after the stop")
        var changed: [QueuedPrompt] = []
        for prompt in stragglers {
            var cancelled = prompt
            cancelled.cancelRequested = true
            cancelled.status = .cancelled
            cancelled.completedAt = Date()
            writePrompt(cancelled, signal: false)
            enforcedStops.insert(prompt.id)
            changed.append(cancelled)
            // Reflect it in memory too, or the next read still shows `queued`
            // and this decides there is work to do all over again.
            if let index = queueItems.firstIndex(where: { $0.id == cancelled.id }) {
                queueItems[index] = cancelled
            }
        }
        publish(changed)
    }

    /// Pause or resume everything live for a conversation, reading from disk.
    /// Same reasoning as `cancelActivePrompts` — the banner's in-memory
    /// snapshot is not a reliable basis for acting on a user's decision.
    @discardableResult
    func togglePauseActivePrompts(conversationID: UUID, pause: Bool) -> Int {
        let live = loadQueue().filter { prompt in
            prompt.status == .queued || prompt.status == .assigned || prompt.status == .processing
        }
        let mine = live.filter { $0.conversationID == conversationID }
        guard !mine.isEmpty else { return 0 }
        let batchIDs = Set(mine.compactMap(\.batchID))
        let targets = live.filter { prompt in
            prompt.conversationID == conversationID
                || (prompt.batchID.map { batchIDs.contains($0) } ?? false)
        }
        DispatchDiagnosticLog.log("\(pause ? "pause" : "resume"): \(targets.count) prompt(s) for conversation \(conversationID.uuidString.prefix(8))")
        togglePause(targets.map(\.id), pause: pause)
        return targets.count
    }

    func cancelPrompt(_ promptID: UUID) {
        cancelPrompts([promptID])
    }

    func togglePause(_ promptID: UUID, pause: Bool) {
        togglePause([promptID], pause: pause)
    }

    /// Pauses or resumes several prompts, writing each prompt's own file and
    /// pushing one combined signal.
    func togglePause(_ promptIDs: [UUID], pause: Bool) {
        mutate(promptIDs) { $0.pauseRequested = pause; $0.pauseChangedAt = Date() }
    }

    /// Cancels several prompts.
    func cancelPrompts(_ promptIDs: [UUID]) {
        mutate(promptIDs) {
            $0.cancelRequested = true
            $0.status = .cancelled
            $0.completedAt = Date()
        }
    }

    /// Apply an edit to a set of prompts: one file write each, one push total.
    private func mutate(_ promptIDs: [UUID], _ edit: (inout QueuedPrompt) -> Void) {
        guard !promptIDs.isEmpty else { return }
        let ids = Set(promptIDs)
        var queue = loadQueue()
        var changed: [QueuedPrompt] = []
        for index in queue.indices where ids.contains(queue[index].id) {
            let before = queue[index]
            edit(&queue[index])
            if queue[index] != before {
                writePrompt(queue[index], signal: false)
                changed.append(queue[index])
            }
        }
        guard !changed.isEmpty else { return }
        queueItems = queue
        publish(changed)
    }

    /// Drop finished prompts that have been queued again, so they aren't offered
    /// twice. Deletes only the files named, and only if they really are finished;
    /// see `pruneTerminalPrompts` for why this never goes through `saveQueue`.
    func forgetFinishedPrompts(_ promptIDs: [UUID]) {
        guard !promptIDs.isEmpty else { return }
        let ids = Set(promptIDs)
        for prompt in queueItems where ids.contains(prompt.id) {
            guard prompt.status == .failed || prompt.status == .cancelled,
                  let url = promptURL(for: prompt.id) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        queueItems.removeAll { ids.contains($0.id) && ($0.status == .failed || $0.status == .cancelled) }
    }

    /// Get prompts for a specific conversation
    func getPrompts(for conversationID: UUID) -> [QueuedPrompt] {
        loadQueue().filter { $0.conversationID == conversationID }
    }

    /// Get pending prompts count for a conversation
    func pendingCount(for conversationID: UUID) -> Int {
        getPrompts(for: conversationID).filter {
            $0.status == .queued || $0.status == .assigned || $0.status == .processing
        }.count
    }

    /// How long a finished prompt stays in the shared queue directory. Long
    /// enough for the sending device to notice the result, short enough that
    /// the directory stays small — see `pruneTerminalPrompts`.
    static let terminalPromptRetention: TimeInterval = 3600

    /// How long a CANCELLED prompt stays. Much shorter than a completed one:
    /// a completed prompt is holding a result the sender still has to collect,
    /// whereas a cancel carries nothing and only needs to survive long enough
    /// for the executing device to read it and stop. Leaving them for the full
    /// hour meant a stopped run's files sat in the directory that every poll
    /// enumerates, for no purpose.
    static let cancelledPromptRetention: TimeInterval = 300

    /// How long a prompt may sit unfinished before it is treated as abandoned.
    static let abandonedPromptRetention: TimeInterval = 24 * 3600

    /// How long a prompt may sit IN FLIGHT before it is treated as dead.
    ///
    /// A prompt left in `processing` never completes — the run that owned it
    /// was interrupted — and it keeps its whole batch counted as active
    /// forever, which inflates the remote queue total and gives the banner a
    /// dead batch to report on. Generous next to a Draw Things generation,
    /// which is a minute or two.
    static let inFlightPromptTimeout: TimeInterval = 10 * 60

    /// True when a prompt claims to be running but has clearly been abandoned.
    static func isStaleInFlight(_ prompt: QueuedPrompt, now: Date = Date()) -> Bool {
        guard prompt.status == .processing || prompt.status == .assigned else { return false }
        // Round 12: measured from the last write by the executing device, not only from the claim (a long batch kept flapping failed/processing,
        // and the sender then dropped the real result as already handled). A paused prompt waits on purpose and is never reaped.
        if prompt.pauseRequested { return false }
        // Round 14: a date from a peer's file counts only when it is not in the future (a future-dated `lastActivityAt` made a prompt immortal).
        // Round 16: such a date is UNKNOWN, not "long ago" (round 14 mapped it to distantPast, so a claimer with a fast clock, or a peer writing a
        // future date, got a running prompt reaped at once and its real result dropped). Unknown falls back to the time THIS device first saw the
        // prompt in flight: the full timeout from first sight, never immortal and never instant.
        func credible(_ d: Date?) -> Date? {
            guard let d, d <= now.addingTimeInterval(5 * 60) else { return nil }
            return min(d, now)
        }
        let known = [credible(prompt.startedAt ?? prompt.createdAt), credible(prompt.lastActivityAt)].compactMap { $0 }
        let started = known.max() ?? firstSeenInFlight(prompt.id, now: now)
        return now.timeIntervalSince(started) > inFlightPromptTimeout
    }

    private static let firstSeenLock = NSLock()
    nonisolated(unsafe) private static var firstSeen: [UUID: Date] = [:]
    /// When this device first judged `id` in flight with no usable date (bounded table).
    private static func firstSeenInFlight(_ id: UUID, now: Date) -> Date {
        firstSeenLock.lock(); defer { firstSeenLock.unlock() }
        return recordFirstSeen(&firstSeen, id: id, now: now, timeout: inFlightPromptTimeout, capacity: 512)
    }

    /// The first-seen time of `id`, recording it. Round 17: a full table used to return `now` WITHOUT recording the id (512 future-dated prompts from
    /// a hostile peer made every later one "first seen now" on every call, so it was never judged stale). Entries past twice the timeout go first;
    /// if the table is still full the NEWEST entry is dropped so the new id always gets a recorded time (round 18: it was the OLDEST, so 512 forged
    /// ids evicted the legitimately oldest prompt, the one nearest its stale threshold, and reset its clock on every call). The entries closest to being
    /// reaped keep their clocks; a flood can only churn the newest slots. Residual: a hostile peer that keeps flooding fresh ids can still keep a
    /// brand-new date-less prompt from ever aging, but cannot reset an older one (it needs a device on the user's own iCloud account).
    nonisolated static func recordFirstSeen(_ table: inout [UUID: Date], id: UUID, now: Date, timeout: TimeInterval, capacity: Int) -> Date {
        if let d = table[id] { return min(d, now) }
        if table.count >= capacity { table = table.filter { now.timeIntervalSince($0.value) < 2 * timeout } }
        while table.count >= capacity, let newest = table.max(by: { $0.value < $1.value })?.key { table.removeValue(forKey: newest) }
        table[id] = now
        return now
    }

    /// How often the device executing a prompt re-saves its file while the turn runs (round 14). The reaper measures from the last write, and one
    /// agent turn (a build, a long web task, a video generation) can outlast `inFlightPromptTimeout`: without a heartbeat the sender's launch
    /// prune failed a prompt that was still running and dropped its real result.
    nonisolated static let heartbeatInterval: TimeInterval = 60

    /// Re-save a still-running prompt so its `lastActivityAt` advances. Reads the file first so a cancel written meanwhile is not stomped.
    private func writeHeartbeat(for id: UUID) {
        guard let fresh = freshestCopy(of: id), fresh.status == .processing || fresh.status == .assigned,
              !fresh.cancelRequested, !fresh.pauseRequested else { return }
        updatePrompt(fresh)
    }

    /// Drop finished prompts from the shared directory.
    ///
    /// Reads OFF the main actor: the enumeration goes through FileProvider and
    /// is exactly what wedged the queue when the directory grew large, so the
    /// thing that fixes the backlog must not itself run on the actor that
    /// drives the UI and the work timer.
    func pruneTerminalPrompts() async {
        guard let queue = await loadQueueOffMain() else {
            DispatchDiagnosticLog.log("prune: queue unreadable, skipped")
            return
        }
        let now = Date()
        let terminalCutoff = now.addingTimeInterval(-Self.terminalPromptRetention)
        let cancelledCutoff = now.addingTimeInterval(-Self.cancelledPromptRetention)
        // Abandoned work: a prompt still `queued` a day later is never going to
        // run — the batch it belonged to is long gone. Left alone it keeps a
        // stale banner alive on the sending device and inflates the directory
        // that every poll has to enumerate.
        let abandonedCutoff = now.addingTimeInterval(-Self.abandonedPromptRetention)
        // Resolve prompts stuck in flight before deciding what to keep, so a
        // dead run stops counting as active work.
        var reapedInFlight = 0
        for prompt in queue where Self.isStaleInFlight(prompt, now: now) && !isRunningHere(prompt) {
            var dead = prompt
            dead.status = .failed
            dead.completedAt = now
            dead.error = "The device running this stopped before finishing it."
            updatePrompt(dead)
            reapedInFlight += 1
        }
        if reapedInFlight > 0 {
            DispatchDiagnosticLog.log("prune: failed \(reapedInFlight) prompt(s) abandoned mid-flight")
        }

        let kept = queue.filter { prompt in
            if Self.isStaleInFlight(prompt, now: now) && !isRunningHere(prompt) { return false }
            if prompt.status == .cancelled {
                return (prompt.completedAt ?? prompt.createdAt) >= cancelledCutoff
            }
            let isTerminal = prompt.status == .completed || prompt.status == .failed
            if isTerminal {
                return (prompt.completedAt ?? prompt.createdAt) >= terminalCutoff
            }
            return prompt.createdAt >= abandonedCutoff
        }
        guard kept.count != queue.count else {
            DispatchDiagnosticLog.log("prune: \(queue.count) prompts, none removable")
            return
        }

        // Delete ONLY the files this pass decided are finished and old.
        //
        // This used to call `saveQueue(kept)`, but saveQueue deletes any id it
        // was holding that is absent from the array it is handed — it assumes
        // the caller passes the COMPLETE queue. Prune passes a filtered
        // snapshot, so anything missing from that snapshot got destroyed,
        // including live queued work. Observed in the field: a 24-item batch
        // dropped to 1 while its first item was still running, and the user's
        // remaining 23 prompts were deleted outright.
        let keptIDs = Set(kept.map(\.id))
        let removable = queue.filter { !keptIDs.contains($0.id) }
        var removed = 0
        for prompt in removable {
            let isTerminal = prompt.status == .completed
                || prompt.status == .cancelled
                || prompt.status == .failed
            let isAbandoned = !isTerminal && prompt.createdAt < abandonedCutoff
            guard isTerminal || isAbandoned else { continue }
            if let url = promptURL(for: prompt.id) {
                try? FileManager.default.removeItem(at: url)
                removed += 1
            }
        }
        queueItems = kept
        DispatchDiagnosticLog.log("prune: \(removed) finished removed, \(kept.count) remain")
    }

    /// Clean up completed/cancelled prompts older than 1 hour
    func cleanup() {
        var queue = loadQueue()
        let cutoff = Date().addingTimeInterval(-3600)
        queue.removeAll { prompt in
            (prompt.status == .completed || prompt.status == .cancelled || prompt.status == .failed) &&
            (prompt.completedAt ?? prompt.createdAt) < cutoff
        }
        saveQueue(queue)
    }

    // MARK: - Device Authorization

    /// Verify that a prompt's source device is a known registered device in the AriHelpers registry.
    /// This prevents unauthorized devices (e.g. an attacker with iCloud container access) from injecting commands.
    private func isAuthorizedDevice(_ deviceID: String?) -> Bool {
        guard let deviceID = deviceID, !deviceID.isEmpty else {
            print("⚠️ [Queue] Rejected prompt with no sourceDeviceID")
            return false
        }
        // Validate deviceID format to prevent path traversal (must be alphanumeric/hyphens only)
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard deviceID.unicodeScalars.allSatisfy({ allowedCharacters.contains($0) }) else {
            print("⚠️ [Queue] Rejected prompt with invalid deviceID format")
            return false
        }
        // Always trust prompts from this device
        if deviceID == DeviceIdentification.deviceID {
            return true
        }

        // The in-memory registry counts as proof of registration.
        //
        // This check used to be a bare `fileExists` on the heartbeat file and
        // nothing else — no download nudge, no reference to the registry. A
        // device discovered instantly over the CloudKit heartbeat fast path
        // therefore showed up in the picker and then had its prompts REJECTED as
        // "unregistered", because its heartbeat file hadn't materialised on this
        // device yet. Two paths that disagreed about who exists is precisely the
        // kind of thing that makes dispatch look random.
        if AriHelpersRegistry.shared.registeredDevices.contains(where: { $0.id == deviceID }) {
            AriHelpersRegistry.rememberDevice(deviceID)
            return true
        }

        // A device that has EVER registered under this iCloud account stays
        // trusted. Heartbeat files are reaped after an hour offline, and a
        // phone that dispatched a batch and then went to sleep would otherwise
        // have all of its already-queued work rejected as "unregistered" —
        // which is the ordinary way dispatch gets used, not an attack.
        if AriHelpersRegistry.knownDeviceIDs.contains(deviceID) {
            return true
        }

        // Check if the device has a heartbeat file in the AriHelpers registry directory
        // (only devices running the app under this iCloud account create heartbeat files)
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
            return false
        }
        let heartbeatFile = containerURL
            .appendingPathComponent("AriHelpers")
            .appendingPathComponent("AriHelper_\(deviceID).json")
        // Nudge the download — on iOS a file that has never been materialised
        // reports as absent, which is indistinguishable here from "no such device".
        ensureDownloaded(heartbeatFile)
        let exists = FileManager.default.fileExists(atPath: heartbeatFile.path)
        if exists { AriHelpersRegistry.rememberDevice(deviceID) }
        if !exists {
            print("⚠️ [Queue] Rejected prompt from unregistered device: \(deviceID)")
        }
        return exists
    }

    /// Stricter authorization for code session control commands — device must be online (heartbeat < 5 min)
    private func isAuthorizedForControl(_ deviceID: String?) -> Bool {
        guard isAuthorizedDevice(deviceID) else { return false }
        guard let deviceID = deviceID else { return false }
        // A control command is never "from this Mac": nothing on this Mac sends control through the queue, and this Mac's
        // id is public (the Bonjour service name, the heartbeat file name, the source of every prompt), so accepting it
        // let anyone who can write the container drive the session as the Mac itself (round 8).
        if deviceID == DeviceIdentification.deviceID {
            print("⚠️ [Queue] Rejected control command claiming to come from this Mac")
            return false
        }
        // Verify the device is actively online (not a stale heartbeat from a stolen/compromised device)
        let registeredDevices = AriHelpersRegistry.shared.registeredDevices
        guard let device = registeredDevices.first(where: { $0.id == deviceID }) else {
            print("⚠️ [Queue] Rejected control command from offline device: \(deviceID)")
            return false
        }
        guard device.isOnline else {
            print("⚠️ [Queue] Rejected control command from stale device: \(deviceID) (last heartbeat: \(device.lastHeartbeat))")
            return false
        }
        return true
    }

    // MARK: - Processing

    // MARK: - CloudKit Signal Fast Path

    /// Handle a queue signal with optional embedded payload.
    /// Fast path: decode queue directly from CloudKit payload (no iCloud Drive read).
    /// Fallback: read from iCloud Drive file via checkForWork().
    func handleSignalWithPayload(_ payloadData: Data?) async {
        if let data = payloadData,
           let raw = try? decoder.decode([QueuedPrompt].self, from: data) {
            // Fast path: merge the pushed prompts into what we already hold.
            //
            // This used to REPLACE queueItems with the payload, which was only
            // correct while the payload was the entire queue. Now that a push
            // carries just the prompts that changed, replacing would wipe every
            // prompt not mentioned in this particular signal.
            let incoming = Self.deduplicated(raw.map { decryptIfNeeded($0) })
            var merged = queueItems
            for prompt in incoming {
                if let index = merged.firstIndex(where: { $0.id == prompt.id }) {
                    // A peer's payload is a SNAPSHOT, not authority. Letting it
                    // overwrite unconditionally undid decisions already made
                    // here: hit Stop, the banner clears, then the other
                    // device's older copy arrives still saying queued and the
                    // whole batch comes back a few seconds later.
                    let local = merged[index]
                    let localIsTerminal = local.status == .completed
                        || local.status == .cancelled
                        || local.status == .failed
                    let incomingIsTerminal = prompt.status == .completed
                        || prompt.status == .cancelled
                        || prompt.status == .failed

                    // Never resurrect something already finished here.
                    if localIsTerminal && !incomingIsTerminal { continue }
                    // A cancel is an instruction; a snapshot taken before it
                    // must not erase it.
                    if local.cancelRequested && !prompt.cancelRequested { continue }
                    // A pause is a TOGGLE, not an instruction: the newer edit wins in either
                    // direction. Dropping any snapshot that said "not paused" while we said
                    // "paused" meant a resume from the other device could never land here.
                    var incoming = prompt
                    let pause = QueuedPrompt.newerPause(local, incoming)
                    incoming.pauseRequested = pause.requested
                    incoming.pauseChangedAt = pause.changedAt

                    merged[index] = incoming
                } else {
                    // Don't re-add something already finished here. Checked
                    // against memory, not disk: a `freshestCopy` per incoming
                    // prompt is a synchronous iCloud read per item on the main
                    // actor, which is exactly the main-thread stall that trips
                    // the scene-update watchdog.
                    if let known = queueItems.first(where: { $0.id == prompt.id }),
                       known.status == .cancelled || known.status == .completed || known.status == .failed {
                        continue
                    }
                    merged.append(prompt)
                }
            }
            if merged != queueItems {
                queueItems = merged
                print("📡 [Queue] Fast path: merged \(incoming.count) pushed item(s), \(merged.count) total")
            }
            await processWorkFromQueue(merged)
            return
        }
        // Fallback: read from iCloud Drive files
        await checkForWork()
    }

    /// Process work items from a given queue (shared by fast path and normal path)
    private func processWorkFromQueue(_ queue: [QueuedPrompt]) async {
        let currentDeviceID = DeviceIdentification.deviceID

        enforceStops(on: queue)

        // Check for prompts THIS device sent that completed on a remote device
        var hasActiveRemoteProcessing = false
        for prompt in queue {
            if prompt.sourceDeviceID == currentDeviceID,
               prompt.assignedDeviceID != nil,
               prompt.assignedDeviceID != currentDeviceID {
                if prompt.status == .completed || prompt.status == .failed {
                    // Dedup by ID and by content key (IDs can change across decodes)
                    // Batch identity is part of the key. Without it a repeat
                    // run — N prompts with deliberately IDENTICAL text —
                    // collapsed to a single key, so only the first result was
                    // ever handed to the UI and the other N-1 were silently
                    // swallowed as duplicates.
                    let batchKey = "\(prompt.batchID?.uuidString ?? "-")#\(prompt.batchIndex ?? -1)"
                    // Round 12: includes the prompt id and completion time. The id-less key made a second identical prompt ("continue", or a retry that
                    // fails again) in the same conversation look already handled, so its completion never reached the UI.
                    let dedupKey = "\(prompt.id.uuidString)-\(prompt.conversationID?.uuidString ?? "")-\(batchKey)-\(prompt.prompt.prefix(80))-\(prompt.status.rawValue)-\(prompt.completedAt?.timeIntervalSince1970 ?? 0)"
                    if !handledCompletions.contains(prompt.id) && !handledCompletionKeys.contains(dedupKey) {
                        handledCompletions.insert(prompt.id)
                        handledCompletionKeys.insert(dedupKey)
                        print("📥 Remote prompt completed: \(prompt.prompt.prefix(50))... status=\(prompt.status.rawValue)")
                        onRemotePromptCompleted?(prompt)
                    }
                } else if prompt.status == .processing || prompt.status == .assigned {
                    hasActiveRemoteProcessing = true
                }
            }
        }

        if hasActiveRemoteProcessing {
            onRemotePromptProcessing?()
        }

        guard inFlightPrompts.count < Self.maxConcurrentBatches else {
            DispatchDiagnosticLog.log("busy: \(inFlightPrompts.count) batch(es) in flight — \(queue.filter { $0.status == .queued }.count) queued waiting")
            return
        }
        // Priority gate: in userIdle/machineIdle modes dispatched work WAITS for
        // the person at this machine. Completion bookkeeping above always runs —
        // only NEW work is held here (batch loops yield at iteration boundaries).
        guard DispatchGate.shared.allowsDispatchWork() else {
            DispatchGate.shared.logHeldIfNeeded(
                queued: queue.filter { $0.status == .queued }.count)
            return
        }
        DispatchGate.shared.clearHoldLog()
        await pickAndProcessNext(from: queue, currentDeviceID: currentDeviceID)
    }


    /// True while a poll is still in flight; the next tick skips.
    private var checkForWorkInFlight = false

    func checkForWork() async {
        // Single-flight. A tick that is still waiting on a stalled FileProvider
        // read must not let the next 3-second tick pile another blocking read
        // on top of it — that pile-up is what reached 64 blocked threads and
        // got the app killed by the scene-update watchdog (build 652).
        // Backgrounded on iOS, this poll does nothing: the OS is about to
        // suspend the timers anyway, and a blocking iCloud read started in
        // that window is what the watchdog kills the app for. Foregrounding
        // catches up immediately — see PollingPolicy.
        guard PollingPolicy.allowsPolling else { return }
        guard !checkForWorkInFlight else { return }
        checkForWorkInFlight = true
        defer { checkForWorkInFlight = false }
        // Use loadQueueSafe to avoid clearing state on iCloud sync failures.
        // The file reads happen OFF the main actor — see readQueueFiles — because
        // this runs on a 3-second timer and a single un-materialized iCloud file
        // is enough to park the main thread past the 10s scene-update watchdog.
        guard let queue = await loadQueueOffMain() else {
            DispatchDiagnosticLog.log("checkForWork: queue read returned nil (iCloud unreadable) — keeping last known")
            return
        }
        // Only update @Published if values actually changed to avoid unnecessary SwiftUI re-renders
        // (which would dismiss any open Menu/popover)
        // Only publish when the queue MEANINGFULLY changed. A peer's payload
        // merge can differ from disk on every tick, and reassigning this
        // @Published array re-renders the chat UI — which dismisses an open
        // model Menu, the "blinking picker" symptom.
        if !Self.queuesMatch(queue, queueItems) {
            queueItems = queue
        }

        // Log only when the shape changes, so a 3-second timer can't spam the
        // file — but a stalled queue still leaves a record of what it saw.
        let mineQueued = queue.filter {
            $0.status == .queued && ($0.targetDeviceID == nil || $0.targetDeviceID == DeviceIdentification.deviceID)
        }.count
        let signature = "\(queue.count)/\(mineQueued)"
        if signature != lastLoggedQueueSignature {
            lastLoggedQueueSignature = signature
            DispatchDiagnosticLog.log("checkForWork: loaded \(queue.count) prompts, \(mineQueued) queued for this device")
        }

        await processWorkFromQueue(queue)
    }

    /// Conversations this device has run prompts for, most recent LAST. A
    /// conversation that has not run yet sorts ahead of every one that has, so
    /// a newly arrived queue gets a turn immediately rather than waiting for an
    /// in-flight batch to drain.
    private var servedConversationOrder: [UUID] = []

    private func lastServedConversationOrder(_ conversationID: UUID?) -> Int {
        guard let conversationID else { return -1 }
        guard let index = servedConversationOrder.firstIndex(of: conversationID) else { return -1 }
        return index
    }

    private func noteServed(_ conversationID: UUID?) {
        guard let conversationID else { return }
        servedConversationOrder.removeAll { $0 == conversationID }
        servedConversationOrder.append(conversationID)
        // Bounded: this only exists to order the conversations currently
        // contending, not to keep history.
        if servedConversationOrder.count > 32 {
            servedConversationOrder.removeFirst(servedConversationOrder.count - 32)
        }
    }

    /// Last-writer-wins collapse of duplicate prompt ids, preserving order.
    /// One prompt is one file, so two entries sharing an id is always a merge
    /// slip rather than real state.
    nonisolated static func deduplicated(_ prompts: [QueuedPrompt]) -> [QueuedPrompt] {
        var indexByID: [UUID: Int] = [:]
        var result: [QueuedPrompt] = []
        result.reserveCapacity(prompts.count)
        for prompt in prompts {
            if let existing = indexByID[prompt.id] {
                result[existing] = prompt
            } else {
                indexByID[prompt.id] = result.count
                result.append(prompt)
            }
        }
        return result
    }

    /// Compare on the fields the UI actually reflects. Full `Equatable` churns
    /// on timestamps and progress jitter that no view renders.
    nonisolated static func queuesMatch(_ a: [QueuedPrompt], _ b: [QueuedPrompt]) -> Bool {
        guard a.count == b.count else { return false }
        for (lhs, rhs) in zip(a, b) {
            if lhs.id != rhs.id
                || lhs.status != rhs.status
                || lhs.cancelRequested != rhs.cancelRequested
                || lhs.pauseRequested != rhs.pauseRequested {
                return false
            }
        }
        return true
    }

    /// How many stale candidates one tick will reconcile before giving up.
    ///
    /// Each rejection costs a `freshestCopy`, which is a synchronous iCloud
    /// read; doing that for a whole backlog on the main actor is how this app
    /// gets killed by the scene-update watchdog. A handful per tick is enough
    /// to walk past a stale entry within a second or two.
    private static let maxStaleSkipsPerTick = 6

    /// Prompts this launch has already written a cancel for, so a stop is
    /// enforced once rather than on every queue read. See `enforceStops`.
    private var enforcedStops: Set<UUID> = []

    /// Find and process the next eligible prompt from a queue
    private func pickAndProcessNext(from queue: [QueuedPrompt], currentDeviceID: String) async {
        // Find next prompt for this device to execute
        // Respect pause/cancel signals and batch ordering (lower batchIndex first)
        let candidates = queue
            .filter({ qp in
                qp.status == .queued &&
                !qp.cancelRequested &&
                !qp.pauseRequested &&
                (qp.targetDeviceID == nil || qp.targetDeviceID == currentDeviceID)
            })
            .filter({ qp in
                // Never claim something already running here, and never a
                // second batch for a conversation that is already going — one
                // conversation must not get two shares of the rotation.
                if self.inFlightPrompts[qp.id] != nil { return false }
                // Already cancelled by a stop this launch. A peer that still
                // thinks it is queued will keep pushing it; without this it is
                // re-claimed and re-skipped forever, burning a stale-skip every
                // tick ahead of real work.
                if self.enforcedStops.contains(qp.id) { return false }
                if let conversationID = qp.conversationID,
                   self.processingConversations.contains(conversationID) { return false }
                return true
            })
            .filter({ qp in
                // Skip prompts whose batch has been cancelled/paused
                guard let batchID = qp.batchID else { return true }
                let batchMates = queue.filter { $0.batchID == batchID }
                return !batchMates.contains { $0.cancelRequested || $0.status == .cancelled || $0.pauseRequested }
            })
            // Round-robin across conversations, THEN by batch order within one.
            //
            // Sorting globally by batchIndex drained one conversation's batch
            // completely before touching another's, so two dispatch queues
            // aimed at the same Draw Things endpoint ran three prompts each in
            // turn instead of alternating. LocalRunScheduler already rotates
            // fairly, but it never saw the contention: this device runs one
            // prompt at a time, so by the time a conversation asked for the
            // provider slot the other had not submitted yet — `waiters=0` on
            // every single request. The queue that decides what runs next is
            // where the fairness has to be.
            .sorted(by: { a, b in
                let aRecent = lastServedConversationOrder(a.conversationID)
                let bRecent = lastServedConversationOrder(b.conversationID)
                if aRecent != bRecent { return aRecent < bRecent }
                return (a.batchIndex ?? 0) < (b.batchIndex ?? 0)
            })
            // A peer's signal payload is that device's snapshot and can still
            // say `queued` for something already finished here. Taking only
            // `.first` meant one stale entry — always lowest batchIndex, so
            // always chosen — parked the picker permanently while real work
            // waited behind it. Reconcile against each candidate's own file.
            // Deliberately NO per-candidate disk read in the filter.
            // `freshestCopy` is a synchronous iCloud read, and doing one per
            // candidate on the main actor meant dozens of blocking FileProvider
            // round trips per tick on a large batch — the way this app gets
            // killed by the 10s scene-update watchdog. `processPrompt` makes
            // ONE authoritative disk check for the prompt it is about to run.

        guard !candidates.isEmpty else {
            let mine = queue.filter {
                $0.status == .queued && ($0.targetDeviceID == nil || $0.targetDeviceID == currentDeviceID)
            }
            if !mine.isEmpty {
                let cancelled = mine.filter { $0.cancelRequested }.count
                let paused = mine.filter { $0.pauseRequested }.count
                DispatchDiagnosticLog.log("pick: \(mine.count) queued for this device but none eligible (cancelRequested=\(cancelled), pauseRequested=\(paused), rest blocked by batch state)")
            }
            return
        }

        // Walk PAST a stale candidate instead of stopping at it.
        //
        // Taking only `.first` and returning when its disk copy disagreed meant
        // one stale entry parked the picker permanently: the in-memory copy
        // came from a peer's push and said `queued`, disk said `cancelled`, and
        // nothing corrected the in-memory copy — so the same prompt was chosen,
        // rejected, and chosen again several times a second while two full
        // batches sat untouched behind it. A prompt with no `batchIndex` sorts
        // ahead of every batch member, so the one that got stuck was the one
        // guaranteed to block everything.
        var skips = 0
        for candidate in candidates {
            if skips >= Self.maxStaleSkipsPerTick {
                DispatchDiagnosticLog.log("pick: reconciled \(skips) stale candidate(s) this tick, will continue next tick")
                return
            }
            // Already at the ceiling — the rest wait for a slot to free up.
            if inFlightPrompts.count >= Self.maxConcurrentBatches { return }
            // Don't claim a second prompt for a conversation we just claimed
            // one for in this same pass.
            if let conversationID = candidate.conversationID,
               processingConversations.contains(conversationID) { continue }

            DispatchDiagnosticLog.log("pick: claiming \(candidate.id) conv=\(candidate.conversationID?.uuidString.prefix(8) ?? "-") index=\(candidate.batchIndex ?? -1) encrypted=\(candidate.isEncrypted)")
            noteServed(candidate.conversationID)
            if await processPrompt(candidate) {
                // Keep going rather than returning: a second conversation's
                // batch should start now, not a tick later. `processPrompt`
                // runs the batch detached, so this only claims — it does not
                // wait for anything to finish.
                continue
            }
            skips += 1
        }
    }

    /// The in-flight execute call, held so a LOCAL prompt can preempt it
    /// (DispatchGate). Only `.single` runs are cancelled mid-stream — batch
    /// types yield at their next iteration boundary instead, so a template
    /// permutation's output is never half-discarded.
    /// The in-flight execute call per prompt id, so a local prompt can preempt
    /// a single without touching another conversation's batch.
    private var executionTasks: [UUID: Task<String?, Never>] = [:]
    private var preemptedForLocal: Set<UUID> = []

    /// A local prompt wants the machine (mode userIdle/machineIdle): cancel any
    /// in-flight dispatched SINGLE so it re-queues and the local prompt goes
    /// first. Batches finish their current iteration and then hold at the
    /// boundary via DispatchGate.waitWhileHeld().
    func preemptForLocalUser() {
        for (promptID, prompt) in inFlightPrompts {
            guard prompt.executionType == .single else {
                DispatchDiagnosticLog.log("preempt skipped: batch \(promptID.uuidString.prefix(8)) in flight — it yields at the next iteration boundary")
                continue
            }
            guard !preemptedForLocal.contains(promptID), let task = executionTasks[promptID] else { continue }
            preemptedForLocal.insert(promptID)
            DispatchDiagnosticLog.log("preempt: local prompt takes the slot — cancelling dispatched run \(promptID.uuidString.prefix(8))")
            task.cancel()
        }
    }

    /// Run the execute closure as a cancellable child task so preemption can
    /// reach a stream already in progress.
    private func runExecute(_ execute: @escaping (QueuedPrompt, UUID) async -> String?,
                            _ prompt: QueuedPrompt, _ conversationID: UUID) async -> String? {
        let task = Task { await execute(prompt, conversationID) }
        executionTasks[prompt.id] = task
        // Round 14: a heartbeat while the turn runs, so no other device reaps it as abandoned.
        let id = prompt.id
        let heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(DispatchQueueProcessor.heartbeatInterval * 1_000_000_000))
                if Task.isCancelled { break }
                self?.writeHeartbeat(for: id)
            }
        }
        let result = await task.value
        heartbeat.cancel()
        executionTasks.removeValue(forKey: prompt.id)
        return result
    }

    /// Book a prompt in as in-flight, and mirror the published flags.
    private func markInFlight(_ prompt: QueuedPrompt) {
        inFlightPrompts[prompt.id] = prompt
        if let conversationID = prompt.conversationID {
            processingConversations.insert(conversationID)
        }
        isProcessing = !inFlightPrompts.isEmpty
        currentPrompt = prompt
    }

    /// Release a prompt, and with it its conversation — unless that
    /// conversation has another prompt still running here.
    private func clearInFlight(_ prompt: QueuedPrompt) {
        inFlightPrompts.removeValue(forKey: prompt.id)
        executionTasks.removeValue(forKey: prompt.id)
        preemptedForLocal.remove(prompt.id)
        if let conversationID = prompt.conversationID,
           !inFlightPrompts.values.contains(where: { $0.conversationID == conversationID }) {
            processingConversations.remove(conversationID)
        }
        isProcessing = !inFlightPrompts.isEmpty
        if currentPrompt?.id == prompt.id {
            currentPrompt = inFlightPrompts.values.first
        }
    }

    /// Runs a prompt. Returns true when this device actually claimed it, false
    /// when it was skipped — the caller uses that to move on to the next
    /// candidate rather than waiting a whole tick.
    @discardableResult
    private func processPrompt(_ prompt: QueuedPrompt) async -> Bool {
        // Trust this prompt's OWN file over the copy we were handed.
        //
        // The queue reaching `pickAndProcessNext` can come from a peer's
        // CloudKit/LAN signal payload, which is that device's snapshot and can
        // still say `queued` for something this device already finished. The
        // batch check below reads DISK, so the two disagreed: pick claimed it,
        // the batch check bailed out without ever setting `isProcessing`, and
        // the next signal resurrected the same prompt — a claim loop that
        // spun once a second and never advanced to any other work.
        if isSuppressedByStop(prompt) {
            // Write the cancel ONCE, exactly as the `enforceStops` sweeper
            // does. Rewriting it on every pick is a spin, not a no-op: the
            // write wakes the directory watcher, the watcher runs
            // checkForWork, the pick lands on this same prompt again — and if
            // the cancel does not stick (a peer still holding it `queued`
            // re-pushes its own snapshot, which is what was observed), the
            // loop never ends. It ran about once a second on a build with a
            // stopped conversation still in the queue, and because a prompt
            // with no batchIndex sorts ahead of every batch member, the dead
            // entry was first in line every single tick.
            if !enforcedStops.contains(prompt.id) {
                enforcedStops.insert(prompt.id)
                var stopped = prompt
                stopped.cancelRequested = true
                stopped.status = .cancelled
                stopped.completedAt = Date()
                updatePrompt(stopped)
                DispatchDiagnosticLog.log("skip \(prompt.id): queued before the user stopped this conversation")
            }
            return false
        }

        guard promptFileExists(prompt.id) else {
            queueItems.removeAll { $0.id == prompt.id }
            DispatchDiagnosticLog.log("skip \(prompt.id): no longer in the queue directory — dropping it")
            return false
        }

        if let persisted = freshestCopy(of: prompt.id), persisted.status != .queued {
            // Correct the in-memory copy, or this same prompt is chosen again
            // on the very next tick. A push payload is a peer's snapshot and
            // nothing else reconciles it against disk — the bulk queue read
            // skips files iCloud has not materialised, so it cannot be relied
            // on to fix this either.
            if let index = queueItems.firstIndex(where: { $0.id == persisted.id }) {
                queueItems[index] = persisted
            }
            DispatchDiagnosticLog.log("skip \(prompt.id): stale payload said queued, disk says \(persisted.status.rawValue)")
            return false
        }

        // Still encrypted means `decryptIfNeeded` could not open it — this
        // device does not hold the key the sender used. Running it would feed
        // base64 ciphertext to the model; leaving it queued would stall the
        // whole queue silently. Fail it with a reason the user can act on.
        if prompt.isEncrypted {
            var failed = prompt
            failed.status = .failed
            failed.completedAt = Date()
            let fingerprint = PassphraseManager.shared.passphraseFingerprint()
            failed.error = "Couldn't decrypt this prompt. This device's private-conversation passphrase (\(fingerprint)) differs from the sending device's. Open Settings → Manage Passphrase on both and confirm the fingerprints match."
            updatePrompt(failed)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): cannot decrypt — this device's passphrase fingerprint is \(fingerprint); the sender used a different key")
            return true
        }

        // Round 20: the signature comes first. The source device id is a string anyone who can write the container can copy; only a device holding
        // the account's signing key can produce a valid signature for it. Unsigned, altered and forged prompts fail closed.
        // A signed prompt on a device that does not hold the account key yet (iCloud Keychain still syncing) is not a forgery: it waits.
        if prompt.signature != nil, DeviceSigning.store?.existingMaster() == nil {
            if !awaitingSigningKeyLogged.contains(prompt.id) {
                awaitingSigningKeyLogged.insert(prompt.id)
                DispatchDiagnosticLog.log("waiting \(prompt.id): this device has no signing key yet (iCloud Keychain has not synced); the prompt stays queued")
            }
            return false
        }
        guard prompt.hasValidSignature else {
            var rejected = prompt
            rejected.status = .failed
            rejected.error = "Rejected: the request's signature is missing or does not match (an older app version, a changed file, or a device without this account's iCloud Keychain key)."
            rejected.completedAt = Date()
            updatePrompt(rejected)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): signature missing or invalid (source \(prompt.sourceDeviceID ?? "nil"))")
            return true
        }

        // A prompt this device already saw finish is never run again, whatever its (unsigned) status field now says.
        if hasAlreadyFinished(prompt.id) {
            var refused = prompt
            refused.status = .failed
            refused.error = "Refused: this request already finished on this device and is not run a second time."
            refused.completedAt = Date()
            updatePrompt(refused)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): replay of a finished prompt refused")
            return true
        }

        // Verify the prompt comes from an authorized (registered) device
        guard isAuthorizedDevice(prompt.sourceDeviceID) else {
            var rejected = prompt
            rejected.status = .failed
            rejected.error = "Rejected: source device not authorized"
            rejected.completedAt = Date()
            updatePrompt(rejected)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): source device not authorized (\(prompt.sourceDeviceID ?? "nil"))")
            return true
        }

        // The sender may have cancelled while we were on the previous prompt.
        // A cancel arrives as a push, so `queueItems` already reflects it; this
        // just nudges the backing file for the rare push-missed case.
        refreshPromptFile(prompt.id)

        // Re-read to check if cancel/pause was requested
        let freshPrompt = freshestCopy(of: prompt.id)
        if freshPrompt?.cancelRequested == true || freshPrompt?.status == .cancelled {
            print("⏭️ Skipping cancelled prompt: \(prompt.prompt.prefix(50))...")
            if let fresh = freshPrompt, let index = queueItems.firstIndex(where: { $0.id == fresh.id }) {
                queueItems[index] = fresh
            }
            return false
        }
        if freshPrompt?.pauseRequested == true {
            print("⏸️ Skipping paused prompt: \(prompt.prompt.prefix(50))...")
            if let fresh = freshPrompt, let index = queueItems.firstIndex(where: { $0.id == fresh.id }) {
                queueItems[index] = fresh
            }
            return false
        }

        // Check batch-level cancellation — if any sibling prompt was cancelled, cancel the whole batch
        if isBatchCancelledOrPaused(prompt) {
            print("🛑 Batch cancelled/paused, skipping: \(prompt.prompt.prefix(50))...")
            if let batchID = prompt.batchID {
                cancelBatch(batchID)
            }
            return false
        }

        markInFlight(prompt)

        // Mark as assigned
        var assigned = prompt
        assigned.status = .assigned
        assigned.assignedDeviceID = DeviceIdentification.deviceID
        assigned.startedAt = Date()
        updatePrompt(assigned)

        // Run it WITHOUT holding the picker.
        //
        // A dispatched template or repeat runs every one of its iterations
        // inside the call below. Awaiting that here is what let a single queue
        // entry own the device from its first permutation to its last: the
        // round-robin sort in `pickAndProcessNext` could not run again until
        // the whole batch finished, so another conversation's repeats waited
        // it out entirely. Detached, the next tick claims another
        // conversation's work and the two batches interleave — while the model
        // runs they contain still go one at a time, because every iteration
        // funnels through LocalRunScheduler, which rotates per PROMPT.
        Task { @MainActor [weak self] in
            guard let self else { return }
            var working = assigned
            if let control = prompt.codeSessionControl {
                await self.processCodeSessionControl(control, prompt: &working)
            } else {
                switch prompt.executionType {
                case .single:
                    await self.processSingle(&working)
                case .template:
                    await self.processTemplate(&working)
                case .retry:
                    await self.processRetry(&working)
                case .repeat:
                    await self.processRepeat(&working)
                }
            }
            self.clearInFlight(prompt)
        }
        return true
    }

    private func processSingle(_ prompt: inout QueuedPrompt) async {
        // Check for cancel/pause before starting execution (already force-refreshed in processPrompt)
        let fresh = freshestCopy(of: prompt.id)
        if fresh?.cancelRequested == true || fresh?.pauseRequested == true {
            prompt.status = fresh?.cancelRequested == true ? .cancelled : .queued
            prompt.completedAt = fresh?.cancelRequested == true ? Date() : nil
            if fresh?.pauseRequested == true { prompt.pauseRequested = true; prompt.pauseChangedAt = fresh?.pauseChangedAt }
            updatePrompt(prompt)
            return
        }

        prompt.status = .processing
        prompt.progress = 0.0
        updatePrompt(prompt)

        guard let conversationID = prompt.conversationID,
              let execute = onExecutePrompt else {
            prompt.status = .failed
            prompt.error = "No execution handler available"
            prompt.completedAt = Date()
            updatePrompt(prompt)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): no execution handler (conversationID=\(prompt.conversationID?.uuidString ?? "nil"), handler=\(onExecutePrompt == nil ? "nil" : "set"))")
            return
        }

        let result = await runExecute(execute, prompt, conversationID)

        if preemptedForLocal.contains(prompt.id) {
            preemptedForLocal.remove(prompt.id)
            prompt.status = .queued
            prompt.assignedDeviceID = nil
            prompt.startedAt = nil
            prompt.progress = 0
            prompt.completedAt = nil
            forgetFinished(prompt.id)
            updatePrompt(prompt)
            DispatchDiagnosticLog.log("requeued \(prompt.id): preempted by a local prompt — runs again when the gate opens")
            return
        }

        // After execution completes, re-check cancel in case it arrived during processing
        // (Don't discard the result — it's already been applied to the conversation)
        let postFresh = freshestCopy(of: prompt.id)
        if postFresh?.cancelRequested == true {
            prompt.status = .cancelled
            prompt.completedAt = Date()
            updatePrompt(prompt)
            return
        }

        prompt.result = result
        prompt.status = result != nil ? .completed : .failed
        if result == nil && prompt.error == nil {
            prompt.error = "Execution completed without a response"
        }
        DispatchDiagnosticLog.log(
            result != nil
                ? "done \(prompt.id) index=\(prompt.batchIndex ?? -1): \(result?.count ?? 0) chars"
                : "FAILED \(prompt.id) index=\(prompt.batchIndex ?? -1): executor returned nil — \(prompt.error ?? "no reason")"
        )
        prompt.progress = 1.0
        prompt.completedAt = Date()
        // Feed the rolling average that drives the queue-wide ETA.
        if prompt.status == .completed, let started = prompt.startedAt {
            QueuedPrompt.QueueETA.record(duration: Date().timeIntervalSince(started))
        }
        updatePrompt(prompt)
    }

    /// Most template rows one queue file may run.
    nonisolated static let maxTemplateRows = 500

    private func processTemplate(_ prompt: inout QueuedPrompt) async {
        guard let variables = prompt.templateVariables,
              let values = prompt.templateValues,
              !values.isEmpty else {
            prompt.status = .failed
            prompt.error = "No template variables/values"
            prompt.completedAt = Date()
            updatePrompt(prompt)
            DispatchDiagnosticLog.log("FAILED \(prompt.id): no template variables/values")
            return
        }

        prompt.status = .processing
        // The value rows come from a queue file another device wrote: one row is one model turn (and one prompt
        // file written to iCloud), so a million rows must not run a million turns. Same bound as repeat/retry.
        let rows = Array(values.prefix(Self.maxTemplateRows))
        let total = rows.count
        prompt.repeatCount = total

        for (index, valueSet) in rows.enumerated() {
            // Check for cancel/pause between iterations. Cheap now — this used
            // to evict and re-download the shared queue file on every single
            // iteration, so a 20-permutation template paid up to a minute of
            // pure sync stalls before doing any work.
            // Yield the machine between iterations while the gate is closed
            // (local user prompting / machine no longer idle).
            await DispatchGate.shared.waitWhileHeld()
            refreshPromptFile(prompt.id)
            let fresh = freshestCopy(of: prompt.id)
            if fresh?.cancelRequested == true || isBatchCancelledOrPaused(prompt) {
                prompt.status = .cancelled
                prompt.completedAt = Date()
                updatePrompt(prompt)
                if let batchID = prompt.batchID { cancelBatch(batchID) }
                return
            }
            if fresh?.pauseRequested == true {
                // Leave as processing so it can be resumed
                prompt.pauseRequested = true
                prompt.pauseChangedAt = fresh?.pauseChangedAt
                updatePrompt(prompt)
                return
            }

            // Substitute variables into prompt
            var expandedPrompt = prompt.prompt
            for (i, variable) in variables.enumerated() where i < valueSet.count {
                expandedPrompt = expandedPrompt.replacingOccurrences(of: "{\(variable)}", with: valueSet[i])
            }

            // Round 20: the queue file keeps the prompt the sender signed (only progress is written back); the expanded text is for this run only.
            var progressed = prompt
            progressed.currentIteration = index + 1
            progressed.progress = Double(index) / Double(total)
            updatePrompt(progressed)
            var iterationPrompt = progressed
            iterationPrompt.prompt = expandedPrompt

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                _ = await runExecute(execute, iterationPrompt, conversationID)
            }

            prompt.currentIteration = index + 1
            prompt.progress = Double(index + 1) / Double(total)
            updatePrompt(prompt)
        }

        prompt.status = .completed
        prompt.progress = 1.0
        prompt.completedAt = Date()
        updatePrompt(prompt)
    }

    private func processRetry(_ prompt: inout QueuedPrompt) async {
        // repeatCount comes from a queue file another device wrote: `1...0` traps (crash), and an
        // enormous value loops for ever. Clamp to a sane range instead of trusting it.
        let maxRetries = min(max(prompt.repeatCount, 1), 100)
        prompt.status = .processing

        for attempt in 1...maxRetries {
            // Yield the machine between iterations while the gate is closed
            // (local user prompting / machine no longer idle).
            await DispatchGate.shared.waitWhileHeld()
            refreshPromptFile(prompt.id)
            let fresh = freshestCopy(of: prompt.id)
            if fresh?.cancelRequested == true || isBatchCancelledOrPaused(prompt) {
                prompt.status = .cancelled
                prompt.completedAt = Date()
                updatePrompt(prompt)
                if let batchID = prompt.batchID { cancelBatch(batchID) }
                return
            }
            if fresh?.pauseRequested == true {
                prompt.pauseRequested = true
                prompt.pauseChangedAt = fresh?.pauseChangedAt
                updatePrompt(prompt)
                return
            }

            prompt.currentIteration = attempt
            prompt.progress = Double(attempt - 1) / Double(maxRetries)
            updatePrompt(prompt)

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                let result = await runExecute(execute, prompt, conversationID)
                if result != nil {
                    prompt.result = result
                    prompt.status = .completed
                    prompt.progress = 1.0
                    prompt.completedAt = Date()
                    updatePrompt(prompt)
                    return
                }
            }
        }

        prompt.status = .failed
        prompt.error = "All \(maxRetries) retries exhausted"
        prompt.completedAt = Date()
        updatePrompt(prompt)
        DispatchDiagnosticLog.log("FAILED \(prompt.id): all \(maxRetries) retries exhausted")
    }

    private func processRepeat(_ prompt: inout QueuedPrompt) async {
        let repeatCount = min(max(prompt.repeatCount, 1), 100)  // see processRetry: peer-written, must not trap
        prompt.status = .processing

        for iteration in 1...repeatCount {
            // Yield the machine between iterations while the gate is closed
            // (local user prompting / machine no longer idle).
            await DispatchGate.shared.waitWhileHeld()
            refreshPromptFile(prompt.id)
            let fresh = freshestCopy(of: prompt.id)
            if fresh?.cancelRequested == true || isBatchCancelledOrPaused(prompt) {
                prompt.status = .cancelled
                prompt.completedAt = Date()
                updatePrompt(prompt)
                if let batchID = prompt.batchID { cancelBatch(batchID) }
                return
            }
            if fresh?.pauseRequested == true {
                prompt.pauseRequested = true
                prompt.pauseChangedAt = fresh?.pauseChangedAt
                updatePrompt(prompt)
                return
            }

            prompt.currentIteration = iteration
            prompt.progress = Double(iteration - 1) / Double(repeatCount)
            updatePrompt(prompt)

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                let result = await runExecute(execute, prompt, conversationID)
                prompt.result = result
            }
        }

        prompt.status = .completed
        prompt.progress = 1.0
        prompt.completedAt = Date()
        updatePrompt(prompt)
    }

    // MARK: - Code Session Remote Control

    /// Process a remote code session control command sent from another device (e.g. iOS → macOS).
    #if os(macOS)
    private func processCodeSessionControl(_ control: QueuedPrompt.CodeSessionControl, prompt: inout QueuedPrompt) async {
        // Code session controls require stricter authorization — device must be online
        guard prompt.hasValidSignature, isAuthorizedForControl(prompt.sourceDeviceID) else {
            prompt.status = .failed
            prompt.error = "Rejected: device not authorized for code session control"
            prompt.completedAt = Date()
            updatePrompt(prompt)
            print("🛑 [Queue] Blocked unauthorized code session control: \(control.action.rawValue) from \(prompt.sourceDeviceID ?? "unknown")")
            return
        }

        let session = CodeSessionManager.shared
        switch control.action {
        case .setMode:
            if let mode = control.stringValue {
                if mode == "plan" {
                    session.sessionMode = .plan
                } else {
                    session.sessionMode = .code
                }
            }
        case .stop:
            session.stopAgenticLoop()
        // The queue is unauthenticated (SECURITY-AUDIT findings 3 and 4: the sender id is a string in a file any
        // writer of the iCloud folder can forge), so a control that WIDENS what runs without asking is refused here and
        // must be done on this Mac. Turning auto-approval off, narrowing the whitelist and growing the dangerous list
        // stay available: they can only make the Mac ask more.
        case .setAutoApproveReads:
            if let val = control.boolValue {
                if val { DispatchDiagnosticLog.log("REFUSED remote setAutoApproveReads=true: widening approvals is done on the Mac") }
                else { session.autoApproveReads = false }
            }
        case .setAutoApproveEdits:
            if let val = control.boolValue {
                if val { DispatchDiagnosticLog.log("REFUSED remote setAutoApproveEdits=true: widening approvals is done on the Mac") }
                else { session.autoApproveWorkspaceEdits = false }
            }
        case .setAutoApproveCommands:
            if let val = control.boolValue {
                if val { DispatchDiagnosticLog.log("REFUSED remote setAutoApproveCommands=true: widening approvals is done on the Mac") }
                else { session.autoApproveReadCommands = false }
            }
        case .setAutoDiagnostics:
            if let val = control.boolValue { session.autoDiagnostics = val }
        case .setAutoFormat:
            if let val = control.boolValue { session.autoFormat = val }
        case .addToWhitelist:
            // Only a program that provably just reads. A denylist of "arbitrary code" binaries still passes rm, mv, tar,
            // security, sqlite3, defaults, launchctl: a forged control that whitelists one makes it auto-approved.
            if let cmd = control.stringValue {
                let binary = ((cmd.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespaces).first ?? cmd) as NSString).lastPathComponent
                if CodeSessionManager.isRemoteWhitelistable(binary) {
                    session.addToWhitelist(binary)
                } else {
                    DispatchDiagnosticLog.log("REFUSED remote addToWhitelist for \(binary): only read-only programs may be whitelisted remotely")
                }
            }
        case .removeFromWhitelist:
            if let cmd = control.stringValue { session.removeFromWhitelist(cmd) }
        case .addToDangerous:
            if let cmd = control.stringValue { session.addToDangerous(cmd) }
        case .removeFromDangerous:
            DispatchDiagnosticLog.log("REFUSED remote removeFromDangerous: the always-ask list is edited on the Mac")
        case .addWorkspacePath:
            // Widening the workspace gives every file tool, and the shell's write area, a new root.
            DispatchDiagnosticLog.log("REFUSED remote addWorkspacePath: workspaces are added on the Mac")
        case .terminalInput:
            // Keystrokes into the user's real login shell, with no approval, the seatbelt or the path checks. Over the LAN
            // that is behind the TLS-PSK; through this unauthenticated queue it is refused.
            DispatchDiagnosticLog.log("REFUSED terminalInput through the iCloud queue: terminal input is LAN-only")
        case .terminalResize, .terminalResync:
            let type = control.action == .terminalResize ? TerminalMirrorSettings.resizeType : TerminalMirrorSettings.resyncType
            TerminalMirrorPublisher.shared.handleIncoming(type: type, payload: control.stringValue?.data(using: .utf8))
        }
        prompt.status = .completed
        prompt.completedAt = Date()
        prompt.result = "Code session control applied: \(control.action.rawValue)"
        updatePrompt(prompt)
        print("🎛️ Code session control applied: \(control.action.rawValue)")
    }
    #else
    private func processCodeSessionControl(_ control: QueuedPrompt.CodeSessionControl, prompt: inout QueuedPrompt) async {
        // No-op on iOS (controls are sent from iOS, processed on macOS)
        prompt.status = .completed
        prompt.completedAt = Date()
        updatePrompt(prompt)
    }
    #endif

    /// Send a code session control command to a remote macOS device via iCloud dispatch queue.
    static func sendCodeSessionControl(_ control: QueuedPrompt.CodeSessionControl, targetDeviceID: String? = nil) {
        var prompt = QueuedPrompt(prompt: "[Code Session Control: \(control.action.rawValue)]")
        prompt.codeSessionControl = control
        prompt.targetDeviceID = targetDeviceID
        DispatchQueueProcessor.shared.enqueue(prompt)
    }
}


/// Round 17: dispatched prompts run up to three at a time, and a prompt that carries overrides (Draw Things / image / video settings, a picture model,
/// a code session) applies them by writing the device's own shared settings and the shared code session, then putting them back. Two such runs
/// interleaved saved each other's values as "the original", so the device's own settings were permanently overwritten by a sender's and one run
/// read the other's workspace. A run with overrides now holds the gate exclusively from apply to restore; a run without overrides shares it
/// (so plain prompts still run side by side but never read half-applied settings). First come, first served: nothing overtakes a waiting
/// exclusive run, so it cannot be starved.
final class RemoteRunGate: @unchecked Sendable {
    static let shared = RemoteRunGate()
    private let lock = NSLock()
    private var readers = 0
    private var writer = false
    private var waiters: [(exclusive: Bool, cont: CheckedContinuation<Void, Never>)] = []

    private func canGrant(_ exclusive: Bool) -> Bool { exclusive ? (!writer && readers == 0) : !writer }
    private func take(_ exclusive: Bool) { if exclusive { writer = true } else { readers += 1 } }

    func acquire(exclusive: Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if waiters.isEmpty && canGrant(exclusive) {
                take(exclusive); lock.unlock(); cont.resume()
            } else {
                waiters.append((exclusive, cont)); lock.unlock()
            }
        }
    }

    func release(exclusive: Bool) {
        lock.lock()
        if exclusive { writer = false } else { readers = max(0, readers - 1) }
        var granted: [CheckedContinuation<Void, Never>] = []
        while let first = waiters.first, canGrant(first.exclusive) {
            take(first.exclusive); granted.append(first.cont); waiters.removeFirst()
        }
        lock.unlock()
        for c in granted { c.resume() }
    }

    /// Whether the run holds shared settings (see the type comment): any override or a code session.
    nonisolated static func needsExclusive(hasVideoSettings: Bool, hasPictureModel: Bool, hasDrawThingsSettings: Bool, hasImageSettings: Bool,
                                           overridesDrawThingsModel: Bool, codeSessionActive: Bool) -> Bool {
        hasVideoSettings || hasPictureModel || hasDrawThingsSettings || hasImageSettings || overridesDrawThingsModel || codeSessionActive
    }
}
