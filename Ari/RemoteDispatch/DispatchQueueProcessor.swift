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
    private let queueFilename = "DispatchQueue.json"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Lifecycle

    func startMonitoring() {
        guard !isRunning else { return }
        isRunning = true

        // Check for work every 3 seconds (CloudKit push accelerates when available)
        checkTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForWork()
            }
        }

        print("🔄 DispatchQueueProcessor started monitoring")
    }

    func stopMonitoring() {
        checkTimer?.invalidate()
        checkTimer = nil
        isRunning = false
        isProcessing = false
        currentPrompt = nil
        print("🔄 DispatchQueueProcessor stopped")
    }

    // MARK: - Queue File I/O

    private func queueURL() -> URL? {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
            return nil
        }
        return containerURL.appendingPathComponent(queueFilename)
    }

    func loadQueue() -> [QueuedPrompt] {
        guard let queue = loadQueueSafe() else { return queueItems }
        return queue
    }

    /// Returns nil on file read/decode failure (iCloud sync in progress, partial write, etc.)
    /// Returns [] only when the queue is genuinely empty and successfully decoded
    private func loadQueueSafe() -> [QueuedPrompt]? {
        guard let url = queueURL() else { return nil }

        // Ensure the file is downloaded from iCloud (iOS doesn't auto-download)
        ensureDownloaded(url)

        guard FileManager.default.fileExists(atPath: url.path) else {
            return []  // File doesn't exist = genuinely empty queue
        }

        do {
            let data = try Data(contentsOf: url)
            if data.isEmpty { return [] }
            let raw = try decoder.decode([QueuedPrompt].self, from: data)
            // Decrypt any encrypted private conversation prompts
            return raw.map { decryptIfNeeded($0) }
        } catch {
            // File read or decode failed — likely iCloud sync in progress
            // Return nil so callers can keep using last-known state
            print("⚠️ DispatchQueue read failed (iCloud sync?): \(error.localizedDescription)")
            return nil
        }
    }

    /// Trigger iCloud download if the file is a cloud-only stub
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

    /// Force iCloud to re-download the queue file to get the latest version from the sender
    /// This is critical for cancel/pause signals to propagate from the sender to the executor
    private func forceRefreshQueueFile() async {
        guard let url = queueURL() else { return }
        do {
            let resourceValues = try url.resourceValues(forKeys: [.isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem == true {
                // Evict the local cached copy so iCloud is forced to re-download
                try FileManager.default.evictUbiquitousItem(at: url)
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                // Wait for the re-download (up to 3 seconds)
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s
                    let rv = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                    if rv?.ubiquitousItemDownloadingStatus == .current {
                        return // File is fresh
                    }
                }
            }
        } catch {
            // Evict failed — file may not be iCloud-backed on this device
        }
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
        var queue = loadQueue()
        var changed = false
        for i in queue.indices {
            if queue[i].batchID == batchID &&
               (queue[i].status == .queued || queue[i].status == .assigned) {
                queue[i].cancelRequested = true
                queue[i].status = .cancelled
                queue[i].completedAt = Date()
                changed = true
            }
        }
        if changed {
            saveQueue(queue)
            print("🛑 Cancelled all remaining prompts in batch \(batchID)")
        }
    }

    func saveQueue(_ queue: [QueuedPrompt]) {
        guard let url = queueURL() else { return }

        do {
            // Re-encrypt any private conversation prompts before writing to iCloud
            // This ensures ALL write paths are safe, not just enqueue/updatePrompt
            let encryptedQueue = queue.map { encryptIfPrivate($0) }
            let data = try encoder.encode(encryptedQueue)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            // Signal other devices via CloudKit push with embedded payload for instant delivery
            // (skip payload for large queues with image data to stay under CKRecord limits)
            CloudKitSignalService.shared.sendSignal(type: "queue", payloadJSON: data.count < 90_000 ? data : nil)
        } catch {
            print("❌ Failed to save dispatch queue: \(error)")
        }
    }

    // MARK: - Private Conversation Encryption
    // Private conversation prompts/results are encrypted before writing to iCloud
    // so sensitive data never sits in plaintext in DispatchQueue.json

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

    /// Decrypt sensitive fields of a QueuedPrompt if it was encrypted
    private func decryptIfNeeded(_ prompt: QueuedPrompt) -> QueuedPrompt {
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
        var queue = loadQueue()
        var newPrompt = prompt
        newPrompt.sourceDeviceID = DeviceIdentification.deviceID
        queue.append(newPrompt)
        saveQueue(queue)  // saveQueue handles encryption for private conversations
        print("📤 Enqueued prompt: \(prompt.prompt.prefix(50))... (encrypted: \(prompt.isPrivateConversation))")
    }

    func updatePrompt(_ prompt: QueuedPrompt) {
        var queue = loadQueue()
        if let index = queue.firstIndex(where: { $0.id == prompt.id }) {
            queue[index] = prompt
            saveQueue(queue)  // saveQueue handles encryption for private conversations
        }
    }

    func cancelPrompt(_ promptID: UUID) {
        var queue = loadQueue()
        if let index = queue.firstIndex(where: { $0.id == promptID }) {
            queue[index].cancelRequested = true
            queue[index].status = .cancelled
            saveQueue(queue)
        }
    }

    func togglePause(_ promptID: UUID, pause: Bool) {
        togglePause([promptID], pause: pause)
    }

    /// Pauses or resumes several prompts with a single queue load and save.
    /// Calling the single-ID version in a loop re-reads, re-decrypts and
    /// re-writes the whole queue per prompt — that's what made the pause button
    /// beachball on a batch.
    func togglePause(_ promptIDs: [UUID], pause: Bool) {
        guard !promptIDs.isEmpty else { return }
        let ids = Set(promptIDs)
        var queue = loadQueue()
        var changed = false
        for index in queue.indices where ids.contains(queue[index].id) {
            queue[index].pauseRequested = pause
            changed = true
        }
        if changed { saveQueue(queue) }
    }

    /// Cancels several prompts with a single queue load and save.
    func cancelPrompts(_ promptIDs: [UUID]) {
        guard !promptIDs.isEmpty else { return }
        let ids = Set(promptIDs)
        var queue = loadQueue()
        var changed = false
        for index in queue.indices where ids.contains(queue[index].id) {
            queue[index].cancelRequested = true
            queue[index].status = .cancelled
            queue[index].completedAt = Date()
            changed = true
        }
        if changed { saveQueue(queue) }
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
        // Check if the device has a heartbeat file in the AriHelpers registry directory
        // (only devices running the app under this iCloud account create heartbeat files)
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
            return false
        }
        let heartbeatFile = containerURL
            .appendingPathComponent("AriHelpers")
            .appendingPathComponent("AriHelper_\(deviceID).json")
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
            // Fast path: use embedded payload directly
            let queue = raw.map { decryptIfNeeded($0) }
            if queue != queueItems {
                queueItems = queue
                print("📡 [Queue] Fast path: loaded \(queue.count) items from CloudKit payload")
            }
            // Still need to process work items from this queue
            await processWorkFromQueue(queue)
            return
        }
        // Fallback: read from iCloud Drive file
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
        // Use loadQueueSafe to avoid clearing state on iCloud sync failures
        guard let queue = loadQueueSafe() else {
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

        // Force iCloud to give us the latest queue file before checking cancel status
        // This is critical: the sender (iOS) may have cancelled while we were processing the previous prompt
        await forceRefreshQueueFile()

        // Re-read from disk to check if cancel/pause was requested
        let freshPrompt = loadQueue().first(where: { $0.id == prompt.id })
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
        let fresh = loadQueue().first(where: { $0.id == prompt.id })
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
        let postFresh = loadQueue().first(where: { $0.id == prompt.id })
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
            // Check for cancel/pause — force refresh from iCloud between iterations
            await forceRefreshQueueFile()
            let fresh = loadQueue().first(where: { $0.id == prompt.id })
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
            await forceRefreshQueueFile()
            let fresh = loadQueue().first(where: { $0.id == prompt.id })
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
            await forceRefreshQueueFile()
            let fresh = loadQueue().first(where: { $0.id == prompt.id })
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
