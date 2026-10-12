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

import Combine
import Foundation
import WatchConnectivity
import os
#if ARI_UNIT_TESTS
// Only true when this file is compiled into the unit-test bundle (the watch
// target has no Ari module); there the shared relay types come from the app.
@preconcurrency @testable import Ari
#endif

/// Unified-log channel for the watch-side relay client so end-to-end image /
/// text delivery can be traced on-device from Console.app. subsystem
/// com.blaineam.Ari.watchkitapp, category relay.
private enum WatchClientLog {
    static let logger = Logger(subsystem: "com.blaineam.Ari.watchkitapp", category: "relay")
}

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

// MARK: - Transport seam

/// The slice of WCSession the client uses. The watch app talks to the real
/// session through `LiveWatchTransport`; unit tests substitute a fake so the
/// send / queue / timeout / reply paths run without a paired device.
@MainActor
protocol WatchTransport: AnyObject {
    var isReachable: Bool { get }
    var isActivated: Bool { get }
    func activate(delegate: WCSessionDelegate)
    func sendMessage(_ message: [String: Any],
                     replyHandler: (([String: Any]) -> Void)?,
                     errorHandler: ((Error) -> Void)?)
    func transferUserInfo(_ userInfo: [String: Any])
}

@MainActor
final class LiveWatchTransport: WatchTransport {
    private var session: WCSession { WCSession.default }
    var isReachable: Bool { session.isReachable }
    var isActivated: Bool { session.activationState == .activated }

    func activate(delegate: WCSessionDelegate) {
        guard WCSession.isSupported() else { return }
        session.delegate = delegate
        session.activate()
    }

    func sendMessage(_ message: [String: Any],
                     replyHandler: (([String: Any]) -> Void)?,
                     errorHandler: ((Error) -> Void)?) {
        session.sendMessage(message, replyHandler: replyHandler, errorHandler: errorHandler)
    }

    func transferUserInfo(_ userInfo: [String: Any]) {
        session.transferUserInfo(userInfo)
    }
}

/// What the client needs from the spoken-reply facade.
@MainActor
protocol WatchSpeaking: AnyObject {
    func setEnabled(_ enabled: Bool)
    func speak(_ text: String)
    func stop()
}

@MainActor
final class WatchSessionClient: NSObject, ObservableObject {
    @Published private(set) var messages: [WatchChatMessage] = []
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isAwaitingReply = false
    /// Regular iPhone conversation holding the transcript — drives the
    /// "Continue on iPhone" handoff.
    @Published private(set) var conversationID: UUID?
    /// Chat models enabled on the phone (mirrors its catalog: Fortress-
    /// filtered, same list the Shortcuts picker offers). Refreshed whenever
    /// the phone becomes reachable and when the picker opens.
    @Published private(set) var availableModels: [WatchRelayModelInfo] = []
    /// The phone's current selection (what "Automatic" resolves to).
    @Published private(set) var defaultModelID: String?
    /// Model pinned for outgoing questions; nil = Automatic (phone default).
    /// Sticky for the session — matches the Ask Ari picker semantics where
    /// no explicit choice means "the app's current model".
    @Published var selectedModelID: String?
    /// Speak replies aloud through the watch speaker.
    @Published var speakReplies: Bool {
        didSet {
            defaults.set(speakReplies, forKey: "WatchSpeakReplies")
            // The toggle must reach the speaker's state machine — turning
            // it off also stops in-flight speech + releases the session.
            speaker.setEnabled(speakReplies)
        }
    }

    private var assembler = WatchChunkAssembler()
    private var pendingQueue = WatchPendingQuestionQueue()
    private let speaker: WatchSpeaking
    private let transport: WatchTransport?
    private let defaults: UserDefaults
    private let screenshotMode: Bool

    /// How long a LIVE question may go without an ack/chunk before the
    /// transcript shows a retry state instead of waiting forever. Queued
    /// (unreachable-iPhone) questions are exempt — they legitimately wait
    /// for reconnection and already show an explanatory status line.
    static let replyTimeout: TimeInterval = 30

    /// Per-instance so a test can shrink the window; always `replyTimeout` in the app.
    var replyTimeoutOverride: TimeInterval?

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

    /// - Parameters:
    ///   - transport: The WatchConnectivity session. Nil when the platform has
    ///     none (the client then behaves as permanently unreachable).
    init(transport: WatchTransport?,
         speaker: WatchSpeaking,
         defaults: UserDefaults,
         screenshotMode: Bool) {
        self.transport = transport
        self.speaker = speaker
        self.defaults = defaults
        self.screenshotMode = screenshotMode
        self.speakReplies = defaults.bool(forKey: "WatchSpeakReplies")
        super.init()
        // didSet doesn't run for the initial property value — seed the
        // speaker's enabled state from the persisted toggle explicitly.
        speaker.setEnabled(speakReplies)
        if screenshotMode {
            loadScreenshotDemoData()
            return
        }
        activate()
        #if DEBUG
        runQAHooksIfRequested()
        #endif
    }

    /// The app's own wiring: the real session, the real speaker, standard defaults.
    override convenience init() {
        self.init(transport: WCSession.isSupported() ? LiveWatchTransport() : nil,
                  speaker: WatchSpeaker(),
                  defaults: .standard,
                  screenshotMode: Self.isScreenshotMode)
    }

    #if DEBUG
    /// Simulator QA hooks (inert without their launch arguments):
    ///   -AriWatchSpeakTest            speak a canned phrase and log the
    ///                                 audio route (ari.watch.spoken-reply)
    ///   -AriWatchAutoSend <prompt>    send <prompt> once the phone is
    ///                                 reachable (relay end-to-end evidence)
    private func runQAHooksIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-AriWatchSpeakTest") {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                print("🧪 [QA] speak test starting")
                self.speakReplies = true
                self.speaker.speak("Watch speaker route test. One, two, three.")
            }
        }
        if let index = args.firstIndex(of: "-AriWatchAutoSend"), index + 1 < args.count {
            let prompt = args[index + 1]
            Task { @MainActor in
                // Wait (up to 20 s) for the phone to become reachable.
                for _ in 0..<40 where !WCSession.default.isReachable {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                NSLog("🧪 [QA] auto-send (reachable=%@): %@",
                      String(describing: WCSession.default.isReachable), prompt)
                self.send(prompt: prompt)
            }
        }
    }
    #endif

    private func loadScreenshotDemoData() {
        let args = ProcessInfo.processInfo.arguments
        var scene = defaults.string(forKey: "AriScreenshotScene") ?? "chat"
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
        transport?.activate(delegate: self)
    }

    // MARK: - Sending

    func send(prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let request = WatchRelayRequest(
            prompt: trimmed,
            modelEntityID: selectedModelID
        )
        messages.append(WatchChatMessage(id: UUID(), kind: .user, text: trimmed))
        isAwaitingReply = true

        let reachable = transport?.isReachable ?? false
        WatchClientLog.logger.info("sending request \(request.id, privacy: .public) (reachable=\(reachable, privacy: .public))")
        if reachable, let session = transport {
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
            transport?.transferUserInfo(request.dictionary)
            noteUnreachable()
        }
    }

    // MARK: - Model picker

    /// Display name of the model a new question will use right now.
    var selectedModelDisplayName: String? {
        let id = selectedModelID ?? defaultModelID
        return id.flatMap { id in availableModels.first(where: { $0.id == id })?.displayName }
    }

    /// Ask the phone for its enabled chat models. Quietly does nothing
    /// while unreachable — the picker then only offers Automatic, and the
    /// phone falls back to its current selection anyway.
    func refreshAvailableModels() {
        guard !screenshotMode else { return }
        guard let session = transport, session.isActivated, session.isReachable else { return }
        session.sendMessage(
            WatchModelListMessage.request(),
            replyHandler: { [weak self] reply in
                guard let parsed = WatchModelListMessage.parseReply(reply) else { return }
                Task { @MainActor in
                    self?.applyModelList(parsed.models,
                                         defaultModelID: parsed.defaultModelID)
                }
            },
            errorHandler: nil
        )
    }

    func applyModelList(_ models: [WatchRelayModelInfo],
                                defaultModelID: String?) {
        availableModels = models
        self.defaultModelID = defaultModelID
        // The pinned model vanished from the phone's catalog (key removed,
        // model deleted, Fortress) → back to Automatic so the UI never
        // shows a choice the phone would silently override.
        if let selected = selectedModelID, !models.contains(where: { $0.id == selected }) {
            selectedModelID = nil
        }
    }

    private func noteQueuedDelivery(for request: WatchRelayRequest) {
        // Queued questions wait for reconnection — no timeout spinner.
        cancelReplyTimeout(for: request.id)
        pendingQueue.resolve(requestID: request.id)
        pendingQueue.enqueue(request, sentLive: false)
        transport?.transferUserInfo(request.dictionary)
        noteUnreachable()
    }

    // MARK: - Reply timeout / retry (no infinite spinner)

    /// The phone acked: it received the question and is starting model
    /// work. Give it a fresh full timeout window for the first chunk.
    func handleAck(requestID: UUID) {
        guard let pending = pendingQueue.pending.first(where: { $0.request.id == requestID }) else { return }
        armReplyTimeout(for: requestID, prompt: pending.request.prompt)
    }

    private func armReplyTimeout(for requestID: UUID, prompt: String) {
        let timeout = replyTimeoutOverride ?? Self.replyTimeout
        timeoutTasks[requestID]?.cancel()
        timeoutTasks[requestID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.replyTimedOut(requestID: requestID, prompt: prompt)
        }
    }

    private func cancelReplyTimeout(for requestID: UUID) {
        timeoutTasks[requestID]?.cancel()
        timeoutTasks[requestID] = nil
    }

    func replyTimedOut(requestID: UUID, prompt: String) {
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
    func handleIncoming(_ dictionary: [String: Any]) {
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
        NSLog("⌚️ [WatchClient] reply complete (error=%@): %@",
              String(describing: response.isError), String(response.text.prefix(200)))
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
        Task { @MainActor in
            self.isPhoneReachable = self.transport?.isReachable ?? false
            if self.isPhoneReachable { self.refreshAvailableModels() }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.isPhoneReachable = self.transport?.isReachable ?? false
            if self.isPhoneReachable { self.refreshAvailableModels() }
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

    #if os(iOS)
    // Required on iOS only; the unit-test bundle compiles this file for the phone.
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {}
    #endif
}
