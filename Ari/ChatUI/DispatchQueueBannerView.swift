//
//  DispatchQueueBannerView.swift
//  Ari
//
//  The "Remote: n/t" banner, extracted so that queue activity redraws ONLY the
//  banner.
//
//  SwiftUI invalidates a view whenever an ObservableObject it observes
//  publishes — whether or not the body actually reads it. ChatView held
//  @ObservedObject references to the dispatch processor, the image-progress
//  sync and the run scheduler, so every queue tick, every status transition and
//  every generation preview rebuilt the ENTIRE chat screen: the message list,
//  the ellipsis menu, and the MediaStream gallery along with it. While a queue
//  ran, the gallery reloaded and lost its zoom continuously and the whole UI
//  flashed.
//
//  Owning the observation here confines that churn to a small view. ChatView
//  keeps plain, non-observing references to the same singletons for its
//  actions, which do not create a dependency. Same technique the MLX download
//  pill already uses.
//

import SwiftUI

struct DispatchQueueBannerView: View {
    let conversationID: UUID?
    let isRemoteCodeSessionBarVisible: Bool

    @ObservedObject private var dispatchProcessor = DispatchQueueProcessor.shared
    @ObservedObject private var imageProgressSync = ImageProgressSync.shared
    @ObservedObject private var runScheduler = LocalRunScheduler.shared
    @ObservedObject private var dispatchRegistry = AriHelpersRegistry.shared

    /// "Generating 6/20 · 34s left", from whatever the executing device last
    /// reported.
    private func remoteProgressLabel(_ payload: ImageProgressPayload) -> String {
        var text = DrawThingsStage(rawValue: payload.stage)?.label ?? payload.stage.capitalized
        if payload.totalSteps > 0, payload.step > 0 {
            text += " \(min(payload.step, payload.totalSteps))/\(payload.totalSteps)"
        }
        if let eta = payload.estimatedTimeRemaining, eta > 0.5 {
            text += " · \(DrawThingsProgress.format(eta)) left"
        }
        return text
    }

    /// How far a batch has got, read from the POSITION of the members this
    /// device can see rather than from how many it can count.
    ///
    /// Counting was wrong in both directions. Counting finished prompts read 0
    /// for a whole run, because those files are written by the executing device
    /// and sync back late. Counting what is LEFT and subtracting read 12 of 13
    /// on a run that had finished two, because iOS evicts the sender's own
    /// uploaded files: the prompts were still queued, just not visible, and
    /// invisible work is not finished work.
    ///
    /// `batchIndex` is assigned in order and the executor takes them in that
    /// order, so a single visible member fixes the position of the whole batch:
    /// a finished member at index i means i are done, and one in flight at
    /// index i means i-1 are. A queued member says nothing — it could be any of
    /// those still waiting — so it contributes nothing.
    private static func progress(through members: [QueuedPrompt]) -> Int {
        var furthest = 0
        for member in members {
            guard let index = member.batchIndex else { continue }
            switch member.status {
            case .completed, .failed, .cancelled:
                furthest = max(furthest, index)
            case .processing, .assigned:
                furthest = max(furthest, index - 1)
            case .queued:
                continue
            }
        }
        return max(0, furthest)
    }

    var body: some View {
        content
    }

    /// Watch only the conversations currently executing remotely, so progress
    /// payloads for anything else are ignored rather than driving updates here.
    private func refreshImageProgressWatch() {
        let remoteConversations = Set(
            dispatchProcessor.queueItems
                .filter { $0.status == .processing || $0.status == .assigned }
                .filter { $0.assignedDeviceID != nil && $0.assignedDeviceID != DeviceIdentification.deviceID }
                .compactMap(\.conversationID)
        )
        ImageProgressSync.shared.watch(remoteConversations)
    }

    @ViewBuilder
    private var content: some View {
        if let conversationID, !isRemoteCodeSessionBarVisible {
            let prompts = dispatchProcessor.queueItems.filter { $0.conversationID == conversationID }
            // A cancelled prompt keeps `status == .queued` until the executing
            // device gets around to acting on the request, so counting purely
            // by status kept the banner alive after Stop and made it look like
            // the queue refused to die. `cancelRequested` is the user's
            // decision and takes effect here immediately.
            let active = prompts.filter { prompt in
                guard !prompt.cancelRequested else { return false }
                // Anything queued before the user stopped this conversation is
                // gone as far as the banner is concerned, even if this device
                // has not managed to read and cancel its file yet.
                guard !dispatchProcessor.isSuppressedByStop(prompt) else { return false }
                // A prompt stuck in flight from an interrupted run never
                // finishes; counting it keeps a dead batch "active" and its
                // stored total inflates the figure the user is reading.
                guard !DispatchQueueProcessor.isStaleInFlight(prompt) else { return false }
                return prompt.status == .queued
                    || prompt.status == .assigned
                    || prompt.status == .processing
            }
            let completed = prompts.filter { $0.status == .completed }

            if !active.isEmpty {
                // Group by batch for batch progress display
                let batchIDs = Set(active.compactMap(\.batchID))
                let isBatch = !batchIDs.isEmpty
                let processing = prompts.first(where: { $0.status == .processing })

                // Batch progress covers EVERY batch still running for this
                // conversation, not one chosen batch. Picking a single batch —
                // `.first` of a Set, or the one owning the lowest-index active
                // prompt — latched onto whichever batch happened to sort first,
                // so with several alive at once the counter reported a nearly
                // empty batch while a sibling was most of the way done.
                let liveBatchIDs = Set(active.compactMap(\.batchID))
                // Progress is derived from WHAT IS LEFT, not from counting
                // completed prompts.
                //
                // Counting `.completed` prompts read 0 for an entire 24-image
                // run. Those prompts are finished on the executing device and
                // the sender only learns of them when the updated file syncs
                // back — and terminal prompts are pruned an hour later — so the
                // completed set is exactly the part of the batch the sender is
                // least likely to be holding. What it always has is the work
                // still waiting, because those files are the ones it wrote.
                //
                // total − remaining is therefore both accurate and available
                // immediately, and it cannot exceed the total the way a count
                // over a merged set could.
                let batchTotal: Int = {
                    guard isBatch, !liveBatchIDs.isEmpty else {
                        return active.count + completed.count
                    }
                    return liveBatchIDs.reduce(0) { runningTotal, batchID in
                        let members = prompts.filter { $0.batchID == batchID }
                        // The stored total is authoritative — members this
                        // device has not read yet still count toward it.
                        let stored = members.compactMap(\.batchTotal).max()
                        return runningTotal + (stored ?? members.count)
                    }
                }()
                let batchCompleted: Int = {
                    guard isBatch, !liveBatchIDs.isEmpty else { return completed.count }
                    let done = liveBatchIDs.reduce(0) { runningTotal, batchID in
                        let members = prompts.filter { $0.batchID == batchID }
                        let total = members.compactMap(\.batchTotal).max() ?? members.count
                        return runningTotal + min(total, Self.progress(through: members))
                    }
                    return BatchProgressFloor.shared.raise(
                        done,
                        for: conversationID,
                        batches: liveBatchIDs
                    )
                }()

                // Check if paused (any active prompt has pauseRequested)
                let isPaused = active.contains(where: { $0.pauseRequested })

                HStack(spacing: 8) {
                    if processing != nil {
                        // Show processing status with spinner
                        ProgressView()
                            .scaleEffect(0.7)
                        #if os(iOS)
                            .progressViewStyle(CircularProgressViewStyle(tint: .purple))
                        #endif
                    } else if isPaused {
                        Image(systemName: "pause.circle.fill")
                            .foregroundColor(.purple)
                            .font(.caption)
                    } else {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .foregroundColor(.purple)
                            .font(.caption)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        if isBatch {
                            Text("Remote: \(batchCompleted)/\(batchTotal)")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                        } else if processing != nil {
                            Text("Remote: processing...")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                        } else {
                            Text("\(active.count) prompt\(active.count == 1 ? "" : "s") queued")
                                .font(.caption)
                                .foregroundColor(.primary)
                        }

                        // The preview itself renders in the message bubble; the
                        // bar only carries the one-line status.
                        if let remote = imageProgressSync.remote[conversationID] {
                            Text(remoteProgressLabel(remote))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }

                        HStack(spacing: 4) {
                            if let proc = processing, let deviceID = proc.assignedDeviceID {
                                let deviceName = deviceID == DeviceIdentification.deviceID
                                    ? DeviceIdentification.deviceName
                                    : (dispatchRegistry.registeredDevices.first(where: { $0.id == deviceID })?.name ?? deviceID)
                                Text("on \(deviceName)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }

                            // Whole-queue ETA: the running generation's own
                            // estimate plus the average of finished runs for
                            // everything still waiting.
                            //
                            // The per-second tick lives in a TimelineView so it
                            // only invalidates this label. Driving it from view
                            // state re-rendered the whole chat once a second,
                            // which slammed shut any menu the user had open.
                            if !isPaused, processing != nil || batchTotal > 1 {
                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    if let eta = QueuedPrompt.QueueETA.estimate(
                                        prompts: prompts,
                                        liveRemaining: DrawThingsProgressStore.shared.progress(for: conversationID)?.estimatedTimeRemaining,
                                        now: context.date
                                    ) {
                                        Text("~\(QueuedPrompt.QueueETA.format(eta)) left")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .monospacedDigit()
                                    }
                                }
                            }
                        }
                    }

                    Spacer()

                    // Pause/Resume button
                    Button(action: {
                        let newPause = !isPaused
                        // Pause/resume ALL prompts in this conversation (including batch siblings)
                        dispatchProcessor.togglePauseActivePrompts(conversationID: conversationID, pause: newPause)
                    }) {
                        Image(systemName: isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.plain)

                    // Cancel/Stop button — cancels ALL prompts for this conversation
                    Button(action: {
                        // Route through the same disk-reading path as every
                        // other Stop. This used to filter `queueItems` — the
                        // in-memory snapshot — and call cancelPrompts directly,
                        // so it missed batch mates, missed anything the
                        // snapshot was stale about, and logged nothing. On a
                        // device holding a large backlog it cancelled a subset
                        // and the banner came straight back.
                        // Stop the PRODUCER first. A template or repeat loop
                        // submits the next prompt whenever the previous one
                        // finishes, and a cancellation counts as finishing —
                        // so cancelling alone removed one item and the loop
                        // queued another straight away.
                        let stoppedProducer = ChatModel.shared.stopLocalExecution(for: conversationID)
                        let cancelled = dispatchProcessor.cancelActivePrompts(conversationID: conversationID)
                        DispatchDiagnosticLog.log("banner stop: producer \(stoppedProducer ? "stopped" : "idle"), \(cancelled) prompt(s) cancelled")
                    }) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.purple.opacity(0.1))
                .cornerRadius(8)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
                // Poll for progress from whichever device is executing.
                .onAppear { refreshImageProgressWatch() }
                .onChange(of: dispatchProcessor.queueItems.count) { _, _ in
                    refreshImageProgressWatch()
                }
                .onDisappear { ImageProgressSync.shared.watch([]) }
            }
        }
    }
}

/// Keeps the banner's completed count from moving backwards.
///
/// Deliberately NOT an ObservableObject: it is read during body evaluation and
/// must never be a source of view invalidation. Same reasoning as the gallery's
/// item cache.
///
/// The floor is scoped to the exact set of batches being reported on, so
/// starting new work in the same conversation begins a fresh count rather than
/// inheriting the previous run's high-water mark.
@MainActor
final class BatchProgressFloor {
    static let shared = BatchProgressFloor()

    private var signatures: [UUID: String] = [:]
    private var floors: [UUID: Int] = [:]

    private init() {}

    func raise(_ value: Int, for conversationID: UUID, batches: Set<UUID>) -> Int {
        let signature = batches.map(\.uuidString).sorted().joined(separator: ",")
        if signatures[conversationID] != signature {
            signatures[conversationID] = signature
            floors[conversationID] = value
            return value
        }
        let floor = max(floors[conversationID] ?? value, value)
        floors[conversationID] = floor
        return floor
    }
}
