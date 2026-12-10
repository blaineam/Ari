//
//  RemoteApprovalManager.swift
//  Ari
//
//  Syncs tool approval requests between Mac (executor) and iOS (dispatcher)
//  via iCloud Documents. When a code session on Mac needs user approval during
//  remote dispatch, it writes a request file. iOS monitors for these files,
//  shows local notifications, and writes responses back.
//

import Foundation
import CryptoKit
@preconcurrency import UserNotifications

/// Represents a tool approval request synced via iCloud
struct RemoteApprovalRequest: Codable {
    var id: UUID = UUID()
    var conversationID: UUID
    var sourceDeviceID: String       // Device that dispatched the prompt (iOS)
    var executorDeviceID: String     // Device executing the prompt (Mac)
    var executorDeviceName: String   // Human-readable name for notification
    var createdAt: Date = Date()

    /// Pending tool calls needing approval
    var toolCalls: [RemoteToolCall]

    /// Response from the dispatcher (nil = not yet responded)
    var response: ApprovalResponse?

    /// Round 20: HMAC by `executorDeviceID` over the request (see `requestPayload`); the phone shows no request whose signature fails.
    var signature: String? = nil
    /// Round 20: HMAC by `sourceDeviceID` (the dispatcher that answers) over the request AND the answer; the Mac acts on no response whose signature fails.
    var responseSignature: String? = nil

    /// What the executor signs: who, when, and every call (tool, headline, command, path, digest) the request asks to approve.
    var requestPayload: Data {
        var f: [String] = ["ari.approval-request.v1", id.uuidString, conversationID.uuidString, sourceDeviceID, executorDeviceID,
                           Self.signedSeconds(createdAt)]
        for c in toolCalls {
            f += [c.tool, c.description, c.path ?? "-", c.command ?? "-", c.digest ?? "-", c.summary ?? "-", String(c.omittedCharacters ?? -1),
                  c.content ?? "-", c.search ?? "-", c.replace ?? "-"]
        }
        f.append(executorDeviceName)
        return DeviceSigning.canonical(f)
    }
    /// Whole seconds, safe for any decoded Double: a forged `createdAt` of 1e300 must not trap (it simply fails to verify).
    static func signedSeconds(_ date: Date) -> String {
        let t = date.timeIntervalSince1970
        guard t.isFinite, abs(t) < 1e12 else { return "invalid" }
        return String(Int64(t.rounded(.down)))
    }
    /// What the dispatcher signs: the request payload plus the answer.
    func responsePayload(_ answer: ApprovalResponse) -> Data {
        DeviceSigning.canonical(["ari.approval-response.v1", answer.rawValue, DeviceSigning.sha256Hex(requestPayload)])
    }
    var hasValidRequestSignature: Bool {
        DeviceSigning.verify(signature, payload: requestPayload, purpose: .approvalRequest, from: executorDeviceID)
    }
    /// A response is genuine only when it was signed by the dispatcher the request names, for exactly this request and answer.
    var hasValidResponseSignature: Bool {
        guard let response else { return false }
        return DeviceSigning.verify(responseSignature, payload: responsePayload(response), purpose: .approvalResponse, from: sourceDeviceID)
    }

    struct RemoteToolCall: Codable {
        var tool: String
        var description: String      // Human-readable summary (e.g. "Edit src/main.swift")
        var path: String?            // File path for file operations
        var command: String?         // Shell command for run_command
        var content: String?         // Truncated content preview for write_file
        var search: String?          // Search text for edit_file
        var replace: String?         // Replace text for edit_file
        /// Round 10: every OTHER parameter the Mac will run with (patch changes, MCP arguments, the whole browser script, URLs,
        /// remote and branch names), so the card shows what is executed, not only a headline. Optional: older files decode.
        var summary: String?
        /// Characters of the call (content, search, replace, summary) that this record does not carry. Nonzero means the card
        /// is NOT the whole call and the phone must not offer Approve for it.
        var omittedCharacters: Int?
        /// SHA-256 of every parameter of the call, so an approval binds to the exact call and not to a headline.
        var digest: String?
    }

    enum ApprovalResponse: String, Codable {
        case approved
        case approvedAlways          // Approve + enable all auto-approve
        case rejected
    }
}

@MainActor
class RemoteApprovalManager: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = RemoteApprovalManager()

    nonisolated private static let filePrefix = "ApprovalRequest_"

    @Published var pendingRequests: [RemoteApprovalRequest] = []

    private var pollTimer: Timer?

    private override init() {
        super.init()
    }

    /// Set this instance as the UNUserNotificationCenter delegate (iOS only)
    func setupNotificationDelegate() {
        UNUserNotificationCenter.current().delegate = self
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            _ = self.handleNotificationResponse(response)
        }
        completionHandler()
    }

    // MARK: - File Paths

    private func approvalFileURL(for requestID: UUID) -> URL { Self.approvalFileURL(requestID) }

    nonisolated static func approvalFileURL(_ requestID: UUID) -> URL {
        Storage.getCloudURL().appendingPathComponent("\(filePrefix)\(requestID.uuidString).json")
    }

    /// Largest approval request file read back (round 17). A request names a handful of tool calls; anything bigger is not one of ours. The read is
    /// bounded itself, so a file that grows between a size check and the read cannot be pulled into memory whole.
    nonisolated static let maxApprovalFileBytes = 1_048_576
    nonisolated static func boundedApprovalFileData(at url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: maxApprovalFileBytes + 1), d.count <= maxApprovalFileBytes else { return nil }
        return d
    }

    // MARK: - Mac Side: Post Approval Request

    /// Requests this Mac posted and is still waiting on (id and time). A response that arrives for any other id is
    /// not written to disk: a forged CloudKit payload used to be saved as `ApprovalRequest_<id>.json` for any id,
    /// unbounded in size and number, and then synced to every device.
    private var postedRequests: [UUID: Date] = [:]
    /// Round 11: the digests of the calls THIS Mac posted, kept here. A response is bound to this record, never to digests read back from the
    /// shared file (deleting the field from an attacker-writable file used to fall back to the weaker fingerprint).
    private var postedDigestRecord: [UUID: [String]] = [:]
    func postedDigests(for id: UUID) -> [String]? { postedDigestRecord[id] }
    static let maxResponsePayloadBytes = 64 * 1024
    static let maxPendingRequests = 20

    /// Whether a response payload may be written for this request id: posted by this Mac, still fresh, small.
    func acceptsResponse(for id: UUID, payloadBytes: Int, now: Date = Date()) -> Bool {
        guard payloadBytes <= Self.maxResponsePayloadBytes, let posted = postedRequests[id] else { return false }
        return now.timeIntervalSince(posted) < 300
    }

    /// Called on Mac when tool calls need approval during remote dispatch execution.
    /// Writes a request file to iCloud so the dispatcher device (iOS) can respond.
    @discardableResult
    func postApprovalRequest(
        conversationID: UUID,
        sourceDeviceID: String,
        toolCalls: [ToolCall]
    ) -> UUID {
        let remoteToolCalls = toolCalls.map { call -> RemoteApprovalRequest.RemoteToolCall in
            // Truncate content/search/replace to keep the iCloud sync file reasonable
            let maxPreview = 600
            let truncate: (String?) -> String? = { str in
                guard let s = str else { return nil }
                return s.count > maxPreview ? String(s.prefix(maxPreview)) + "..." : s
            }

            let summary = Self.remoteSummary(for: call, previewLimit: maxPreview)
            return RemoteApprovalRequest.RemoteToolCall(
                tool: call.tool,
                description: call.description,
                path: call.parameters["path"],
                command: call.parameters["command"],
                content: truncate(call.parameters["content"]),
                search: truncate(call.parameters["search"]),
                replace: truncate(call.parameters["replace"]),
                summary: summary.text.isEmpty ? nil : summary.text,
                omittedCharacters: summary.omitted,
                digest: Self.digest(of: call)
            )
        }

        var request = RemoteApprovalRequest(
            conversationID: conversationID,
            sourceDeviceID: sourceDeviceID,
            executorDeviceID: DeviceIdentification.deviceID,
            executorDeviceName: DeviceIdentification.deviceName,
            toolCalls: remoteToolCalls
        )
        // Round 20: signed by this device. Without a signing key the request is not posted (the phone would not show it, and nothing would approve it).
        guard let requestSignature = DeviceSigning.sign(request.requestPayload, purpose: .approvalRequest, as: request.executorDeviceID) else {
            print("❌ [RemoteApproval] Not posting approval request: no device signing key (iCloud Keychain unavailable or not synced)")
            return request.id
        }
        request.signature = requestSignature

        postedRequests = postedRequests.filter { Date().timeIntervalSince($0.value) < 300 }
        postedRequests[request.id] = Date()
        postedDigestRecord[request.id] = toolCalls.map { Self.digest(of: $0) }.sorted()
        postedDigestRecord = postedDigestRecord.filter { postedRequests[$0.key] != nil }
        let url = approvalFileURL(for: request.id)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted  // Easier to debug iCloud sync issues
            let data = try encoder.encode(request)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            print("🔔 [RemoteApproval] Posted approval request \(request.id) with \(remoteToolCalls.count) tool call(s):")
            for (i, tc) in remoteToolCalls.enumerated() {
                print("  [\(i)] \(tc.tool): \(tc.description) | cmd=\(tc.command ?? "nil") path=\(tc.path ?? "nil")")
            }
            print("🔔 [RemoteApproval] File size: \(data.count) bytes at \(url.lastPathComponent)")
            // Signal dispatcher device via CloudKit push with embedded payload for instant delivery
            CloudKitSignalService.shared.sendSignal(type: "approval", contextID: request.id.uuidString, payloadJSON: data)
        } catch {
            print("❌ [RemoteApproval] Failed to write approval request: \(error)")
        }
        return request.id
    }

    /// Order-independent fingerprint of what a request asks to approve.
    static func fingerprint(_ calls: [RemoteApprovalRequest.RemoteToolCall]) -> [String] {
        calls.map { "\($0.tool)\u{1F}\($0.command ?? "")\u{1F}\($0.path ?? "")" }.sorted()
    }

    /// SHA-256 over the tool and every parameter (sorted), hex.
    static func digest(of call: ToolCall) -> String {
        var h = SHA256()
        h.update(data: Data(call.tool.utf8))
        for k in call.parameters.keys.sorted() {
            h.update(data: Data([0x1F]))
            h.update(data: Data(k.utf8)); h.update(data: Data([0x1E])); h.update(data: Data((call.parameters[k] ?? "").utf8))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Everything a call carries beyond the fields the card already shows, and how much of it this record cannot hold.
    /// `path`/`command` are carried whole; `content`, `search` and `replace` are cut at `previewLimit` (the cut is counted); every
    /// other parameter goes into the summary (each cut at `valueLimit`, the whole at `totalLimit`; cuts counted).
    static func remoteSummary(for call: ToolCall, previewLimit: Int = 600, valueLimit: Int = 1500, totalLimit: Int = 4000) -> (text: String, omitted: Int) {
        var omitted = 0
        for key in ["content", "search", "replace"] {
            if let v = call.parameters[key], v.count > previewLimit { omitted += v.count - previewLimit }
        }
        var lines: [String] = []
        var used = 0
        // `command` is carried whole by the card only for run_command; for any other tool (an MCP `exec`, a script runner) it is a parameter like the rest.
        let carried: Set<String> = call.tool == "run_command" ? ["path", "command", "content", "search", "replace"] : ["path", "content", "search", "replace"]
        for key in call.parameters.keys.sorted() where !carried.contains(key) {
            let value = call.parameters[key] ?? ""
            var shown = value
            if shown.count > valueLimit { omitted += shown.count - valueLimit; shown = String(shown.prefix(valueLimit)) }
            if used + shown.count > totalLimit {
                let room = max(0, totalLimit - used)
                omitted += shown.count - room
                shown = String(shown.prefix(room))
            }
            used += shown.count
            lines.append("\(key): \(shown)")
        }
        return (lines.joined(separator: "\n"), omitted)
    }

    /// Whether the phone may offer Approve: the whole call is on the card.
    static func cardShowsWholeCall(_ call: RemoteApprovalRequest.RemoteToolCall) -> Bool {
        (call.omittedCharacters ?? 0) == 0 && !(call.description.isEmpty)
    }

    /// Whether a notification may carry the Approve action: only a plain shell command whose text the banner shows in full. A banner
    /// shows the description, so every other tool (a patch, an MCP call, a script, a file write) is reviewed in the app.
    static func notificationMayOfferApprove(_ call: RemoteApprovalRequest.RemoteToolCall) -> Bool {
        guard call.tool == "run_command", cardShowsWholeCall(call), !notificationNeedsFullReview(call.description) else { return false }
        if let cmd = call.command { return !notificationNeedsFullReview(cmd) }
        return true
    }

    /// Round 20: the answer was signed by the dispatcher the request names, over this very request and answer, and the request itself was signed by its
    /// executor. Every consumer of a response file checks this BEFORE `responseApplies`; an unsigned, altered or forged file is never acted on.
    static func responseIsAuthentic(_ request: RemoteApprovalRequest) -> Bool {
        request.response != nil && request.hasValidRequestSignature && request.hasValidResponseSignature
    }

    /// Whether a response file may be applied to the calls pending NOW: it is the very
    /// request this Mac posted (id), still fresh (the 300 s the receiving side already
    /// enforces), for this conversation and executor, and it names exactly the pending
    /// calls. A stale file, or one another device on the account dropped, never approves
    /// a different command that happens to be waiting later.
    static func responseApplies(_ request: RemoteApprovalRequest, postedID: UUID, conversationID: UUID?,
                                executorDeviceID: String, pending: [ToolCall], postedDigests: [String], now: Date = Date()) -> Bool {
        guard request.id == postedID,
              request.executorDeviceID == executorDeviceID,
              request.conversationID == conversationID,
              now.timeIntervalSince(request.createdAt) < 300,
              request.createdAt.timeIntervalSince(now) < 60 else { return false }
        let pendingPrint = pending.map { "\($0.tool)\u{1F}\($0.parameters["command"] ?? "")\u{1F}\($0.parameters["path"] ?? "")" }.sorted()
        guard fingerprint(request.toolCalls) == pendingPrint else { return false }
        // Round 10: the approval is bound to every parameter of the call (the headline and the first 600 characters are not
        // the call). Round 11: bound to the digests THIS Mac recorded when it posted the request, with one for every call; a response
        // file is attacker-writable, so its own digests (or the lack of them) decide nothing.
        let pendingDigests = pending.map { digest(of: $0) }.sorted()
        guard !postedDigests.isEmpty, postedDigests == pendingDigests else { return false }
        let requestDigests = request.toolCalls.compactMap(\.digest).sorted()
        return requestDigests.isEmpty || requestDigests == pendingDigests
    }

    /// Called on Mac to poll for a response to a previously posted request.
    /// Returns the response if found, nil if still waiting.
    func checkForResponse(requestID: UUID) -> RemoteApprovalRequest.ApprovalResponse? {
        let url = approvalFileURL(for: requestID)

        // Force iCloud to download latest version
        evictCachedFile(url)

        guard let data = Self.boundedApprovalFileData(at: url),
              let request = try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data) else {
            return nil
        }

        if let response = request.response {
            // Round 20: a response counts only if the dispatcher named in the request signed it (the file is writable by anything that can write
            // the iCloud container). A forged answer is deleted and ignored; the real one can still arrive.
            guard request.id == requestID, request.hasValidRequestSignature, request.hasValidResponseSignature else {
                print("🔔 [RemoteApproval] Ignored a response for \(requestID): signature missing or invalid")
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            // Clean up the file after reading the response
            try? FileManager.default.removeItem(at: url)
            postedRequests[requestID] = nil
            print("🔔 [RemoteApproval] Got response for \(requestID): \(response.rawValue)")
            return response
        }

        return nil
    }

    /// Remove a stale approval request (e.g. when the session ends)
    func removeRequest(_ requestID: UUID) {
        postedRequests[requestID] = nil
        let url = approvalFileURL(for: requestID)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - iOS Side: Monitor & Respond

    /// Start polling for approval requests targeting this device
    func startMonitoring() {
        guard pollTimer == nil else { return }
        // Poll every 3 seconds (CloudKit push accelerates when available)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForPendingRequests()
            }
        }
        print("🔔 [RemoteApproval] Started monitoring for approval requests")
    }

    func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - CloudKit Signal Fast Path

    /// Handle an approval signal with optional embedded payload.
    /// Fast path: decode approval request directly from CloudKit payload.
    /// Fallback: scan iCloud Drive files via checkForPendingRequests().
    func handleApprovalSignal(_ payloadData: Data?) async {
        if let data = payloadData,
           let request = try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data) {
            let myDeviceID = DeviceIdentification.deviceID

            // Only process requests targeting this device (we're the source/dispatcher)
            if request.sourceDeviceID == myDeviceID, request.response == nil {
                guard request.hasValidRequestSignature else { print("🔔 [RemoteApproval] Ignored an unsigned or forged request"); return }
                // Skip if older than 5 minutes (stale)
                guard Date().timeIntervalSince(request.createdAt) < 300 else { return }

                if !pendingRequests.contains(where: { $0.id == request.id }), pendingRequests.count < Self.maxPendingRequests {
                    print("🔔 [RemoteApproval] Fast path: received request \(request.id) from CloudKit payload")
                    postLocalNotification(for: request)
                    pendingRequests.append(request)
                }
                return
            }

            // Check if this is a response to one of our approval requests (Mac-side)
            // The executor device gets the response payload directly
            if request.executorDeviceID == myDeviceID, request.response != nil {
                guard request.hasValidRequestSignature, request.hasValidResponseSignature else {
                    print("🔔 [RemoteApproval] Ignored a response for \(request.id): signature missing or invalid"); return
                }
                guard acceptsResponse(for: request.id, payloadBytes: data.count) else {
                    print("🔔 [RemoteApproval] Ignored a response for \(request.id): not a request this Mac is waiting on")
                    return
                }
                print("🔔 [RemoteApproval] Fast path: received response for \(request.id) from CloudKit payload")
                // Write to local file so checkForResponse() picks it up on next poll
                let url = approvalFileURL(for: request.id)
                if let responseData = try? JSONEncoder().encode(request) {
                    try? responseData.write(to: url, options: [.atomic, .completeFileProtection])
                }
                return
            }
        }
        // Fallback: scan iCloud Drive files
        await checkForPendingRequests()
    }

    /// Scans the iCloud approval directory and decodes pending requests.
    ///
    /// `nonisolated` because every step here is blocking I/O against iCloud:
    /// directory enumeration, `resourceValues`, `startDownloadingUbiquitousItem`
    /// and `Data(contentsOf:)` all go through FileProvider, which is a
    /// synchronous XPC round-trip. This runs on a 3-second timer, so on the
    /// main actor it stalls the UI exactly like DispatchQueueProcessor did.
    nonisolated private static func loadPendingRequests() -> [RemoteApprovalRequest] {
        let cloudURL = Storage.getCloudURL()
        let fm = FileManager.default

        guard let contents = try? fm.contentsOfDirectory(at: cloudURL, includingPropertiesForKeys: nil) else { return [] }

        // Round 17: bounded count too (a peer able to write the container could plant thousands of files, each re-read every 3 seconds).
        let approvalFiles = Array(contents.filter { $0.lastPathComponent.hasPrefix(Self.filePrefix) }.prefix(200))

        var newRequests: [RemoteApprovalRequest] = []
        let myDeviceID = DeviceIdentification.deviceID

        for fileURL in approvalFiles {
            // Request iCloud download if needed (don't evict — eviction forces expensive re-download)
            do {
                let rv = try fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
                if rv.isUbiquitousItem == true, rv.ubiquitousItemDownloadingStatus != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: fileURL)
                }
            } catch {}

            guard let data = Self.boundedApprovalFileData(at: fileURL) else {   // round 17: bounded read
                print("🔔 [RemoteApproval] Could not read file: \(fileURL.lastPathComponent)")
                continue
            }

            guard let request = try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data) else {
                print("🔔 [RemoteApproval] Decode failed for \(fileURL.lastPathComponent) (\(data.count) bytes)")
                // Try to log what we got for debugging
                if let raw = String(data: data, encoding: .utf8) {
                    print("🔔 [RemoteApproval] Raw content preview: \(String(raw.prefix(300)))")
                }
                continue
            }

            // Only show requests targeting this device (we're the source/dispatcher)
            guard request.sourceDeviceID == myDeviceID else { continue }
            // Round 20: and only requests the executor signed.
            guard request.hasValidRequestSignature else { print("🔔 [RemoteApproval] Ignored an unsigned or forged request file \(fileURL.lastPathComponent)"); continue }

            // Skip if already responded
            guard request.response == nil else { continue }

            // Skip if older than 5 minutes (stale)
            guard Date().timeIntervalSince(request.createdAt) < 300 else {
                try? fm.removeItem(at: fileURL)
                continue
            }

            print("🔔 [RemoteApproval] Loaded request \(request.id) with \(request.toolCalls.count) tool call(s)")
            newRequests.append(request)
        }
        return newRequests
    }


    /// True while a poll is still in flight; the next tick skips.
    private var checkInFlight = false

    func checkForPendingRequests() async {
        // Single-flight. A tick that is still waiting on a stalled FileProvider
        // read must not let the next 3-second tick pile another blocking read
        // on top of it — that pile-up is what reached 64 blocked threads and
        // got the app killed by the scene-update watchdog (build 652).
        // Backgrounded on iOS, this poll does nothing: the OS is about to
        // suspend the timers anyway, and a blocking iCloud read started in
        // that window is what the watchdog kills the app for. Foregrounding
        // catches up immediately — see PollingPolicy.
        guard PollingPolicy.allowsPolling else { return }
        guard !checkInFlight else { return }
        checkInFlight = true
        defer { checkInFlight = false }
        // File scanning/decoding happens off the main actor — see above.
        let newRequests = await CloudIO.run {
            Self.loadPendingRequests()
        }

        // Check for new requests we haven't notified about yet
        let existingIDs = Set(pendingRequests.map { $0.id })
        for request in newRequests where !existingIDs.contains(request.id) {
            postLocalNotification(for: request)
        }

        // Only update @Published property when requests actually changed to avoid unnecessary SwiftUI redraws
        let newIDs = Set(newRequests.map { $0.id })
        let existingIDsSet = Set(pendingRequests.map { $0.id })
        if newIDs != existingIDsSet {
            pendingRequests = newRequests
        }
    }

    /// Write approval response back to iCloud for the Mac to pick up
    func respondToRequest(_ requestID: UUID, response: RemoteApprovalRequest.ApprovalResponse) {
        let url = approvalFileURL(for: requestID)

        guard var request = loadRequest(from: url) else {
            print("❌ [RemoteApproval] Request file not found for \(requestID)")
            return
        }

        // Round 20: only a request the executor signed is answered, and the answer is signed by this device.
        guard request.hasValidRequestSignature, request.sourceDeviceID == DeviceIdentification.deviceID else {
            print("❌ [RemoteApproval] Not answering \(requestID): the request is not signed by its executor")
            pendingRequests.removeAll { $0.id == requestID }
            return
        }
        request.response = response
        guard let answerSignature = DeviceSigning.sign(request.responsePayload(response), purpose: .approvalResponse, as: DeviceIdentification.deviceID) else {
            print("❌ [RemoteApproval] Not answering \(requestID): no device signing key")
            return
        }
        request.responseSignature = answerSignature

        do {
            let data = try JSONEncoder().encode(request)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            print("🔔 [RemoteApproval] Responded to \(requestID): \(response.rawValue)")
            // Signal executor device via CloudKit push with embedded payload for instant delivery
            CloudKitSignalService.shared.sendSignal(type: "approval", contextID: requestID.uuidString, payloadJSON: data)
        } catch {
            print("❌ [RemoteApproval] Failed to write response: \(error)")
        }

        // Remove from pending
        pendingRequests.removeAll { $0.id == requestID }
    }

    private func loadRequest(from url: URL) -> RemoteApprovalRequest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data)
    }

    // MARK: - Local Notifications (iOS)

    /// Test seam: when set, notifications go here instead of the system's
    /// notification center, which can take tens of seconds to answer the first
    /// call from a simulator test host. Always nil in the app.
    var notificationSink: ((UNNotificationRequest) -> Void)?

    /// What the approval notification says. Pure, so the wording for one tool
    /// call, several, and none can be checked without a notification center.
    static func notificationContent(for request: RemoteApprovalRequest) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Ari — Approval Needed"
        content.sound = .default
        content.categoryIdentifier = "REMOTE_TOOL_APPROVAL"
        content.userInfo = ["requestID": request.id.uuidString]
        // A notification shows only the first few lines. A command padded with
        // blank lines or spaces can hide its dangerous tail below the fold while
        // the Approve button sits right there, so anything long or multi-line is
        // flattened, capped, and moved to a category with NO approve action: the
        // person has to open Ari and read the whole thing.
        // Round 10: Approve on a notification only for a plain shell command shown in full; a patch, an MCP call, a browser script or
        // a file write shows a headline on the lock screen and is reviewed in the app.
        let needsReview = request.toolCalls.contains { Self.notificationNeedsFullReview($0.description) || !Self.notificationMayOfferApprove($0) }
        if needsReview { content.categoryIdentifier = Self.reviewCategoryIdentifier }

        if request.toolCalls.isEmpty {
            content.body = "\(request.executorDeviceName): tool calls pending approval"
        } else if request.toolCalls.count == 1 {
            content.body = "\(request.executorDeviceName): \(Self.flattenedForNotification(request.toolCalls[0].description))"
        } else {
            // List each tool call so the notification is useful without opening the app
            let descriptions = request.toolCalls.map { Self.flattenedForNotification($0.description) }.joined(separator: "\n")
            content.body = "\(request.executorDeviceName):\n\(descriptions)"
        }
        return content
    }

    static let reviewCategoryIdentifier = "REMOTE_TOOL_APPROVAL_REVIEW"
    static let notificationDescriptionLimit = 160

    /// True when a tool description is too long, or spans lines or contains
    /// control characters, to be approved safely from a notification.
    static func notificationNeedsFullReview(_ description: String) -> Bool {
        description.count > notificationDescriptionLimit
            || !BannerText.isPlainSingleLine(description, limit: notificationDescriptionLimit)
    }

    /// One line, no control characters, capped, with a visible marker when cut.
    static func flattenedForNotification(_ description: String) -> String {
        var flat = String(description.unicodeScalars.map { scalar -> Character in
            CharacterSet.controlCharacters.contains(scalar) || scalar == "\u{2028}" || scalar == "\u{2029}" ? " " : Character(scalar)
        })
        flat = flat.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        if flat.count > notificationDescriptionLimit {
            flat = String(flat.prefix(notificationDescriptionLimit)) + "… (open Ari to review the full command)"
        } else if description.count != flat.count {
            flat += " (open Ari to review)"
        }
        return flat
    }

    private func postLocalNotification(for request: RemoteApprovalRequest) {
        let content = Self.notificationContent(for: request)

        // Remove previous notification for same request
        let notifID = "remote-approval-\(request.id.uuidString)"
        let notifRequest = UNNotificationRequest(
            identifier: notifID,
            content: content,
            trigger: nil
        )

        if let notificationSink {
            notificationSink(notifRequest)
            return
        }

        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [notifID])
        UNUserNotificationCenter.current().add(notifRequest) { error in
            if let error = error {
                print("❌ [RemoteApproval] Notification error: \(error)")
            } else {
                print("🔔 [RemoteApproval] Posted notification for \(request.toolCalls.count) tool call(s)")
            }
        }
    }

    /// Same alert with no actions: tapping opens the app, where the whole call is shown.
    static func reviewCategory() -> UNNotificationCategory {
        UNNotificationCategory(identifier: reviewCategoryIdentifier, actions: [], intentIdentifiers: [], options: [])
    }

    /// The approval category and its two actions (round 20: no "Always Approve" from a notification), separate from registering
    /// it so the shape can be checked without a notification center.
    static func approvalCategory() -> UNNotificationCategory {
        let approveAction = UNNotificationAction(
            identifier: "REMOTE_APPROVE",
            title: "Approve",
            // Approving runs a command on the Mac: not from a locked screen.
            options: [.authenticationRequired]
        )
        let rejectAction = UNNotificationAction(
            identifier: "REMOTE_REJECT",
            title: "Reject",
            options: [.destructive]
        )

        return UNNotificationCategory(
            identifier: "REMOTE_TOOL_APPROVAL",
            actions: [approveAction, rejectAction],
            intentIdentifiers: [],
            options: []
        )
    }

    /// Register notification categories for remote approval (call once at app launch)
    func registerNotificationCategories() {
        let category = Self.approvalCategory()
        let review = Self.reviewCategory()

        // Merge with existing categories
        UNUserNotificationCenter.current().getNotificationCategories { existing in
            var all = existing
            all.insert(category)
            all.insert(review)
            UNUserNotificationCenter.current().setNotificationCategories(all)
        }
    }

    /// Handle notification action response (called from app delegate / notification handler)
    func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        handleNotificationAction(
            categoryIdentifier: response.notification.request.content.categoryIdentifier,
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier
        )
    }

    /// The decision behind `handleNotificationResponse`, over the three values
    /// it reads — `UNNotificationResponse` has no public initializer, so this
    /// is the part tests can reach.
    func handleNotificationAction(categoryIdentifier: String,
                                  userInfo: [AnyHashable: Any],
                                  actionIdentifier: String) -> Bool {
        guard categoryIdentifier == "REMOTE_TOOL_APPROVAL" else {
            return false
        }

        guard let requestIDString = userInfo["requestID"] as? String,
              let requestID = UUID(uuidString: requestIDString) else {
            return false
        }

        let approval: RemoteApprovalRequest.ApprovalResponse
        switch actionIdentifier {
        case "REMOTE_APPROVE":
            approval = .approved
        case "REMOTE_ALWAYS_APPROVE":
            approval = .approvedAlways
        case "REMOTE_REJECT":
            approval = .rejected
        default:
            // Default tap — open app. User can approve from UI.
            return true
        }

        respondToRequest(requestID, response: approval)
        return true
    }

    // MARK: - iCloud Cache Eviction

    private func evictCachedFile(_ url: URL) {
        try? FileManager.default.evictUbiquitousItem(at: url)
    }
}
