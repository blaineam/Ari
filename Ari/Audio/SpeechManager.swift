//
//  SpeechManager.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import AVFoundation

@MainActor
class SpeechManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private weak var voiceManager: VoiceManager?
    private var completionHandler: (() -> Void)?
    private var aiResponseComplete = false
    var onAllSpeechComplete: (() -> Void)?

    // Track speaking state ourselves to avoid priority inversion when querying synthesizer.isSpeaking
    // from the main thread (which can cause hangs due to QoS mismatch)
    @Published private(set) var isSpeaking: Bool = false

    // Check if running in preview environment
    private static var isPreview: Bool {
        return ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    override init() {
        super.init()
        // Skip delegate setup in preview environment to prevent initialization failures
        guard !Self.isPreview else {
            print("SpeechManager: Running in preview mode, skipping delegate setup")
            return
        }
        synthesizer.delegate = self
    }

    func setVoiceManager(_ voiceManager: VoiceManager) {
        self.voiceManager = voiceManager
    }

    func setAIResponseComplete(_ complete: Bool) {
        aiResponseComplete = complete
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

    func speak(_ text: String, completion: (() -> Void)? = nil) {
        guard !text.isEmpty else { return }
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
        isSpeaking = false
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

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            isSpeaking = false
            completionHandler?()
            completionHandler = nil
            voiceManager?.resumeListeningInConversationMode()
        }
    }
}