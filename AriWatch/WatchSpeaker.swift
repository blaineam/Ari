//
//  WatchSpeaker.swift
//  AriWatch
//
//  Optional spoken replies through the watch speaker (or paired AirPods).
//
//  BUILD 558 USER QA FIX (ari.watch.spoken-reply, third attempt — REAL root
//  cause): on watchOS, AVSpeechSynthesizer's own playback path is
//  BLUETOOTH-GATED on Series 4+ hardware — with AirPods connected it plays
//  through them, with no Bluetooth audio device it stays SILENT, no matter
//  how the app's AVAudioSession is configured (Apple forums thread 653732;
//  reproducible since watchOS 6). Builds 556/557 only reconfigured the
//  app session (.playback category, then sync setActive with the .default
//  route policy) — the synthesizer never honored it because its internal
//  output path is not the app session.
//
//  The fix: stop letting AVSpeechSynthesizer produce audio at all. The
//  utterance is rendered OFFLINE with synthesizer.write(_:toBufferCallback:)
//  (available since watchOS 6) and the PCM buffers are played through an
//  AVAudioPlayerNode on our own AVAudioEngine — which DOES follow the app's
//  activated .playback/.default-policy session: built-in speaker when no
//  headphones are connected, AirPods automatically when they are (that part
//  is watchOS routing by design).
//
//  Activate-then-speak ordering, first-utterance reliability, and
//  deactivate-after-speech still live in the shared, unit-tested
//  SpokenReplyEngine; this file is only the AVFoundation glue.
//

import AVFoundation
import os
#if ARI_UNIT_TESTS
// Only true when compiled into the unit-test bundle; see WatchSessionClient.swift.
@preconcurrency @testable import Ari
#endif

/// Renders utterances to PCM with AVSpeechSynthesizer.write and plays them
/// through AVAudioEngine on the APP's audio session (see header — direct
/// AVSpeechSynthesizer playback is Bluetooth-gated on watch hardware).
@MainActor
final class SystemSpokenReplySynthesizer: NSObject, SpokenReplySynthesizing {
    private let synthesizer = AVSpeechSynthesizer()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var playerAttached = false
    private var connectedFormat: AVAudioFormat?

    /// Invalidates buffer/completion callbacks of a superseded utterance.
    private var utteranceGeneration = 0
    /// PCM buffers scheduled on the player and not yet fully played.
    private var outstandingBuffers = 0
    /// The synthesizer delivered its final (empty) render buffer.
    private var renderFinished = false
    /// At least one buffer was scheduled for the current utterance.
    private var scheduledAnyBuffer = false

    var onUtteranceFinished: (@MainActor () -> Void)?

    func speakUtterance(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.1)

        utteranceGeneration &+= 1
        let generation = utteranceGeneration
        outstandingBuffers = 0
        renderFinished = false
        scheduledAnyBuffer = false

        WatchSpeakerRouteLog.log("speak start")

        // Offline render → our engine. The callback thread is unspecified;
        // all state lives on the main actor.
        synthesizer.write(utterance) { [weak self] buffer in
            let pcm = (buffer as? AVAudioPCMBuffer).flatMap { $0.frameLength > 0 ? $0 : nil }
            Task { @MainActor [weak self] in
                self?.handleRendered(buffer: pcm, generation: generation)
            }
        }
    }

    func stopSpeakingNow() {
        // Invalidate in-flight render/playback callbacks, silence the player.
        utteranceGeneration &+= 1
        if scheduledAnyBuffer {
            player.stop()
        }
        if engine.isRunning {
            // The session may be deactivated right after this call
            // (SpokenReplyEngine.stop) — stop I/O first.
            engine.stop()
        }
        outstandingBuffers = 0
        renderFinished = false
        scheduledAnyBuffer = false
        // Synchronous "cancelled" signal — the engine suppresses it while
        // replacing an utterance (isReplacingUtterance), exactly like the
        // old didCancel delegate path was meant to behave.
        onUtteranceFinished?()
    }

    // MARK: - Rendering / playback plumbing

    private func handleRendered(buffer: AVAudioPCMBuffer?, generation: Int) {
        guard generation == utteranceGeneration else { return }

        guard let buffer else {
            // Final (empty) buffer: rendering is done.
            renderFinished = true
            if !scheduledAnyBuffer || outstandingBuffers == 0 {
                finishUtterance()
            }
            return
        }

        do {
            try ensureEngineRunning(format: buffer.format)
        } catch {
            WatchSpeakerRouteLog.log("engine start FAILED: \(error.localizedDescription) — dropping utterance")
            renderFinished = true
            finishUtterance()
            return
        }

        if !scheduledAnyBuffer {
            WatchSpeakerRouteLog.log("playback start")
        }
        scheduledAnyBuffer = true
        outstandingBuffers += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == self.utteranceGeneration else { return }
                self.outstandingBuffers -= 1
                if self.renderFinished && self.outstandingBuffers == 0 {
                    self.finishUtterance()
                }
            }
        }
        if !player.isPlaying {
            player.play()
        }
    }

    private func ensureEngineRunning(format: AVAudioFormat) throws {
        if !playerAttached {
            engine.attach(player)
            playerAttached = true
        }
        // Keep the engine alive for the whole utterance: where autoShutdown
        // exists it tears the engine down between scheduled buffers when the
        // player briefly drains, which would clip multi-buffer replies. The
        // property is unavailable on watchOS (the engine doesn't auto-stop
        // there), so this only applies on the platforms that have it; we stop
        // the engine explicitly in finishUtterance / stopSpeakingNow regardless.
        #if !os(watchOS)
        engine.isAutoShutdownEnabled = false
        #endif
        // The mixer/output connection format MUST match the rendered PCM buffer
        // format, or scheduleBuffer silently no-ops (no audio reaches the
        // speaker). The render callback hands us its own format and we connect
        // the player → mainMixer with exactly that.
        if connectedFormat != format {
            engine.connect(player, to: engine.mainMixerNode, format: format)
            connectedFormat = format
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func finishUtterance() {
        // Stop I/O BEFORE the engine deactivates the audio session.
        player.stop()
        engine.stop()
        onUtteranceFinished?()
    }
}

/// Real watch audio-session adapter. This is Apple's documented watch-speaker
/// recipe EXACTLY (mirrors Mi Speaks build 29 RenderedSpeechSynthesizer):
///   • `.playback` category — the user explicitly enabled spoken replies, and
///     playback-category audio plays regardless of silent mode (system TTS
///     behavior).
///   • mode `.default` — NEVER `.spokenAudio`. The speaker recipe uses the
///     default mode; the proven Mi Speaks path that demonstrably reaches the
///     built-in speaker uses `.default`, so we match it byte-for-byte rather
///     than risk a mode-specific routing quirk.
///   • policy `.default` — keeps the BUILT-IN SPEAKER eligible. The
///     `.longFormAudio` policy (and the async Bluetooth-negotiating
///     `activate(options:)` API that goes with it) waits for headphones and
///     never plays through the watch's own speaker.
///   • SYNCHRONOUS `setActive(true)` — never the async activate(options:).
/// Apple confirms there is NO `.speaker` override on watchOS: an app cannot
/// force the built-in speaker while AirPods are connected — watchOS routes to
/// them by design. The decisive test is therefore AirPods DISCONNECTED.
@MainActor
final class WatchSpokenReplyAudioSession: SpokenReplyAudioSessionControlling {
    func activatePlayback(_ completion: @escaping @MainActor (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, policy: .default, options: [])
            try session.setActive(true)
        } catch {
            WatchSpeakerRouteLog.log("session activation FAILED: \(error.localizedDescription)")
            completion(false)
            return
        }
        WatchSpeakerRouteLog.log("session active")
        completion(true)
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Route diagnostics for the spoken-reply pipeline. Uses os.Logger (unified
/// logging) so the route evidence is retrievable from `log show` on device —
/// QA evidence for ari.watch.spoken-reply. NOTE: the watch sim has no
/// Bluetooth, so it always logs "Speaker"; the meaningful evidence comes from
/// the physical watch with AirPods DISCONNECTED.
enum WatchSpeakerRouteLog {
    private static let logger = Logger(subsystem: "com.blaineam.Ari.watchkitapp", category: "tts")

    static func log(_ context: String) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portType.rawValue)(\($0.portName))" }
            .joined(separator: ", ")
        let route = outputs.isEmpty ? "NONE" : outputs
        logger.log("🔊 [WatchSpeaker] \(context, privacy: .public) — route: \(route, privacy: .public)")
    }
}

/// Thin facade WatchSessionClient talks to.
@MainActor
final class WatchSpeaker: WatchSpeaking {
    private let engine: SpokenReplyEngine

    init(enabled: Bool = false) {
        engine = SpokenReplyEngine(
            synthesizer: SystemSpokenReplySynthesizer(),
            audioSession: WatchSpokenReplyAudioSession(),
            isEnabled: enabled
        )
    }

    /// Test seam: a facade over an engine with fake synthesiser and session.
    init(engine: SpokenReplyEngine) {
        self.engine = engine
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
