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
        completionHandler = completion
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
    }
    
    var isSpeaking: Bool {
        synthesizer.isSpeaking
    }
    
    // MARK: - AVSpeechSynthesizerDelegate
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        // Pause voice recognition while TTS is speaking
    }
    
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            completionHandler?()
            completionHandler = nil
            // Only resume listening if AI is done AND no more speech is pending
            // Check on next run loop to ensure synthesizer.isSpeaking is updated
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
            if !synthesizer.isSpeaking {
                // All speech is done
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
            completionHandler?()
            completionHandler = nil
            voiceManager?.resumeListeningInConversationMode()
        }
    }
}