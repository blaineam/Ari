import Foundation
import SwiftUI

// MARK: - Code Session Sync Payload (written by macOS, read by iOS)

/// Metadata about an active code session on the macOS executor device.
/// Written to iCloud as `CodeSessionSync_<convID>.json` every 3 seconds during execution.
struct CodeSessionSyncPayload: Codable, Equatable {
    var conversationID: UUID
    var executorDeviceID: String
    var isActive: Bool
    var sessionMode: String // "code" or "plan"

    // Iteration tracking
    var currentIterationCount: Int
    var maxIterations: Int

    // Current tool activity
    var currentToolName: String?
    var currentToolSummary: String?

    // Token metrics
    var totalTokens: Int
    var totalCost: Double
    var promptTokens: Int
    var completionTokens: Int
    var toolCallCount: Int

    // Session stats
    var filesModifiedCount: Int
    var commandsRunCount: Int

    // Workspace info
    var workspacePaths: [String]

    // Recent tool activity (last 5 completed + current running)
    var recentToolResults: [ToolActivityItem]?

    // Staleness detection
    var updatedAt: Date

    /// Lightweight representation of a tool result for cross-device sync
    struct ToolActivityItem: Codable, Equatable {
        var tool: String
        var paramSummary: String?
        var success: Bool
        var isRunning: Bool  // true = currently executing, false = completed
    }
}

// MARK: - Remote Code Session Monitor (iOS-side observer)

/// Polls iCloud for code session sync files and exposes the state as published properties.
/// Used on iOS to mirror the macOS executor's code session state for UI display.
@MainActor
class RemoteCodeSessionMonitor: ObservableObject {
    @Published var activeSession: CodeSessionSyncPayload?
    /// Retains last session metrics after session ends so UI can still display cost/tokens
    @Published var lastCompletedSession: CodeSessionSyncPayload?
    /// Retains last known tool activity so it doesn't flicker when a poll returns nil/empty
    @Published var lastKnownToolActivity: [CodeSessionSyncPayload.ToolActivityItem] = []

    /// Accumulated totals across all sessions in this conversation (additive, never resets)
    @Published var accumulatedTokens: Int = 0
    @Published var accumulatedCost: Double = 0.0
    @Published var accumulatedToolCalls: Int = 0

    /// Track the last known values to compute deltas
    private var lastSeenTokens: Int = 0
    private var lastSeenCost: Double = 0.0
    private var lastSeenToolCalls: Int = 0
    /// Track which session we last saw to detect session resets
    private var lastSessionStartTokens: Int = 0

    private var pollingTimer: Timer?
    private var monitoredConversationID: UUID?

    /// Start monitoring a specific conversation's code session state.
    func startMonitoring(conversationID: UUID) {
        // Don't restart if already monitoring this conversation
        if monitoredConversationID == conversationID, pollingTimer != nil { return }

        stopMonitoring()
        monitoredConversationID = conversationID
        // Reset accumulators for new conversation monitoring
        accumulatedTokens = 0
        accumulatedCost = 0.0
        accumulatedToolCalls = 0
        lastSeenTokens = 0
        lastSeenCost = 0.0
        lastSeenToolCalls = 0
        lastSessionStartTokens = 0
        print("📡 [RemoteCodeSession] Started monitoring conversation \(conversationID)")

        // Poll immediately, then every 3 seconds (CloudKit push accelerates when available).
        // The immediate poll is a Task now: pollSyncFile reads iCloud off the
        // main actor, so it can no longer be called synchronously from here.
        Task { @MainActor [weak self] in await self?.pollSyncFile() }
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.pollSyncFile()
            }
        }
    }

    /// Stop monitoring and clear state.
    func stopMonitoring() {
        pollingTimer?.invalidate()
        pollingTimer = nil
        if monitoredConversationID != nil {
            print("📡 [RemoteCodeSession] Stopped monitoring")
        }
        monitoredConversationID = nil
        activeSession = nil
        lastKnownToolActivity = []
    }

    // MARK: - CloudKit Signal Fast Path

    /// Handle a CloudKit code session signal with optional embedded payload.
    /// Fast path: decode payload directly from signal (no iCloud Drive read).
    /// Fallback: poll the sync file from iCloud Drive with retry-after-download.
    func handleCodeSessionSignal(payloadData: Data?) {
        guard monitoredConversationID != nil else { return }

        if let data = payloadData {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let payload = try? decoder.decode(CodeSessionSyncPayload.self, from: data) {
                print("📡 [RemoteCodeSession] Fast path: processing payload from CloudKit signal")
                processPayload(payload)
                return
            }
        }
        // Fallback: read from iCloud Drive file with retry (async to allow download wait)
        Task { @MainActor in
            await pollSyncFileWithRetry()
        }
    }

    /// Poll sync file with retry-after-download for CloudKit signal fallback path
    private func pollSyncFileWithRetry() async {
        guard let conversationID = monitoredConversationID else { return }

        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")
        let fileURL = syncDir.appendingPathComponent("CodeSessionSync_\(conversationID.uuidString).json")

        guard let data = await iCloudRetry.readWithRetry(url: fileURL) else {
            // No sync file — check if session ended
            if activeSession != nil {
                if let lastUpdate = activeSession?.updatedAt,
                   Date().timeIntervalSince(lastUpdate) > 15 {
                    print("📡 [RemoteCodeSession] Session appears ended (no sync file after retry, stale)")
                    lastCompletedSession = activeSession
                    activeSession = nil
                }
            }
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(CodeSessionSyncPayload.self, from: data) else {
            print("📡 [RemoteCodeSession] Failed to decode sync payload after retry")
            return
        }
        processPayload(payload)
    }

    /// Reads the sync file for a conversation. `nonisolated` because
    /// `resourceValues`, `startDownloadingUbiquitousItem` and `Data(contentsOf:)`
    /// are all synchronous FileProvider XPC against iCloud — on the main actor,
    /// on a 3-second timer, that is a UI stall waiting to happen.
    nonisolated private static func readSyncData(for conversationID: UUID) -> Data? {
        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")
        let fileURL = syncDir.appendingPathComponent("CodeSessionSync_\(conversationID.uuidString).json")

        do {
            let rv = try fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
            if rv.isUbiquitousItem == true, rv.ubiquitousItemDownloadingStatus != .current {
                try FileManager.default.startDownloadingUbiquitousItem(at: fileURL)
            }
        } catch {
            // Not an iCloud file or doesn't exist yet — fine
        }
        return try? Data(contentsOf: fileURL)
    }


    /// True while a poll is still in flight; the next tick skips.
    private var pollInFlight = false

    func pollSyncFile() async {
        // Single-flight. A tick that is still waiting on a stalled FileProvider
        // read must not let the next 3-second tick pile another blocking read
        // on top of it — that pile-up is what reached 64 blocked threads and
        // got the app killed by the scene-update watchdog (build 652).
        // Backgrounded on iOS, this poll does nothing: the OS is about to
        // suspend the timers anyway, and a blocking iCloud read started in
        // that window is what the watchdog kills the app for. Foregrounding
        // catches up immediately — see PollingPolicy.
        guard PollingPolicy.allowsPolling else { return }
        guard !pollInFlight else { return }
        pollInFlight = true
        defer { pollInFlight = false }
        guard let conversationID = monitoredConversationID else { return }

        let data = await CloudIO.run {
            Self.readSyncData(for: conversationID)
        }

        guard let data else {
            // No sync file — check if session ended
            if activeSession != nil {
                // Don't clear immediately — file might just not be synced yet
                if let lastUpdate = activeSession?.updatedAt,
                   Date().timeIntervalSince(lastUpdate) > 15 {
                    print("📡 [RemoteCodeSession] Session appears ended (no sync file, stale)")
                    lastCompletedSession = activeSession
                    activeSession = nil
                }
            }
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(CodeSessionSyncPayload.self, from: data) else {
            print("📡 [RemoteCodeSession] Failed to decode sync payload")
            return
        }

        processPayload(payload)
    }

    /// Process a decoded code session payload (shared by fast path and file polling)
    private func processPayload(_ payload: CodeSessionSyncPayload) {
        // Check staleness — if the executor stopped writing, session is over
        if Date().timeIntervalSince(payload.updatedAt) > 15 {
            if activeSession?.isActive == true {
                print("📡 [RemoteCodeSession] Session stale (last update \(Int(Date().timeIntervalSince(payload.updatedAt)))s ago)")
                lastCompletedSession = activeSession ?? payload
            }
            if activeSession != nil { activeSession = nil }
            return
        }

        // Only update @Published property when payload actually changed to avoid unnecessary SwiftUI redraws
        if activeSession != payload {
            // Detect session reset (tokens dropped below what we last saw = new agentic loop)
            if payload.totalTokens < lastSeenTokens {
                // New session started — add the previous session's final values to accumulated
                // (already handled by lastCompletedSession path, but just in case)
                lastSessionStartTokens = 0
                lastSeenTokens = 0
                lastSeenCost = 0.0
                lastSeenToolCalls = 0
            }

            // Update accumulated totals: track the delta from last known values
            if payload.totalTokens > lastSeenTokens {
                accumulatedTokens += (payload.totalTokens - lastSeenTokens)
            }
            if payload.totalCost > lastSeenCost {
                accumulatedCost += (payload.totalCost - lastSeenCost)
            }
            if payload.toolCallCount > lastSeenToolCalls {
                accumulatedToolCalls += (payload.toolCallCount - lastSeenToolCalls)
            }
            lastSeenTokens = payload.totalTokens
            lastSeenCost = payload.totalCost
            lastSeenToolCalls = payload.toolCallCount

            // Preserve tool activity — only update if new data is non-empty
            // (prevents flickering when a partial iCloud read returns nil for recentToolResults)
            if let activity = payload.recentToolResults, !activity.isEmpty {
                lastKnownToolActivity = activity
            }

            activeSession = payload
        }
    }

    // MARK: - Computed Display Helpers

    /// The session to use for display — active if running, otherwise last completed
    private var displaySession: CodeSessionSyncPayload? {
        activeSession ?? lastCompletedSession
    }

    var tokenDisplay: String {
        let tokens = accumulatedTokens
        guard tokens > 0 else { return "" }
        if tokens >= 1000 {
            return String(format: "%.1fk tok", Double(tokens) / 1000.0)
        }
        return "\(tokens) tok"
    }

    var costDisplay: String {
        guard accumulatedCost > 0.0001 else { return "" }
        return String(format: "$%.3f", accumulatedCost)
    }

    var iterationDisplay: String {
        guard let session = displaySession else { return "" }
        return "\(session.currentIterationCount)/\(session.maxIterations)"
    }

    var currentToolDisplay: String {
        guard let session = activeSession else { return "" }
        if let summary = session.currentToolSummary, !summary.isEmpty {
            return summary
        }
        if let name = session.currentToolName, !name.isEmpty {
            return name
        }
        return ""
    }

    var isSessionActive: Bool {
        activeSession?.isActive == true
    }

    var sessionMode: String {
        activeSession?.sessionMode ?? "code"
    }
}
