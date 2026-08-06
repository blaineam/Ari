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

    @Published var isProcessing = false
    @Published var currentPrompt: QueuedPrompt?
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
        guard !isRunning else { return }
        isRunning = true

        Task { await migrateFromSharedQueueFile() }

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
        if let directory = queueDirectory() {
            let watcher = UbiquitousDirectoryWatcher(directory: directory, filePattern: "*.json")
            watcher.onChange = { [weak self] in
                Task { @MainActor in await self?.checkForWork() }
            }
            watcher.start()
            directoryWatcher = watcher
        }

        print("🔄 DispatchQueueProcessor started monitoring")
    }

    func stopMonitoring() {
        checkTimer?.invalidate()
        checkTimer = nil
        directoryWatcher?.stop()
        directoryWatcher = nil
        isRunning = false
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

    private func queueDirectory() -> URL? {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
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
        return await Task.detached(priority: .utility) { [self] () -> [QueuedPrompt]? in
            guard let raw = Self.readQueueFiles(in: directory) else { return nil }
            var prompts = raw.map { decryptIfNeeded($0) }
            // Stable order so `queueItems` comparisons don't churn SwiftUI purely
            // because the filesystem handed the directory back differently.
            prompts.sort { ($0.batchIndex ?? 0, $0.createdAt) < ($1.batchIndex ?? 0, $1.createdAt) }
            return prompts
        }.value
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

        let decoder = JSONDecoder()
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

        let previous = Dictionary(uniqueKeysWithValues: queueItems.map { ($0.id, $0) })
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
            let data = try encoder.encode(encryptIfPrivate(prompt))
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            if signal { publish([prompt]) }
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
        let encrypted = prompts.map { encryptIfPrivate($0) }
        guard let data = try? encoder.encode(encrypted) else { return }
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
    private func encryptIfPrivate(_ prompt: QueuedPrompt) -> QueuedPrompt {
        guard prompt.isPrivateConversation, !prompt.isEncrypted else { return prompt }
        var encrypted = prompt
        // Encrypt prompt text
        if let encData = try? EncryptionManager.shared.encrypt(prompt.prompt) {
            encrypted.prompt = encData.base64EncodedString()
        }
        // Encrypt result text if present
        if let result = prompt.result,
           let encData = try? EncryptionManager.shared.encrypt(result) {
            encrypted.result = encData.base64EncodedString()
        }
        // Encrypt error text if present (may contain prompt context)
        if let error = prompt.error,
           let encData = try? EncryptionManager.shared.encrypt(error) {
            encrypted.error = encData.base64EncodedString()
        }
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
        // Decrypt prompt text
        if let data = Data(base64Encoded: prompt.prompt),
           let plaintext = try? EncryptionManager.shared.decryptToString(data) {
            decrypted.prompt = plaintext
        }
        // Decrypt result text if present
        if let result = prompt.result,
           let data = Data(base64Encoded: result),
           let plaintext = try? EncryptionManager.shared.decryptToString(data) {
            decrypted.result = plaintext
        }
        // Decrypt error text if present
        if let error = prompt.error,
           let data = Data(base64Encoded: error),
           let plaintext = try? EncryptionManager.shared.decryptToString(data) {
            decrypted.error = plaintext
        }
        decrypted.isEncrypted = false
        return decrypted
    }

    // MARK: - Queue Operations

    func enqueue(_ prompt: QueuedPrompt) {
        var newPrompt = prompt
        newPrompt.sourceDeviceID = DeviceIdentification.deviceID
        savePrompt(newPrompt)  // savePrompt handles encryption for private conversations
        print("📤 Enqueued prompt: \(prompt.prompt.prefix(50))... (encrypted: \(prompt.isPrivateConversation))")
    }

    func updatePrompt(_ prompt: QueuedPrompt) {
        // Writes only this prompt's own file. No read-modify-write of a shared
        // document, so a status update from the executor can no longer stomp a
        // cancel the dispatcher wrote a moment earlier.
        savePrompt(prompt)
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
        mutate(promptIDs) { $0.pauseRequested = pause }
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
        if !exists {
            print("⚠️ [Queue] Rejected prompt from unregistered device: \(deviceID)")
        }
        return exists
    }

    /// Stricter authorization for code session control commands — device must be online (heartbeat < 5 min)
    private func isAuthorizedForControl(_ deviceID: String?) -> Bool {
        guard isAuthorizedDevice(deviceID) else { return false }
        guard let deviceID = deviceID else { return false }
        if deviceID == DeviceIdentification.deviceID { return true }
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
            let incoming = raw.map { decryptIfNeeded($0) }
            var merged = queueItems
            for prompt in incoming {
                if let index = merged.firstIndex(where: { $0.id == prompt.id }) {
                    merged[index] = prompt
                } else {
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

        // Check for prompts THIS device sent that completed on a remote device
        var hasActiveRemoteProcessing = false
        for prompt in queue {
            if prompt.sourceDeviceID == currentDeviceID,
               prompt.assignedDeviceID != nil,
               prompt.assignedDeviceID != currentDeviceID {
                if prompt.status == .completed || prompt.status == .failed {
                    // Dedup by ID and by content key (IDs can change across decodes)
                    let dedupKey = "\(prompt.conversationID?.uuidString ?? "")-\(prompt.prompt.prefix(80))-\(prompt.status.rawValue)"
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

        guard !isProcessing else { return }
        await pickAndProcessNext(from: queue, currentDeviceID: currentDeviceID)
    }

    func checkForWork() async {
        // Use loadQueueSafe to avoid clearing state on iCloud sync failures.
        // The file reads happen OFF the main actor — see readQueueFiles — because
        // this runs on a 3-second timer and a single un-materialized iCloud file
        // is enough to park the main thread past the 10s scene-update watchdog.
        guard let queue = await loadQueueOffMain() else {
            // File read failed (iCloud sync in progress) — keep last-known queueItems
            return
        }
        // Only update @Published if values actually changed to avoid unnecessary SwiftUI re-renders
        // (which would dismiss any open Menu/popover)
        if queue != queueItems {
            queueItems = queue
        }

        await processWorkFromQueue(queue)
    }

    /// Find and process the next eligible prompt from a queue
    private func pickAndProcessNext(from queue: [QueuedPrompt], currentDeviceID: String) async {
        // Find next prompt for this device to execute
        // Respect pause/cancel signals and batch ordering (lower batchIndex first)
        guard let prompt = queue
            .filter({ qp in
                qp.status == .queued &&
                !qp.cancelRequested &&
                !qp.pauseRequested &&
                (qp.targetDeviceID == nil || qp.targetDeviceID == currentDeviceID)
            })
            .filter({ qp in
                // Skip prompts whose batch has been cancelled/paused
                guard let batchID = qp.batchID else { return true }
                let batchMates = queue.filter { $0.batchID == batchID }
                return !batchMates.contains { $0.cancelRequested || $0.status == .cancelled || $0.pauseRequested }
            })
            .sorted(by: { a, b in
                // Prefer prompts with lower batchIndex for ordered execution
                (a.batchIndex ?? 0) < (b.batchIndex ?? 0)
            })
            .first
        else {
            return
        }

        await processPrompt(prompt)
    }

    private func processPrompt(_ prompt: QueuedPrompt) async {
        // Verify the prompt comes from an authorized (registered) device
        guard isAuthorizedDevice(prompt.sourceDeviceID) else {
            var rejected = prompt
            rejected.status = .failed
            rejected.error = "Rejected: source device not authorized"
            rejected.completedAt = Date()
            updatePrompt(rejected)
            return
        }

        // The sender may have cancelled while we were on the previous prompt.
        // A cancel arrives as a push, so `queueItems` already reflects it; this
        // just nudges the backing file for the rare push-missed case.
        refreshPromptFile(prompt.id)

        // Re-read to check if cancel/pause was requested
        let freshPrompt = freshestCopy(of: prompt.id)
        if freshPrompt?.cancelRequested == true || freshPrompt?.status == .cancelled {
            print("⏭️ Skipping cancelled prompt: \(prompt.prompt.prefix(50))...")
            return
        }
        if freshPrompt?.pauseRequested == true {
            print("⏸️ Skipping paused prompt: \(prompt.prompt.prefix(50))...")
            return
        }

        // Check batch-level cancellation — if any sibling prompt was cancelled, cancel the whole batch
        if isBatchCancelledOrPaused(prompt) {
            print("🛑 Batch cancelled/paused, skipping: \(prompt.prompt.prefix(50))...")
            if let batchID = prompt.batchID {
                cancelBatch(batchID)
            }
            return
        }

        isProcessing = true
        currentPrompt = prompt

        // Mark as assigned
        var working = prompt
        working.status = .assigned
        working.assignedDeviceID = DeviceIdentification.deviceID
        working.startedAt = Date()
        updatePrompt(working)

        // Handle code session control commands (from iOS remote control)
        if let control = prompt.codeSessionControl {
            await processCodeSessionControl(control, prompt: &working)
            isProcessing = false
            currentPrompt = nil
            return
        }

        // Process based on type
        switch prompt.executionType {
        case .single:
            await processSingle(&working)
        case .template:
            await processTemplate(&working)
        case .retry:
            await processRetry(&working)
        case .repeat:
            await processRepeat(&working)
        }

        isProcessing = false
        currentPrompt = nil
    }

    private func processSingle(_ prompt: inout QueuedPrompt) async {
        // Check for cancel/pause before starting execution (already force-refreshed in processPrompt)
        let fresh = freshestCopy(of: prompt.id)
        if fresh?.cancelRequested == true || fresh?.pauseRequested == true {
            prompt.status = fresh?.cancelRequested == true ? .cancelled : .queued
            prompt.completedAt = fresh?.cancelRequested == true ? Date() : nil
            if fresh?.pauseRequested == true { prompt.pauseRequested = true }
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
            return
        }

        let result = await execute(prompt, conversationID)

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
        prompt.progress = 1.0
        prompt.completedAt = Date()
        // Feed the rolling average that drives the queue-wide ETA.
        if prompt.status == .completed, let started = prompt.startedAt {
            QueuedPrompt.QueueETA.record(duration: Date().timeIntervalSince(started))
        }
        updatePrompt(prompt)
    }

    private func processTemplate(_ prompt: inout QueuedPrompt) async {
        guard let variables = prompt.templateVariables,
              let values = prompt.templateValues,
              !values.isEmpty else {
            prompt.status = .failed
            prompt.error = "No template variables/values"
            prompt.completedAt = Date()
            updatePrompt(prompt)
            return
        }

        prompt.status = .processing
        let total = values.count
        prompt.repeatCount = total

        for (index, valueSet) in values.enumerated() {
            // Check for cancel/pause between iterations. Cheap now — this used
            // to evict and re-download the shared queue file on every single
            // iteration, so a 20-permutation template paid up to a minute of
            // pure sync stalls before doing any work.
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
                updatePrompt(prompt)
                return
            }

            // Substitute variables into prompt
            var expandedPrompt = prompt.prompt
            for (i, variable) in variables.enumerated() where i < valueSet.count {
                expandedPrompt = expandedPrompt.replacingOccurrences(of: "{\(variable)}", with: valueSet[i])
            }

            var iterationPrompt = prompt
            iterationPrompt.prompt = expandedPrompt
            iterationPrompt.currentIteration = index + 1
            iterationPrompt.progress = Double(index) / Double(total)
            updatePrompt(iterationPrompt)

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                _ = await execute(iterationPrompt, conversationID)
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
        let maxRetries = prompt.repeatCount
        prompt.status = .processing

        for attempt in 1...maxRetries {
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
                updatePrompt(prompt)
                return
            }

            prompt.currentIteration = attempt
            prompt.progress = Double(attempt - 1) / Double(maxRetries)
            updatePrompt(prompt)

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                let result = await execute(prompt, conversationID)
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
    }

    private func processRepeat(_ prompt: inout QueuedPrompt) async {
        let repeatCount = prompt.repeatCount
        prompt.status = .processing

        for iteration in 1...repeatCount {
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
                updatePrompt(prompt)
                return
            }

            prompt.currentIteration = iteration
            prompt.progress = Double(iteration - 1) / Double(repeatCount)
            updatePrompt(prompt)

            if let conversationID = prompt.conversationID,
               let execute = onExecutePrompt {
                let result = await execute(prompt, conversationID)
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
        guard isAuthorizedForControl(prompt.sourceDeviceID) else {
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
        case .setAutoApproveReads:
            if let val = control.boolValue { session.autoApproveReads = val }
        case .setAutoApproveEdits:
            if let val = control.boolValue { session.autoApproveWorkspaceEdits = val }
        case .setAutoApproveCommands:
            if let val = control.boolValue { session.autoApproveReadCommands = val }
        case .setAutoDiagnostics:
            if let val = control.boolValue { session.autoDiagnostics = val }
        case .setAutoFormat:
            if let val = control.boolValue { session.autoFormat = val }
        case .addToWhitelist:
            if let cmd = control.stringValue { session.addToWhitelist(cmd) }
        case .removeFromWhitelist:
            if let cmd = control.stringValue { session.removeFromWhitelist(cmd) }
        case .addToDangerous:
            if let cmd = control.stringValue { session.addToDangerous(cmd) }
        case .removeFromDangerous:
            if let cmd = control.stringValue { session.removeDangerous(cmd) }
        case .addWorkspacePath:
            if let path = control.stringValue {
                session.addRemoteWorkspace(path: path)
            }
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
