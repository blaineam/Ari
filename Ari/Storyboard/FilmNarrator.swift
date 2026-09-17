//
//  FilmNarrator.swift
//  Ari
//
//  Saying the narration out loud.
//
//  A shot has carried a narration field since the storyboard model was written,
//  and nothing ever read it: the comment beside it said "nothing generates audio
//  yet", which was true when Draw Things was the only engine and stopped being
//  true the moment a cloud generator returned a clip with a soundtrack. So the
//  field was a promise the app never kept — you could write the line, see it in
//  the inspector, render the shot, and hear nothing.
//
//  Synthesised here rather than asked of the video model. A video model given
//  narration in its prompt may speak it, may paraphrase it, may hand it to the
//  wrong character or ignore it — and a line you wrote and cannot hear back
//  verbatim is not narration, it is a suggestion. This says exactly what is
//  written, in the voice chosen in Settings, and works on every engine including
//  the one that generates no audio at all.
//

import Foundation
import AVFoundation

enum FilmNarrationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The narration is notes, and stays notes.
    case silent
    /// Spoken by the voice chosen in Settings and laid over the shot.
    case spoken
    /// Handed to the video model as dialogue, for engines that generate speech
    /// and can lip-sync it. What comes back is the model's interpretation.
    case prompted

    var id: String { rawValue }

    var label: String {
        switch self {
        case .silent: return String(localized: "Not spoken")
        case .spoken: return String(localized: "Spoken by Ari")
        case .prompted: return String(localized: "Described to the model")
        }
    }

    var explanation: String {
        switch self {
        case .silent:
            return String(localized: "The narration stays as notes on the shot.")
        case .spoken:
            return String(localized: "Synthesised in the voice chosen in Settings and laid over the shot, word for word. Works on every engine.")
        case .prompted:
            return String(localized: "Sent to the video model as dialogue. Only engines that generate speech will act on it, and what you hear is their interpretation rather than your line.")
        }
    }
}

enum FilmNarrator {

    /// Speaks a line to a file, and returns where it landed.
    ///
    /// `AVSpeechSynthesizer.write` hands back buffers rather than a file, and
    /// hands back an empty one at the end of the utterance — writing that would
    /// close the file on a zero-length frame and produce something nothing will
    /// play, so it is skipped rather than trusted.
    static func speak(
        _ line: String,
        to destination: URL,
        voiceIdentifier: String? = UserDefaults.standard.string(forKey: SpeechManager.chosenVoiceKey)
    ) async throws -> URL? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Mi Speaks first when it is installed, subscribed and wanted: its
        // voices are neural and the system's are not, and someone who has paid
        // for the difference should hear it. Every failure below falls through
        // to the system voice rather than leaving the shot silent — a narration
        // that is merely less good is worth far more than none.
        if UserDefaults.standard.object(forKey: "Speech_PreferMiSpeaks") as? Bool ?? true,
           await MainActor.run(body: { MiSpeaksBridge.shared.availability.isReady }) {
            do {
                let rendered = try await MiSpeaksBridge.shared.speak(
                    text,
                    voiceID: UserDefaults.standard.string(forKey: "Speech_MiSpeaksVoice"),
                    rate: UserDefaults.standard.object(forKey: "Speech_Rate") as? Double ?? 0.5
                )
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: rendered, to: destination)
                return destination
            } catch {
                print("Mi Speaks narration unavailable, using a system voice: \(error.localizedDescription)")
            }
        }

        let utterance = AVSpeechUtterance(string: text)
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        }

        try? FileManager.default.removeItem(at: destination)
        let synthesizer = AVSpeechSynthesizer()

        return try await withCheckedThrowingContinuation { continuation in
            var file: AVAudioFile?
            var failure: Error?
            var resumed = false

            synthesizer.write(utterance) { buffer in
                guard !resumed else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    // End of the utterance. Close up and answer once.
                    resumed = true
                    if let failure {
                        continuation.resume(throwing: failure)
                    } else {
                        continuation.resume(returning: file == nil ? nil : destination)
                    }
                    return
                }
                do {
                    if file == nil {
                        file = try AVAudioFile(
                            forWriting: destination,
                            settings: pcm.format.settings,
                            commonFormat: pcm.format.commonFormat,
                            interleaved: pcm.format.isInterleaved
                        )
                    }
                    try file?.write(from: pcm)
                } catch {
                    failure = error
                }
            }
        }
    }

    /// How long a narration file runs, for laying it against the picture.
    static func duration(of url: URL) async -> CMTime {
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.duration)) ?? .zero
    }
}
