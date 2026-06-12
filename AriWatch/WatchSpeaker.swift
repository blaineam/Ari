//
//  WatchSpeaker.swift
//  AriWatch
//
//  Optional spoken replies through the watch speaker (or paired AirPods).
//
//  BUILD 556 USER QA FIX: on watchOS AVSpeechSynthesizer is silent unless
//  a .playback audio session is ACTIVATED before speak() — and activation
//  is asynchronous. The activate-then-speak ordering, first-utterance
//  reliability, and deactivate-after-speech rules live in the shared,
//  unit-tested SpokenReplyEngine; this file is only the AVFoundation glue.
//

import AVFoundation

/// Real AVSpeechSynthesizer adapter.
@MainActor
final class SystemSpokenReplySynthesizer: NSObject, SpokenReplySynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    var onUtteranceFinished: (@MainActor () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speakUtterance(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.1)
        synthesizer.speak(utterance)
    }

    func stopSpeakingNow() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onUtteranceFinished?() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onUtteranceFinished?() }
    }
}

/// Real watch audio-session adapter. `.playback` is deliberate: the user
/// explicitly enabled spoken replies, and playback-category audio plays
/// regardless of silent mode (matching system TTS behavior). `.spokenAudio`
/// mode lets other audio duck/resume around the reply.
@MainActor
final class WatchSpokenReplyAudioSession: SpokenReplyAudioSessionControlling {
    func activatePlayback(_ completion: @escaping @MainActor (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, policy: .default, options: [])
        } catch {
            completion(false)
            return
        }
        // watchOS activation is ASYNC and may complete on any queue —
        // hop back to the main actor before touching the engine.
        session.activate(options: []) { success, error in
            Task { @MainActor in
                completion(success && error == nil)
            }
        }
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Thin facade WatchSessionClient talks to.
@MainActor
final class WatchSpeaker {
    private let engine: SpokenReplyEngine

    init(enabled: Bool = false) {
        engine = SpokenReplyEngine(
            synthesizer: SystemSpokenReplySynthesizer(),
            audioSession: WatchSpokenReplyAudioSession(),
            isEnabled: enabled
        )
    }

    /// Keep in sync with the speak-replies toggle; disabling stops any
    /// current speech and releases the audio session.
    func setEnabled(_ enabled: Bool) {
        engine.setEnabled(enabled)
    }

    func speak(_ text: String) {
        engine.speak(text)
    }

    func stop() {
        engine.stop()
    }
}
