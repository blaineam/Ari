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

                // Batch progress, scoped to THIS conversation and to one
                // deterministic batch.
                //
                // `batchIDs` is a Set, so `.first` returned an arbitrary
                // element — every banner evaluating the same underlying
                // queueItems could land on the same batch, which is why the
                // completed count appeared shared across conversations while
                // the total looked right: the total is read from the stored
                // `batchTotal` field, but the completed count is a COUNT, and a
                // count over the wrong set is wrong in a way a stored field
                // never is. Pick the batch of the oldest still-active prompt —
                // the one this banner is actually reporting on — and count only
                // within this conversation.
                let activeBatchID: UUID? = active
                    .sorted { ($0.batchIndex ?? 0) < ($1.batchIndex ?? 0) }
                    .compactMap(\.batchID)
                    .first
                let batchTotal: Int = {
                    if isBatch, let activeBatchID {
                        let batchPrompts = prompts.filter { $0.batchID == activeBatchID }
                        return batchPrompts.first?.batchTotal ?? batchPrompts.count
                    }
                    return active.count + completed.count
                }()
                let batchCompleted: Int = {
                    if isBatch, let activeBatchID {
                        return prompts.filter {
                            $0.batchID == activeBatchID
                                && $0.conversationID == conversationID
                                && $0.status == .completed
                        }.count
                    }
                    return completed.count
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
