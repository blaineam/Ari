//
//  DispatchQueueKVSManager.swift
//  Ari
//
//  Manages dispatch queues via iCloud Key-Value Store for instant syncing
//

import Foundation
import Combine

@MainActor
class DispatchQueueKVSManager: ObservableObject {
    static let shared = DispatchQueueKVSManager()

    private let kvStore = NSUbiquitousKeyValueStore.default
    private let queueKeyPrefix = "dispatchQueue_"

    @Published var activeQueues: [UUID: [QueuedPrompt]] = [:]

    private init() {
        // Listen for external changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(kvStoreDidChange),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: kvStore
        )

        // Initial sync
        kvStore.synchronize()
        loadAllQueues()
    }

    // MARK: - Public Methods

    /// Add a prompt to a conversation's queue
    func enqueuePrompt(_ prompt: QueuedPrompt, conversationID: UUID) {
        var queue = getQueue(for: conversationID)
        queue.append(prompt)
        saveQueue(queue, for: conversationID)

        print("📤 Enqueued prompt \(prompt.id) for conversation \(conversationID)")
        print("   Target device: \(prompt.targetDeviceID ?? "nil")")

        // Force immediate iCloud sync
        forceSyncToCloud()
    }

    /// Get queue for a conversation
    func getQueue(for conversationID: UUID) -> [QueuedPrompt] {
        // Check memory cache first
        if let queue = activeQueues[conversationID] {
            return queue
        }

        // Load from KVS
        let key = queueKeyPrefix + conversationID.uuidString
        guard let jsonString = kvStore.string(forKey: key),
              let data = jsonString.data(using: .utf8),
              let queue = try? JSONDecoder().decode([QueuedPrompt].self, from: data) else {
            return []
        }

        activeQueues[conversationID] = queue
        return queue
    }

    /// Update a prompt's status
    func updatePrompt(
        conversationID: UUID,
        promptID: UUID,
        status: QueuedPromptStatus? = nil,
        assignedDeviceID: String? = nil,
        currentProgress: Int? = nil,
        totalProgress: Int? = nil,
        completedAt: Date? = nil,
        errorMessage: String? = nil
    ) {
        var queue = getQueue(for: conversationID)

        guard let index = queue.firstIndex(where: { $0.id == promptID }) else {
            print("⚠️ Prompt \(promptID) not found in queue")
            return
        }

        // Update fields
        if let status = status {
            queue[index].status = status
        }
        if let assignedDeviceID = assignedDeviceID {
            queue[index].assignedDeviceID = assignedDeviceID
        }
        if let currentProgress = currentProgress {
            queue[index].currentProgress = currentProgress
        }
        if let totalProgress = totalProgress {
            queue[index].totalProgress = totalProgress
        }
        if let completedAt = completedAt {
            queue[index].completedAt = completedAt
        }
        if let errorMessage = errorMessage {
            queue[index].errorMessage = errorMessage
        }

        saveQueue(queue, for: conversationID)
    }

    /// Remove completed/cancelled prompts immediately
    func cleanupOldPrompts(conversationID: UUID) {
        var queue = getQueue(for: conversationID)

        let originalCount = queue.count
        // Remove completed/cancelled prompts immediately
        queue.removeAll { prompt in
            prompt.status == .completed || prompt.status == .cancelled
        }

        if queue.count != originalCount {
            saveQueue(queue, for: conversationID)
            print("🧹 Cleaned up \(originalCount - queue.count) completed/cancelled prompts")
        }
    }

    /// Get all pending prompts across all conversations assigned to this device (or any device)
    func getPendingPrompts(for deviceID: String) -> [(conversationID: UUID, prompt: QueuedPrompt)] {
        var results: [(UUID, QueuedPrompt)] = []

        for (conversationID, queue) in activeQueues {
            for prompt in queue {
                if prompt.status == .pending &&
                   !prompt.cancelRequested &&
                   (prompt.targetDeviceID == deviceID || prompt.targetDeviceID == nil) {
                    results.append((conversationID, prompt))
                }
            }
        }

        // Sort by creation date (FIFO)
        results.sort { (first: (UUID, QueuedPrompt), second: (UUID, QueuedPrompt)) in
            first.1.createdAt < second.1.createdAt
        }

        if !results.isEmpty {
            print("📋 getPendingPrompts for \(deviceID): found \(results.count) prompts")
            for (convID, prompt) in results {
                print("   - Prompt \(prompt.id) for conv \(convID), target: \(prompt.targetDeviceID ?? "nil")")
            }
        }

        return results
    }

    // MARK: - Private Methods

    /// Save queue to KVS
    private func saveQueue(_ queue: [QueuedPrompt], for conversationID: UUID) {
        let key = queueKeyPrefix + conversationID.uuidString

        // Update memory cache
        activeQueues[conversationID] = queue

        // Encode and save to KVS
        guard let data = try? JSONEncoder().encode(queue),
              let jsonString = String(data: data, encoding: .utf8) else {
            print("❌ Failed to encode queue for \(conversationID)")
            return
        }

        kvStore.set(jsonString, forKey: key)
        kvStore.synchronize()
    }

    /// Load all queues from KVS
    private func loadAllQueues() {
        let dict = kvStore.dictionaryRepresentation

        for (key, value) in dict {
            guard key.hasPrefix(queueKeyPrefix),
                  let jsonString = value as? String,
                  let data = jsonString.data(using: .utf8),
                  let queue = try? JSONDecoder().decode([QueuedPrompt].self, from: data) else {
                continue
            }

            let conversationIDString = String(key.dropFirst(queueKeyPrefix.count))
            guard let conversationID = UUID(uuidString: conversationIDString) else {
                continue
            }

            activeQueues[conversationID] = queue
        }

        print("📚 Loaded \(activeQueues.count) dispatch queues from KVS")
    }

    /// Force iCloud to sync now
    func forceSyncToCloud() {
        // Force KVS to upload to iCloud immediately
        kvStore.synchronize()

        // Trigger iCloud Drive sync (conversations.json)
        #if os(iOS)
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents") {
            // Touch the directory to trigger sync
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: iCloudURL.path)
        }
        #else
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents") {
            // Touch the directory to trigger sync
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: iCloudURL.path)
        }
        #endif

        print("☁️ Forced iCloud sync")
    }

    /// Handle external KVS changes
    @objc private func kvStoreDidChange(_ notification: Notification) {
        // Get the changed keys
        if let changedKeys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] {
            let queueKeys = changedKeys.filter { $0.hasPrefix(queueKeyPrefix) }
            if queueKeys.isEmpty { return }

            print("🔄 Dispatch queue changed externally (\(queueKeys.count) queues)")

            for key in queueKeys {
                let conversationIDString = String(key.dropFirst(queueKeyPrefix.count))
                guard let conversationID = UUID(uuidString: conversationIDString) else {
                    continue
                }

                // Reload this specific queue
                let queue = getQueue(for: conversationID)
                activeQueues[conversationID] = queue

                print("📥 Updated queue for conversation \(conversationID) - \(queue.count) prompts")
            }
        } else {
            // Fallback: reload all queues
            loadAllQueues()
        }

        // Notify observers AND immediately trigger processor to check for work
        objectWillChange.send()

        // Force immediate check for pending work
        Task { @MainActor in
            await DispatchQueueProcessor.shared.checkForWork()
        }
    }
}
