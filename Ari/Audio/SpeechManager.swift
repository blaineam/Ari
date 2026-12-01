//
//  SpeechManager.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import AVFoundation

@MainActor
class SpeechManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let synthesizer: AVSpeechSynthesizer
    private let bridge: MiSpeaksBridge
    private weak var voiceManager: VoiceManager?
    private var completionHandler: (() -> Void)?
    private var aiResponseComplete = false
    var onAllSpeechComplete: (() -> Void)?

    // MARK: Neural replies
    //
    // Mi Speaks renders to a file rather than speaking live, which is why chat
    // replies used the system voice: a reply arrives a sentence at a time and is
    // read as it streams, and a renderer that must see the whole sentence before
    // it starts cannot do that. So when neural replies are on, the chunks are
    // held rather than spoken, and the whole reply is rendered once at the end.
    // That trades the first word arriving immediately for the whole answer
    // arriving in a far better voice — a trade worth offering, and worth being
    // able to turn off, which is what the setting is for.

    /// Text that is not yet a whole sentence, so cannot be rendered yet.
    private var pendingText = ""
    /// Whole sentences waiting their turn to be rendered, in order.
    private var renderQueue: [String] = []
    /// Rendered clips waiting to be played, in order.
    private var playQueue: [URL] = []
    private var renderTask: Task<Void, Never>?
    private var replyFinished = false
    /// Set when a render fails: the rest of this reply is spoken live rather
    /// than half of it arriving in one voice and half in another.
    private var abandonedNeural = false
    private var replyPlayer: AVAudioPlayer?

    // MARK: Cloud replies
    //
    // An ElevenLabs voice uses the same sentence queue as a Mi Speaks one; only
    // the renderer differs.

    private let injectedCloudVoice: CloudVoiceRendering?
    private var cloudVoice: CloudVoiceRendering { injectedCloudVoice ?? ElevenLabsVoiceStore.shared }
    private enum ReplyRenderer { case miSpeaks, cloud }
    /// Chosen when a reply starts queueing and kept to its end, so one reply is
    /// not read in two voices.
    private var replyRenderer: ReplyRenderer?
    /// Set by any part of a reply that came from a private conversation. Such
    /// text is never sent to a cloud voice.
    private var replyIsPrivate = false
    private enum ReplyError: Error { case staysOnDevice }

    /// A file per sentence, because several exist at once now: one playing
    /// while the next is still being rendered. Each is deleted the moment it
    /// has been heard.
    private static func replyFile(_ fileExtension: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-reply-\(UUID().uuidString).\(fileExtension)")
    }

    /// Splits off every complete sentence, leaving the rest in the buffer.
    ///
    /// Waiting for the whole reply before speaking any of it put a pause at the
    /// front of every answer. Rendering sentence by sentence and playing the
    /// first while the second is still being made removes almost all of it: the
    /// only wait left is for one sentence, and the rest is hidden behind
    /// playback — the same trick Mi Speaks uses on its own documents.
    ///
    /// Deliberately conservative about what ends a sentence, because the cost
    /// of being wrong is a sentence cut in half and read as two — which sounds
    /// worse than starting slightly later. A terminator must be followed by
    /// whitespace, which takes care of "3.5"; and the word it ends must not be
    /// an abbreviation, which takes care of "e.g. this one" — tested, because
    /// the first version of this split that into "Use a tool, e.g." and "this
    /// one." and the comment claiming otherwise was simply wrong.
    static func drainSentences(from buffer: inout String) -> [String] {
        var sentences: [String] = []
        var start = buffer.startIndex
        var index = buffer.startIndex

        while index < buffer.endIndex {
            let character = buffer[index]
            let next = buffer.index(after: index)
            if character == "." || character == "!" || character == "?" || character == "\n" {
                let atEnd = next == buffer.endIndex
                let followedByBreak = !atEnd && (buffer[next].isWhitespace)
                if followedByBreak, !Self.endsInAbbreviation(buffer[start...index]) {
                    let sentence = String(buffer[start...index])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sentence.isEmpty { sentences.append(sentence) }
                    start = next
                }
            }
            index = next
        }
        buffer = String(buffer[start...])
        return sentences
    }

    /// Whether the full stop just seen belongs to an abbreviation rather than
    /// to the end of a sentence.
    ///
    /// Two tests, both cheap. A word carrying an internal full stop — "e.g.",
    /// "i.e.", "U.S." — is an abbreviation by construction. The rest is a short
    /// list of the titles and units that end in a period and are followed by
    /// more of the same sentence.
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "mt",
        "vs", "etc", "fig", "no", "approx", "est", "inc", "ltd", "co"
    ]

    static func endsInAbbreviation(_ candidate: Substring) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(".") else { return false }
        guard let word = trimmed.split(separator: " ").last else { return false }
        let body = word.dropLast()
        if body.contains(".") { return true }
        return abbreviations.contains(
            body.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        )
    }

    static let neuralRepliesKey = "Speech_NeuralReplies"

    /// Whether this reply should be rendered rather than spoken live.
    private var usesNeuralReplies: Bool {
        guard UserDefaults.standard.object(forKey: Self.neuralRepliesKey) as? Bool ?? true,
              UserDefaults.standard.object(forKey: "Speech_PreferMiSpeaks") as? Bool ?? true
        else { return false }
        return bridge.availability.isReady
    }

    // Track speaking state ourselves to avoid priority inversion when querying synthesizer.isSpeaking
    // from the main thread (which can cause hangs due to QoS mismatch)
    @Published private(set) var isSpeaking: Bool = false

    // Check if running in preview environment
    private static var isPreview: Bool {
        return ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    /// - Parameters:
    ///   - synthesizer: The system synthesiser. Tests pass a subclass that
    ///     records utterances instead of making sound.
    ///   - bridge: Where neural renders come from. Tests pass one over a temp
    ///     container.
    ///   - cloudVoice: The ElevenLabs voice. Tests pass a recording one.
    init(synthesizer: AVSpeechSynthesizer? = nil,
         bridge: MiSpeaksBridge? = nil,
         cloudVoice: CloudVoiceRendering? = nil) {
        self.injectedCloudVoice = cloudVoice
        self.synthesizer = synthesizer ?? AVSpeechSynthesizer()
        self.bridge = bridge ?? MiSpeaksBridge.shared
        super.init()
        // Skip delegate setup in preview environment to prevent initialization failures
        guard !Self.isPreview else {
            print("SpeechManager: Running in preview mode, skipping delegate setup")
            return
        }
        self.synthesizer.delegate = self
    }

    func setVoiceManager(_ voiceManager: VoiceManager) {
        self.voiceManager = voiceManager
    }

    func setAIResponseComplete(_ complete: Bool) {
        aiResponseComplete = complete
        guard complete else {
            // A new turn. Forget the last reply's choices once it has drained.
            if renderTask == nil, renderQueue.isEmpty, playQueue.isEmpty, replyPlayer == nil {
                pendingText = ""
                replyFinished = false
                abandonedNeural = false
                replyRenderer = nil
                replyIsPrivate = false
            }
            return
        }
        replyFinished = true
        // Whatever never reached a full stop is still worth saying.
        let tail = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingText = ""
        if !tail.isEmpty { renderQueue.append(tail) }
        pumpRenderQueue()
        finishIfDone()
    }

    // MARK: - Voice selection (cached)

    /// `AVSpeechSynthesisVoice.speechVoices()` is not a cheap accessor: on iOS 27
    /// it goes through TextToSpeech/AXCoreUtilities, which does its own
    /// `DispatchSemaphore.wait` internally (`axUnsafeForcedSync`). Calling it on
    /// every `speak()` blocked the main thread for ~2.5s each time a bot response
    /// finished — caught on device as:
    ///     semaphore_wait_trap → axUnsafeForcedSync → TextToSpeech
    ///       → SpeechManager.speak → ChatView.resetStateAfterBotFinishes
    /// The installed voice set does not change while the app runs, so resolve it
    /// once and reuse. `warmVoiceCache()` does the first resolve off the main
    /// thread so even the first utterance doesn't pay for it.
    nonisolated private static let voiceLock = NSLock()
    nonisolated(unsafe) private static var cachedVoice: AVSpeechSynthesisVoice?
    nonisolated(unsafe) private static var voiceResolved = false

    /// The identifier of a voice the user picked, if they picked one.
    nonisolated static let chosenVoiceKey = "Speech_VoiceIdentifier"

    /// Voices worth offering, best first.
    ///
    /// Sorted by quality rather than alphabetically because the difference
    /// between a premium voice and a compact one is the whole reason anyone
    /// opens this list.
    nonisolated static func availableVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().sorted { lhs, rhs in
            if lhs.quality.rawValue != rhs.quality.rawValue {
                return lhs.quality.rawValue > rhs.quality.rawValue
            }
            return lhs.name < rhs.name
        }
    }

    nonisolated private static func resolveVoice() -> AVSpeechSynthesisVoice? {
        // A voice the user chose wins, when it is still installed — voices can
        // be removed in System Settings after being picked here.
        if let chosen = UserDefaults.standard.string(forKey: chosenVoiceKey),
           let voice = AVSpeechSynthesisVoice(identifier: chosen) {
            return voice
        }
        return AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.contains("en")
        }.sorted { lhs, rhs in
            lhs.language.count < rhs.language.count
        }.sorted { lhs, rhs in
            lhs.quality.rawValue > rhs.quality.rawValue
        }.first ?? AVSpeechSynthesisVoice(language: UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first)
    }

    /// Drops the cached voice so a new choice takes effect without a relaunch.
    nonisolated static func forgetResolvedVoice() {
        voiceLock.lock()
        cachedVoice = nil
        voiceResolved = false
        voiceLock.unlock()
    }

    nonisolated static func preferredVoice() -> AVSpeechSynthesisVoice? {
        voiceLock.lock()
        if voiceResolved {
            let voice = cachedVoice
            voiceLock.unlock()
            return voice
        }
        voiceLock.unlock()

        // Cold — resolve inline this once rather than speak with no voice.
        let voice = resolveVoice()
        voiceLock.lock()
        cachedVoice = voice
        voiceResolved = true
        voiceLock.unlock()
        return voice
    }

    /// Resolve the voice ahead of first use, off the main thread.
    nonisolated static func warmVoiceCache() {
        DispatchQueue.global(qos: .utility).async {
            _ = preferredVoice()
        }
    }

    private func chooseRenderer() -> ReplyRenderer? {
        if !replyIsPrivate, cloudVoice.isReadyForReplies { return .cloud }
        return usesNeuralReplies ? .miSpeaks : nil
    }

    /// - Parameter isPrivate: Whether the text is from a private conversation.
    func speak(_ text: String, isPrivate: Bool = false, completion: (() -> Void)? = nil) {
        guard !text.isEmpty else { return }
        if isPrivate { replyIsPrivate = true }
        if replyRenderer == nil, !abandonedNeural { replyRenderer = chooseRenderer() }

        if replyRenderer != nil, !abandonedNeural {
            // Queued sentence by sentence, so the first one can be rendered and
            // played while the rest is still arriving.
            pendingText += (pendingText.isEmpty ? "" : " ") + text
            renderQueue.append(contentsOf: Self.drainSentences(from: &pendingText))
            isSpeaking = true
            completionHandler = completion
            pumpRenderQueue()
            return
        }

        #if DEBUG
        // Diagnostic: a duplicated reply read aloud means either this is called
        // twice or the synthesizer still has a queued utterance. Log both facts.
        print("🔊 [Speak] len=\(text.count) alreadySpeaking=\(synthesizer.isSpeaking) prefix=\(text.prefix(40))")
        #endif
        completionHandler = completion
        isSpeaking = true
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.preferredVoice()
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.25)
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        synthesizer.stopSpeaking(at: .immediate)
        renderTask?.cancel()
        renderTask = nil
        replyPlayer?.stop()
        replyPlayer = nil
        for file in playQueue { try? FileManager.default.removeItem(at: file) }
        playQueue.removeAll()
        renderQueue.removeAll()
        pendingText = ""
        replyFinished = false
        abandonedNeural = false
        replyRenderer = nil
        replyIsPrivate = false
        isSpeaking = false
    }

    /// Renders queued sentences one at a time, in order.
    ///
    /// Serial on purpose: Mi Speaks renders one thing at a time anyway, and
    /// parallel requests would only race to arrive out of order.
    private func pumpRenderQueue() {
        guard renderTask == nil, !renderQueue.isEmpty, !abandonedNeural else { return }
        renderTask = Task { [weak self] in
            await self?.renderLoop()
            // A cancelled task has been replaced: `renderTask` may already be
            // the next reply's, and is not this one's to clear.
            guard !Task.isCancelled else { return }
            self?.renderTask = nil
            self?.pumpRenderQueue()
            self?.finishIfDone()
        }
    }

    private func renderLoop() async {
        while !renderQueue.isEmpty, !abandonedNeural {
            let sentence = renderQueue.removeFirst()
            do {
                let destination = try await renderToFile(sentence)
                // Stopped while this was rendering: nobody wants to hear it.
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: destination)
                    return
                }
                playQueue.append(destination)
                playNextIfIdle()
            } catch {
                // Stopping cancels the request, which arrives here as an error.
                // It must not be mistaken for a failed voice and read aloud.
                guard !Task.isCancelled else { return }
                // One voice per reply: rather than finish the answer in a
                // different voice from the one it started in, everything still
                // unsaid is handed to the system synthesiser together.
                print("Neural reply unavailable, speaking the rest live: \(error.localizedDescription)")
                abandonedNeural = true
                // That includes the partial sentence still being assembled:
                // nothing will render it now, and leaving it in `pendingText`
                // dropped the end of every reply that fell back mid-stream.
                let unfinished = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
                let remaining = ([sentence] + renderQueue + (unfinished.isEmpty ? [] : [unfinished]))
                    .joined(separator: " ")
                renderQueue.removeAll()
                pendingText = ""
                if !remaining.isEmpty { speakLive(remaining) }
                return
            }
        }
    }

    private func renderToFile(_ sentence: String) async throws -> URL {
        let rate = UserDefaults.standard.object(forKey: "Speech_Rate") as? Double ?? 0.5
        if replyRenderer == .cloud {
            // Checked for every sentence: a private one may have joined, or
            // Fortress Mode or the setting may have changed, mid-reply.
            guard !replyIsPrivate, cloudVoice.isReadyForReplies else { throw ReplyError.staysOnDevice }
            let audio = try await cloudVoice.render(sentence, rate: rate)
            let destination = Self.replyFile("mp3")
            try audio.write(to: destination, options: .atomic)
            return destination
        }
        let rendered = try await bridge.speak(
            sentence,
            voiceID: UserDefaults.standard.string(forKey: "Speech_MiSpeaksVoice"),
            rate: rate
        )
        let destination = Self.replyFile("caf")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: rendered, to: destination)
        return destination
    }

    private func playNextIfIdle() {
        guard replyPlayer == nil, !playQueue.isEmpty else { return }
        let next = playQueue.removeFirst()
        do {
            let player = try AVAudioPlayer(contentsOf: next)
            player.delegate = self
            replyPlayer = player
            isSpeaking = true
            player.play()
        } catch {
            try? FileManager.default.removeItem(at: next)
            playNextIfIdle()
        }
    }

    /// The turn is over only when nothing is left to render, play or say.
    private func finishIfDone() {
        guard replyFinished, replyPlayer == nil, playQueue.isEmpty,
              renderQueue.isEmpty, renderTask == nil, !synthesizer.isSpeaking else { return }
        replyFinished = false
        abandonedNeural = false
        replyRenderer = nil
        replyIsPrivate = false
        finishedSpeaking()
    }

    /// The system synthesiser, bypassing the hold.
    private func speakLive(_ text: String) {
        isSpeaking = true
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.preferredVoice()
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.25)
        synthesizer.speak(utterance)
    }

    // MARK: - AVSpeechSynthesizerDelegate
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            isSpeaking = true
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            completionHandler?()
            completionHandler = nil
            // Only resume listening if AI is done AND no more speech is pending
            // Wait briefly for any queued utterances to start
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds

            // Check if more speech is queued by seeing if isSpeaking is still true
            // (another speak() call would have set it true again)
            // We need to check the synthesizer state here, but do it on a background thread
            // to avoid priority inversion
            let stillSpeaking = await Task.detached {
                synthesizer.isSpeaking
            }.value

            if !stillSpeaking {
                // All speech is done
                isSpeaking = false
                onAllSpeechComplete?()

                if aiResponseComplete {
                    voiceManager?.resumeListeningInConversationMode()
                    aiResponseComplete = false // Reset for next response
                }
            }
        }
    }

    /// The same finish handling the synthesiser's delegate does, for a reply
    /// that was played from a file instead. Conversation mode waits on this to
    /// know its turn is over, so a rendered reply must report it too.
    private func clipFinished() {
        if let played = replyPlayer?.url { try? FileManager.default.removeItem(at: played) }
        replyPlayer = nil
        playNextIfIdle()
        finishIfDone()
    }

    private func finishedSpeaking() {
        replyPlayer = nil
        isSpeaking = false
        completionHandler?()
        completionHandler = nil
        onAllSpeechComplete?()
        if aiResponseComplete {
            voiceManager?.resumeListeningInConversationMode()
            aiResponseComplete = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            isSpeaking = false
            completionHandler?()
            completionHandler = nil
            voiceManager?.resumeListeningInConversationMode()
        }
    }
}

extension SpeechManager {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in clipFinished() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in clipFinished() }
    }
}
