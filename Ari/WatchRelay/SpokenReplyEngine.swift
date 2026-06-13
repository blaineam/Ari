//
//  SpokenReplyEngine.swift
//  Ari / AriWatch
//
//  The watch's toggle→speak state machine, extracted from WatchSpeaker so
//  it is hermetic-testable from AriTests (compiled into both the iOS app
//  and the watch app; the AVFoundation adapters live in
//  AriWatch/WatchSpeaker.swift).
//
//  WHY THIS EXISTS (build 556 USER QA fix): AVSpeechSynthesizer on watchOS
//  produces NO audible output unless an audio session is configured for
//  .playback and ACTIVATED first — and watchOS session activation is
//  asynchronous. The old WatchSpeaker called synthesizer.speak() directly,
//  so replies "arrived" but the speaker stayed silent. The engine enforces
//  the activate-THEN-speak ordering, holds the latest reply while
//  activation is in flight (first-utterance reliability), and deactivates
//  the session when speech finishes so the watch can duck back to its
//  normal audio behavior.
//

import Foundation

/// Abstraction over AVSpeechSynthesizer so the engine can be tested with a
/// mock (no audio hardware, no AVFoundation state).
@MainActor
protocol SpokenReplySynthesizing: AnyObject {
    /// Fired on the main actor when the current utterance finishes or is
    /// cancelled.
    var onUtteranceFinished: (@MainActor () -> Void)? { get set }
    func speakUtterance(_ text: String)
    func stopSpeakingNow()
}

/// Abstraction over the watch audio session. The real implementation uses
/// AVAudioSession with the .playback category (which plays through the
/// watch speaker / paired AirPods REGARDLESS of silent mode — the correct
/// rule for an explicit user-enabled speak toggle) activated SYNCHRONOUSLY
/// via `setActive(true)` with the `.default` route policy. NOTE (build 558
/// USER QA): the session alone was never enough — AVSpeechSynthesizer's
/// own output path is Bluetooth-gated on watch hardware, so the adapter now
/// renders speech with `write(_:toBufferCallback:)` and plays the PCM
/// through AVAudioEngine on THIS session (see WatchSpeaker.swift header).
/// The completion-based protocol shape is kept so strategies stay swappable.
@MainActor
protocol SpokenReplyAudioSessionControlling: AnyObject {
    /// Configure .playback and activate. The completion MUST be delivered
    /// on the main actor; `true` means the session is active and speech
    /// will be audible.
    func activatePlayback(_ completion: @escaping @MainActor (Bool) -> Void)
    /// Release the session once speech is done.
    func deactivate()
}

/// State machine: idle → activating (async session bring-up, latest reply
/// pending) → speaking → idle (session deactivated). All on the main
/// actor — speaking from a background queue was one of the silent-no-op
/// failure modes.
@MainActor
final class SpokenReplyEngine {
    enum State: Equatable {
        case idle
        case activating
        case speaking
    }

    private(set) var state: State = .idle
    /// Mirrors the user's speak-replies toggle. Turning it off stops any
    /// current/pending speech and releases the session.
    private(set) var isEnabled: Bool

    private let synthesizer: SpokenReplySynthesizing
    private let audioSession: SpokenReplyAudioSessionControlling
    /// The reply waiting for session activation. Latest wins — if another
    /// reply lands while the session is still coming up, speak only the
    /// newest one.
    private var pendingText: String?
    /// Invalidates stale async activation callbacks after stop()/disable.
    private var generation = 0
    /// Suppresses the synthesizer's cancel callback while we replace the
    /// current utterance with a newer one (the session must stay active).
    private var isReplacingUtterance = false

    init(
        synthesizer: SpokenReplySynthesizing,
        audioSession: SpokenReplyAudioSessionControlling,
        isEnabled: Bool = false
    ) {
        self.synthesizer = synthesizer
        self.audioSession = audioSession
        self.isEnabled = isEnabled
        synthesizer.onUtteranceFinished = { [weak self] in
            self?.utteranceFinished()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled {
            stop()
        }
    }

    func speak(_ text: String) {
        guard isEnabled, !text.isEmpty else { return }
        switch state {
        case .speaking:
            // Session already active — replace the current utterance.
            isReplacingUtterance = true
            synthesizer.stopSpeakingNow()
            isReplacingUtterance = false
            synthesizer.speakUtterance(text)
        case .activating:
            // Session bring-up already in flight — newest reply wins.
            pendingText = text
        case .idle:
            pendingText = text
            state = .activating
            let expected = generation
            audioSession.activatePlayback { [weak self] success in
                self?.activationCompleted(success: success, generation: expected)
            }
        }
    }

    func stop() {
        generation &+= 1 // invalidate any in-flight activation
        pendingText = nil
        isReplacingUtterance = true
        synthesizer.stopSpeakingNow()
        isReplacingUtterance = false
        if state != .idle {
            audioSession.deactivate()
            state = .idle
        }
    }

    private func activationCompleted(success: Bool, generation expected: Int) {
        guard expected == generation, state == .activating else { return }
        guard success, isEnabled, let text = pendingText else {
            pendingText = nil
            state = .idle
            if success {
                // Session came up but there is nothing left to say.
                audioSession.deactivate()
            }
            return
        }
        pendingText = nil
        state = .speaking
        synthesizer.speakUtterance(text)
    }

    private func utteranceFinished() {
        guard state == .speaking, !isReplacingUtterance else { return }
        state = .idle
        audioSession.deactivate()
    }
}
