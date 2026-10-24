//
//  CarPlayVoiceSession.swift
//  Ari
//
//  The hands-free conversation loop behind Ari's CarPlay voice experience:
//  listen → think → speak → listen again, until the driver stops it.
//
//  Everything that touches hardware or the network sits behind a small
//  protocol so the loop itself is hermetic-testable (AriTests drives it with
//  mocks): the microphone (`CarPlayListening`), the voice (`CarPlaySpeaking`),
//  the waiting/processing sounds (`CarPlayCuePlaying`) and the model
//  (`CarPlayInferring`). The real adapters live in CarPlayAudio.swift and
//  CarPlayInference.swift; the CarPlay template in CarPlaySceneDelegate.swift
//  only renders `state` and forwards button taps.
//

#if os(iOS)
import Foundation

// MARK: - State

/// What the Voice Control template shows. One state at a time.
enum CarPlayVoiceState: Equatable {
    /// Idle, waiting for the driver to tap Talk.
    case ready
    case listening
    /// The question went out; waiting for the model.
    case thinking
    case speaking
    /// Something the driver has to fix on the iPhone (permission, model). The
    /// text is short enough to be read aloud and shown on the template.
    case unavailable(String)
}

enum CarPlayCue: Equatable {
    /// "I'm listening" — a short rising pair.
    case listening
    /// A soft tick that repeats while the model works.
    case thinkingTick
    /// A short falling pair after an error.
    case failure
}

enum CarPlayListenFailure: Equatable {
    case permissionDenied
    case recognizerUnavailable
    case micBusy
    case other(String)

    var message: String {
        switch self {
        case .permissionDenied:
            return "Allow microphone and speech access for Ari in Settings on your iPhone."
        case .recognizerUnavailable:
            return "Speech recognition isn't available right now."
        case .micBusy:
            return "Ari is already listening on your iPhone."
        case .other(let text):
            return text
        }
    }
}

// MARK: - Seams

@MainActor
protocol CarPlayListening: AnyObject {
    /// Starts capture. `onUtterance` fires once with the finished sentence, or
    /// with an empty string when nothing was said before the quiet timeout.
    func start(
        onUtterance: @escaping @MainActor @Sendable (String) -> Void,
        onFailure: @escaping @MainActor @Sendable (CarPlayListenFailure) -> Void
    )
    func stop()
}

@MainActor
protocol CarPlaySpeaking: AnyObject {
    /// `completion` fires when speech ends naturally, NOT when `stop()` cuts it.
    func speak(_ text: String, completion: @escaping @MainActor @Sendable () -> Void)
    func stop()
}

@MainActor
protocol CarPlayCuePlaying: AnyObject {
    func play(_ cue: CarPlayCue)
    /// Repeats `.thinkingTick` until `stopThinking()`.
    func startThinking()
    func stopThinking()
    /// The conversation as a whole began/ended: hold the car's audio for its
    /// duration so music does not resume between turns.
    func conversationDidStart()
    func conversationDidEnd()
}

@MainActor
protocol CarPlayInferring: AnyObject {
    /// The spoken-ready answer to what the driver said. Throws
    /// `AriIntentError` with a sentence fit to be read aloud.
    func answer(_ utterance: String) async throws -> String
}

// MARK: - Session

@MainActor
final class CarPlayVoiceSession {
    /// Silent listens in a row before the session returns to `.ready` instead
    /// of listening forever to an empty car.
    static let maxSilentListens = 2

    private(set) var state: CarPlayVoiceState = .ready {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((CarPlayVoiceState) -> Void)?

    private let listener: CarPlayListening
    private let speaker: CarPlaySpeaking
    private let cues: CarPlayCuePlaying
    private let inference: CarPlayInferring

    /// Invalidates callbacks from a turn that was stopped or superseded.
    private var generation = 0
    private var silentListens = 0
    private var inferenceTask: Task<Void, Never>?
    private var conversationActive = false

    init(
        listener: CarPlayListening,
        speaker: CarPlaySpeaking,
        cues: CarPlayCuePlaying,
        inference: CarPlayInferring
    ) {
        self.listener = listener
        self.speaker = speaker
        self.cues = cues
        self.inference = inference
    }

    // MARK: Commands (template buttons + scene lifecycle)

    /// Begin (or restart) the hands-free loop.
    func talk() {
        silentListens = 0
        setConversationActive(true)
        beginListening()
    }

    /// Stop everything and return to `.ready`.
    func stop() {
        halt()
        setConversationActive(false)
        state = .ready
    }

    /// While Ari is speaking: cut the answer short and listen right away.
    func skip() {
        guard state == .speaking else { return }
        speaker.stop()
        silentListens = 0
        beginListening()
    }

    /// Scene went away (car disconnected / app closed): release everything.
    func teardown() {
        stop()
    }

    private func setConversationActive(_ active: Bool) {
        guard active != conversationActive else { return }
        conversationActive = active
        if active { cues.conversationDidStart() } else { cues.conversationDidEnd() }
    }

    // MARK: Loop

    private func halt() {
        generation &+= 1
        inferenceTask?.cancel()
        inferenceTask = nil
        listener.stop()
        speaker.stop()
        cues.stopThinking()
    }

    private func beginListening() {
        halt()
        let turn = generation
        state = .listening
        cues.play(.listening)
        listener.start(
            onUtterance: { [weak self] text in
                guard let self, turn == self.generation else { return }
                self.heard(text, turn: turn)
            },
            onFailure: { [weak self] failure in
                guard let self, turn == self.generation else { return }
                self.fail(failure.message)
            }
        )
    }

    private func heard(_ text: String, turn: Int) {
        let utterance = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !utterance.isEmpty else {
            silentListens += 1
            if silentListens >= Self.maxSilentListens {
                stop()
            } else {
                beginListening()
            }
            return
        }
        silentListens = 0
        state = .thinking
        cues.startThinking()
        inferenceTask = Task { [weak self] in
            guard let self else { return }
            let reply: String
            do {
                reply = try await self.inference.answer(utterance)
            } catch is CancellationError {
                return
            } catch {
                guard turn == self.generation else { return }
                let text = (error as? AriIntentError)?.errorDescription
                    ?? "Ari couldn't get an answer. Try again in a moment."
                self.fail(text)
                return
            }
            guard turn == self.generation, !Task.isCancelled else { return }
            self.speakReply(reply, turn: turn)
        }
    }

    private func speakReply(_ reply: String, turn: Int) {
        cues.stopThinking()
        let spoken = CarPlayVoicePolicy.spokenText(from: reply)
        guard !spoken.isEmpty else {
            beginListening()
            return
        }
        state = .speaking
        speaker.speak(spoken) { [weak self] in
            guard let self, turn == self.generation else { return }
            // Hands-free: the answer is done, the floor is the driver's.
            self.beginListening()
        }
    }

    /// Say what went wrong, then wait for the driver instead of retrying in a
    /// loop (a permission or model problem will not fix itself while driving).
    private func fail(_ message: String) {
        halt()
        let turn = generation
        cues.play(.failure)
        state = .unavailable(message)
        speaker.speak(message) { [weak self] in
            guard let self, turn == self.generation else { return }
            self.setConversationActive(false)
            self.state = .ready
        }
    }
}
#endif
