//
//  WatchSessionClient.swift
//  AriWatch
//
//  Watch-side WCSession wrapper. Sends questions to the paired iPhone
//  (live sendMessage when reachable, queued transferUserInfo otherwise)
//  and coalesces the sequence-numbered reply chunks streamed back.
//  All framing/assembly logic lives in WatchRelayProtocol.swift (shared
//  with the iOS target, unit tested there) — this class is thin glue.
//

import Foundation
import WatchConnectivity

/// One bubble in the watch transcript.
struct WatchChatMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        case user
        case assistant
        case status
    }

    let id: UUID
    var kind: Kind
    var text: String
    var isError: Bool = false
    var isPending: Bool = false
    var modelName: String?
    /// Set when the reply timed out — the original prompt, so the bubble
    /// can offer a one-tap Retry instead of an infinite spinner.
    var retryPrompt: String?
}

@MainActor
final class WatchSessionClient: NSObject, ObservableObject {
    @Published private(set) var messages: [WatchChatMessage] = []
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isAwaitingReply = false
    /// Regular iPhone conversation holding the transcript — drives the
    /// "Continue on iPhone" handoff.
    @Published private(set) var conversationID: UUID?
    /// Speak replies aloud through the watch speaker.
    @Published var speakReplies = UserDefaults.standard.bool(forKey: "WatchSpeakReplies") {
        didSet {
            UserDefaults.standard.set(speakReplies, forKey: "WatchSpeakReplies")
            // The toggle must reach the speaker's state machine — turning
            // it off also stops in-flight speech + releases the session.
            speaker.setEnabled(speakReplies)
        }
    }

    private var assembler = WatchChunkAssembler()
    private var pendingQueue = WatchPendingQuestionQueue()
    private let speaker = WatchSpeaker()

    /// How long a LIVE question may go without an ack/chunk before the
    /// transcript shows a retry state instead of waiting forever. Queued
    /// (unreachable-iPhone) questions are exempt — they legitimately wait
    /// for reconnection and already show an explanatory status line.
    static let replyTimeout: TimeInterval = 30

    /// Per-request timeout timers. Re-armed by the phone's ack and by
    /// every streamed chunk (progress = the phone is alive); cancelled on
    /// completion or fallback to the queued path.
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]

    /// App Store screenshot automation (mirrors the iOS app's
    /// AriScreenshotMode): canned fictional transcript, no WCSession, no
    /// speech. `-AriScreenshotScene queued` shows the offline-queued state.
    static var isScreenshotMode: Bool {
        ProcessInfo.processInfo.arguments.contains("-AriScreenshotMode")
            || UserDefaults.standard.bool(forKey: "AriScreenshotMode")
    }

    override init() {
        super.init()
        // didSet doesn't run for the initial property value — seed the
        // speaker's enabled state from the persisted toggle explicitly.
        speaker.setEnabled(speakReplies)
        if Self.isScreenshotMode {
            loadScreenshotDemoData()
            return
        }
        activate()
    }

    private func loadScreenshotDemoData() {
        let args = ProcessInfo.processInfo.arguments
        var scene = UserDefaults.standard.string(forKey: "AriScreenshotScene") ?? "chat"
        if let i = args.firstIndex(of: "-AriScreenshotScene"), i + 1 < args.count {
            scene = args[i + 1]
        }
        switch scene {
        case "queued":
            isPhoneReachable = false
            messages = [
                WatchChatMessage(id: UUID(), kind: .user,
                                 text: "Draft a packing list for a weekend of stargazing"),
                WatchChatMessage(id: UUID(), kind: .status,
                                 text: "iPhone unreachable — your question is queued and Ari will answer when it reconnects."),
            ]
        default: // "chat"
            isPhoneReachable = true
            messages = [
                WatchChatMessage(id: UUID(), kind: .user,
                                 text: "What bird screeches at night instead of hooting?"),
                WatchChatMessage(id: UUID(), kind: .assistant,
                                 text: "That's most likely a Barn Owl — it gives a long, eerie screech rather than a hoot.",
                                 modelName: "Apple Intelligence"),
            ]
        }
    }

    private func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // MARK: - Sending

    func send(prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let request = WatchRelayRequest(prompt: trimmed)
        messages.append(WatchChatMessage(id: UUID(), kind: .user, text: trimmed))
        isAwaitingReply = true

        let session = WCSession.default
        if session.isReachable {
            pendingQueue.enqueue(request, sentLive: true)
            // DELIVERY FIX (build 553 USER QA): this sendMessage MUST carry
            // a reply handler. WCSession routes a nil-replyHandler message
            // to the peer's no-reply `didReceiveMessage` delegate method —
            // which the iPhone does not implement — so live questions were
            // never delivered to the relay router; only the error-handler
            // fallback ever answered, as a slow queued transfer. With a
            // reply handler, the phone's replyHandler delegate method runs
            // and acks BEFORE starting any model work.
            session.sendMessage(
                request.dictionary,
                replyHandler: { [weak self] reply in
                    let acked = WatchRelayAckFrame.requestID(fromReply: reply) ?? request.id
                    Task { @MainActor in
                        self?.handleAck(requestID: acked)
                    }
                },
                errorHandler: { [weak self] _ in
                    // Live send failed — fall back to the queued path.
                    Task { @MainActor in
                        self?.noteQueuedDelivery(for: request)
                    }
                }
            )
            armReplyTimeout(for: request.id, prompt: trimmed)
        } else {
            pendingQueue.enqueue(request, sentLive: false)
            session.transferUserInfo(request.dictionary)
            noteUnreachable()
        }
    }

    private func noteQueuedDelivery(for request: WatchRelayRequest) {
        // Queued questions wait for reconnection — no timeout spinner.
        cancelReplyTimeout(for: request.id)
        pendingQueue.resolve(requestID: request.id)
        pendingQueue.enqueue(request, sentLive: false)
        WCSession.default.transferUserInfo(request.dictionary)
        noteUnreachable()
    }

    // MARK: - Reply timeout / retry (no infinite spinner)

    /// The phone acked: it received the question and is starting model
    /// work. Give it a fresh full timeout window for the first chunk.
    private func handleAck(requestID: UUID) {
        guard let pending = pendingQueue.pending.first(where: { $0.request.id == requestID }) else { return }
        armReplyTimeout(for: requestID, prompt: pending.request.prompt)
    }

    private func armReplyTimeout(for requestID: UUID, prompt: String) {
        timeoutTasks[requestID]?.cancel()
        timeoutTasks[requestID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.replyTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.replyTimedOut(requestID: requestID, prompt: prompt)
        }
    }

    private func cancelReplyTimeout(for requestID: UUID) {
        timeoutTasks[requestID]?.cancel()
        timeoutTasks[requestID] = nil
    }

    private func replyTimedOut(requestID: UUID, prompt: String) {
        timeoutTasks[requestID] = nil
        // Already answered (or already failed over to the queued path)?
        guard pendingQueue.resolve(requestID: requestID) != nil else { return }
        assembler.discard(requestID: requestID)
        isAwaitingReply = !pendingQueue.isEmpty
        upsertAssistantBubble(
            id: requestID,
            text: "No reply from your iPhone. Open Ari on iPhone to make sure it can answer, then retry.",
            pending: false,
            isError: true,
            modelName: nil
        )
        if let index = messages.firstIndex(where: { $0.id == requestID }) {
            messages[index].retryPrompt = prompt
        }
    }

    /// Re-send a timed-out question (replaces the error bubble with a
    /// fresh request).
    func retry(messageID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              let prompt = messages[index].retryPrompt else { return }
        messages.remove(at: index)
        send(prompt: prompt)
    }

    private func noteUnreachable() {
        let text = "iPhone unreachable — your question is queued and Ari will answer when it reconnects."
        if messages.last?.kind != .status || messages.last?.text != text {
            messages.append(WatchChatMessage(id: UUID(), kind: .status, text: text))
        }
    }

    // MARK: - Receiving

    /// Progressive rendering: each chunk updates the assistant bubble for
    /// its request with the text received so far; the completing chunk
    /// finalizes the bubble.
    private func handleIncoming(_ dictionary: [String: Any]) {
        guard let chunk = WatchRelayChunk(dictionary: dictionary) else { return }
        if let response = assembler.ingest(chunk) {
            complete(with: response)
        } else {
            // Streaming progress — the phone is alive, extend the timeout.
            if let pending = pendingQueue.pending.first(where: { $0.request.id == chunk.requestID }) {
                armReplyTimeout(for: chunk.requestID, prompt: pending.request.prompt)
            }
            let partial = assembler.partialText(for: chunk.requestID)
            upsertAssistantBubble(id: chunk.requestID, text: partial, pending: true, isError: false, modelName: nil)
        }
    }

    private func complete(with response: WatchChunkAssembler.AssembledResponse) {
        cancelReplyTimeout(for: response.requestID)
        pendingQueue.resolve(requestID: response.requestID)
        isAwaitingReply = !pendingQueue.isEmpty
        if let conversationID = response.conversationID {
            self.conversationID = conversationID
        }
        upsertAssistantBubble(
            id: response.requestID,
            text: response.text,
            pending: false,
            isError: response.isError,
            modelName: response.modelName
        )
        if speakReplies, !response.isError {
            speaker.speak(response.text)
        }
    }

    private func upsertAssistantBubble(id: UUID, text: String, pending: Bool, isError: Bool, modelName: String?) {
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index].text = text
            messages[index].isPending = pending
            messages[index].isError = isError
            messages[index].modelName = modelName
            if !isError {
                // A real (late) answer supersedes any timeout retry state.
                messages[index].retryPrompt = nil
            }
        } else {
            messages.append(WatchChatMessage(
                id: id,
                kind: .assistant,
                text: text,
                isError: isError,
                isPending: pending,
                modelName: modelName
            ))
        }
    }

    func stopSpeaking() {
        speaker.stop()
    }
}

// MARK: - WCSessionDelegate

extension WatchSessionClient: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPhoneReachable = reachable
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPhoneReachable = reachable
        }
    }

    /// Live streamed chunks.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.handleIncoming(message)
        }
    }

    /// Queued answers delivered after a reconnect.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in
            self.handleIncoming(userInfo)
        }
    }
}
