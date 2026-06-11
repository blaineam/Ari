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
        didSet { UserDefaults.standard.set(speakReplies, forKey: "WatchSpeakReplies") }
    }

    private var assembler = WatchChunkAssembler()
    private var pendingQueue = WatchPendingQuestionQueue()
    private let speaker = WatchSpeaker()

    /// App Store screenshot automation (mirrors the iOS app's
    /// AriScreenshotMode): canned fictional transcript, no WCSession, no
    /// speech. `-AriScreenshotScene queued` shows the offline-queued state.
    static var isScreenshotMode: Bool {
        ProcessInfo.processInfo.arguments.contains("-AriScreenshotMode")
            || UserDefaults.standard.bool(forKey: "AriScreenshotMode")
    }

    override init() {
        super.init()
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
                                 text: "That's most likely a Barn Owl — it gives a long, eerie screech rather than a hoot. They hunt silently at night, so the screech is often the only clue one is around.",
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
            session.sendMessage(request.dictionary, replyHandler: nil) { [weak self] _ in
                // Live send failed — fall back to the queued path.
                Task { @MainActor in
                    self?.noteQueuedDelivery(for: request)
                }
            }
        } else {
            pendingQueue.enqueue(request, sentLive: false)
            session.transferUserInfo(request.dictionary)
            noteUnreachable()
        }
    }

    private func noteQueuedDelivery(for request: WatchRelayRequest) {
        pendingQueue.resolve(requestID: request.id)
        pendingQueue.enqueue(request, sentLive: false)
        WCSession.default.transferUserInfo(request.dictionary)
        noteUnreachable()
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
            let partial = assembler.partialText(for: chunk.requestID)
            upsertAssistantBubble(id: chunk.requestID, text: partial, pending: true, isError: false, modelName: nil)
        }
    }

    private func complete(with response: WatchChunkAssembler.AssembledResponse) {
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
