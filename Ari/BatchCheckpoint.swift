//
//  BatchCheckpoint.swift
//  Ari
//
//  A batch that survives the app closing.
//
//  A templated prompt ("{red,blue} {cat,dog}") or a repeated prompt runs as a
//  loop in memory: submit one prompt, wait for it to finish, submit the next.
//  Quit the app — or let iOS suspend and reclaim it — in the middle and the loop
//  simply ceased to exist, with no record that it had been running. A run that
//  was 40 permutations in was gone, and nothing said where it had stopped.
//
//  So the loop now keeps a CHECKPOINT: what the batch is (its prompts, or its
//  template, or the repeated message and count), and how many items have
//  finished. It is written when the batch starts and advanced after each item.
//  On the next launch the conversation shows "interrupted — 7 of 20 done" with
//  Resume and Discard.
//
//  What counts as the batch being OVER, versus merely interrupted:
//
//    - it ran every item                        → checkpoint removed
//    - the user pressed Stop / cancelled it     → checkpoint removed (they said so)
//    - anything else: the app was quit, killed or backgrounded mid-run, or a
//      prompt was refused before it could start → checkpoint KEPT
//
//  The checkpoint is DEVICE-LOCAL, not part of the synced conversation. A batch
//  runs on one device; syncing it would let a second device offer to resume —
//  and run — the same prompts. It also keeps up to ten thousand permutations
//  out of a conversation file that is rewritten on every message. A private
//  conversation's checkpoint is encrypted like the rest of its data, because the
//  prompts are exactly what that conversation protects.
//

import Foundation
import SwiftUI

// MARK: - The checkpoint

struct PendingBatch: Codable, Equatable, Identifiable {

    enum Kind: String, Codable {
        /// A template small enough to expand up front: every prompt is stored.
        case templateList
        /// A template too big to expand: the source is stored and the sequence
        /// is walked again, skipping what already ran.
        case templateLazy
        /// One message sent N times.
        case repeatPrompt
        /// Failed or cancelled prompts running again (PromptRetry.swift).
        case promptRetry
    }

    var id = UUID()
    var conversationID: UUID
    var kind: Kind
    var isPrivate: Bool
    /// `.templateList`: every prompt, in run order (a repeated template is already expanded).
    var prompts: [String] = []
    /// `.templateLazy`: the template text without its "templated:" prefix.
    var template: String?
    /// `.repeatPrompt`: the message and whether each send is a picture request.
    var repeatMessage: String?
    var repeatAsImageGeneration = false
    /// How many items the whole batch has; 0 when that isn't known (lazy).
    var total: Int
    /// How many have finished. The next to run is item `completed + 1`.
    var completed: Int
    /// The negative prompt the batch was started with, so resuming steers the same way.
    var negativePrompt: String?
    var originalText: String?
    /// `.promptRetry`: every prompt, in run order.
    var retryItems: [PromptRetry.Item]?
    var startedAt = Date()
    var updatedAt = Date()

    /// Whether there is anything left to run.
    var isResumable: Bool {
        switch kind {
        case .templateList: return completed < prompts.count
        case .templateLazy: return template?.isEmpty == false
        case .repeatPrompt: return (repeatMessage?.isEmpty == false) && completed < total
        case .promptRetry: return completed < (retryItems?.count ?? 0)
        }
    }
}

/// What to do with a batch's checkpoint when its loop ends.
enum BatchCheckpointPolicy {

    /// Keep it only when the batch did NOT finish and the user did NOT stop it:
    /// that is an interruption (app closed or backgrounded, or a prompt refused)
    /// and the user will want to pick it up. Finishing, or being told to stop,
    /// ends the batch.
    static func shouldKeep(ranToEnd: Bool, userStopped: Bool) -> Bool {
        !ranToEnd && !userStopped
    }
}

// MARK: - The store

final class BatchCheckpointStore {
    static let shared = BatchCheckpointStore()

    private let directory: URL
    private let encrypt: ((Data) throws -> Data)?
    private let decrypt: ((Data) throws -> Data)?
    private let lock = NSLock()

    /// - Parameters:
    ///   - directory: nil → Application Support/Ari/BatchQueues.
    ///   - encrypt/decrypt: how a private conversation's checkpoint is sealed.
    ///     The app passes its `EncryptionManager`; tests pass their own.
    init(
        directory: URL? = nil,
        encrypt: ((Data) throws -> Data)? = { try EncryptionManager.shared.encrypt($0) },
        decrypt: ((Data) throws -> Data)? = { try EncryptionManager.shared.decrypt($0) }
    ) {
        self.directory = directory ?? Self.defaultDirectory()
        self.encrypt = encrypt
        self.decrypt = decrypt
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Ari", isDirectory: true)
            .appendingPathComponent("BatchQueues", isDirectory: true)
    }

    private func batchURL(_ conversationID: UUID) -> URL {
        directory.appendingPathComponent("\(conversationID.uuidString).batch")
    }

    private func stoppedURL(_ conversationID: UUID) -> URL {
        directory.appendingPathComponent("\(conversationID.uuidString).stopped")
    }

    private func stackedURL(_ conversationID: UUID) -> URL {
        directory.appendingPathComponent("\(conversationID.uuidString).stacked")
    }

    // MARK: Batches

    /// Record that a batch has started (or is resuming). Replaces any earlier
    /// checkpoint for the conversation: one batch at a time per conversation.
    func begin(_ batch: PendingBatch) {
        write(batch, to: batchURL(batch.conversationID), isPrivate: batch.isPrivate)
    }

    /// `completed` items are now finished.
    func markCompleted(conversationID: UUID, completed: Int) {
        guard var batch = load(conversationID: conversationID) else { return }
        batch.completed = max(batch.completed, completed)
        batch.updatedAt = Date()
        write(batch, to: batchURL(conversationID), isPrivate: batch.isPrivate)
    }

    func load(conversationID: UUID) -> PendingBatch? {
        read(PendingBatch.self, from: batchURL(conversationID))
    }

    func clear(conversationID: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: batchURL(conversationID))
    }

    /// The loop ended: remove the checkpoint unless it was merely interrupted.
    /// A batch the user stopped leaves what it never ran for "Retry Failed Prompts…".
    func finish(conversationID: UUID, ranToEnd: Bool, userStopped: Bool) {
        if ranToEnd {
            clear(conversationID: conversationID)
        } else if userStopped {
            recordStop(conversationID: conversationID)
        }
    }

    // MARK: Stopped batches
    //
    // Stopping a batch ends it, so nothing offers to resume it. But the prompts it
    // never reached are the very ones "Retry Failed Prompts…" offers as cancelled,
    // and they exist nowhere else: they never reached the conversation.

    private struct StoppedFile: Codable {
        var isPrivate: Bool
        var batches: [PendingBatch]
    }

    /// The batch was stopped: end it, keeping whatever it hadn't run yet.
    func recordStop(conversationID: UUID) {
        guard let batch = load(conversationID: conversationID) else { return }
        clear(conversationID: conversationID)
        guard !batch.remainingRetryItems().isEmpty else { return }
        let earlier = stoppedBatches(conversationID: conversationID)
        write(
            StoppedFile(isPrivate: batch.isPrivate, batches: earlier + [batch]),
            to: stoppedURL(conversationID),
            isPrivate: batch.isPrivate
        )
    }

    /// Stopped batches whose remaining prompts haven't been retried, oldest first.
    func stoppedBatches(conversationID: UUID) -> [PendingBatch] {
        read(StoppedFile.self, from: stoppedURL(conversationID))?.batches ?? []
    }

    func clearStopped(conversationID: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: stoppedURL(conversationID))
    }

    /// A retry queue is about to start. Prompts that never reached the conversation
    /// live in these records, and a queue holds one checkpoint per conversation, so
    /// an interrupted batch is settled now: run with this selection, or kept for a
    /// later one.
    func settleForRetry(conversationID: UUID, selection: PromptRetry.Selection, hasInterruptedBatch: Bool) {
        if selection == .failed {
            if hasInterruptedBatch { recordStop(conversationID: conversationID) }
        } else {
            clearStopped(conversationID: conversationID)
            if hasInterruptedBatch { clear(conversationID: conversationID) }
        }
    }

    /// Every conversation that has a checkpoint.
    func conversationsWithBatches() -> [UUID] {
        ids(withExtension: "batch")
    }

    // MARK: Stacked prompts
    //
    // Prompts typed while the model was still answering wait in a bar above the
    // composer. They live in memory too, and went the same way on quit.

    struct StackedPrompt: Codable, Equatable {
        var id: UUID
        var text: String
    }

    private struct StackedFile: Codable {
        var isPrivate: Bool
        var prompts: [StackedPrompt]
    }

    func saveStacked(_ prompts: [StackedPrompt], conversationID: UUID, isPrivate: Bool) {
        if prompts.isEmpty {
            lock.lock(); defer { lock.unlock() }
            try? FileManager.default.removeItem(at: stackedURL(conversationID))
            return
        }
        write(StackedFile(isPrivate: isPrivate, prompts: prompts), to: stackedURL(conversationID), isPrivate: isPrivate)
    }

    func loadStacked(conversationID: UUID) -> [StackedPrompt] {
        read(StackedFile.self, from: stackedURL(conversationID))?.prompts ?? []
    }

    // MARK: File plumbing

    private func write<T: Encodable>(_ value: T, to url: URL, isPrivate: Bool) {
        lock.lock(); defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var data = try JSONEncoder().encode(value)
            if isPrivate, let encrypt { data = try encrypt(data) }
            try data.write(to: url, options: [.atomic])
        } catch {
            // A checkpoint is a convenience. Failing to write one must never
            // disturb the batch itself.
            print("⚠️ BatchCheckpoint: could not save \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A regular conversation's file is plain JSON; a private one is sealed.
        if let value = try? JSONDecoder().decode(T.self, from: data) { return value }
        if let decrypt, let plain = try? decrypt(data) {
            return try? JSONDecoder().decode(T.self, from: plain)
        }
        return nil
    }

    private func ids(withExtension ext: String) -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == ext }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
    }

    /// Remove checkpoints whose conversation no longer exists.
    func prune(keeping live: Set<UUID>) {
        for id in conversationsWithBatches() where !live.contains(id) { clear(conversationID: id) }
        for id in ids(withExtension: "stacked") where !live.contains(id) {
            lock.lock()
            try? FileManager.default.removeItem(at: stackedURL(id))
            lock.unlock()
        }
    }
}

// MARK: - The banner

/// "Interrupted — 7 of 20 done." with Resume and Discard, shown in a conversation
/// whose batch didn't get to finish. It names no prompt: a private
/// conversation's batch is exactly what it keeps private.
struct InterruptedBatchBanner: View {
    let batch: PendingBatch
    var onResume: () -> Void
    var onDiscard: () -> Void

    private var title: String {
        switch batch.kind {
        case .templateList, .templateLazy: return String(localized: "Template run interrupted")
        case .repeatPrompt: return String(localized: "Repeat interrupted")
        case .promptRetry: return String(localized: "Retry interrupted")
        }
    }

    private var detail: String {
        if batch.total > 0 {
            return String(localized: "\(batch.completed) of \(batch.total) done")
        }
        return String(localized: "\(batch.completed) done so far")
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.title3)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .fontWeight(.semibold)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(action: onResume) {
                Text("Resume")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.orange))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("batch.resume")

            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Discard"))
            .accessibilityIdentifier("batch.discard")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
        .cornerRadius(8)
        .padding(.horizontal, 12)
    }
}
