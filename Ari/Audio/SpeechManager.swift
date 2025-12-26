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

    func speak(_ text: String, completion: (() -> Void)? = nil) {
        guard !text.isEmpty else { return }
        completionHandler = completion
        isSpeaking = true
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.contains("en")
        }.sorted { lhs, rhs in
            lhs.language.count < rhs.language.count
        }.sorted { lhs, rhs in
            lhs.quality.rawValue > rhs.quality.rawValue
        }.first ?? AVSpeechSynthesisVoice(language: UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first)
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