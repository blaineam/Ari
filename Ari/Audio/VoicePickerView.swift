//
//  VoicePickerView.swift
//  Ari
//
//  Choosing a voice, and hearing it before you commit to it.
//
//  The old control was a Picker of every installed voice by name. Names do not
//  tell you anything: "Samantha" is a compact voice on one Mac and a premium one
//  on another depending on what has been downloaded, and the difference between
//  those two is the entire reason somebody opens this list. So the quality is
//  shown, the list is grouped by it, and every row can be heard.
//
//  It also says how to get better ones. The good system voices are a free
//  download that almost nobody knows about, sitting three levels deep in System
//  Settings — and an app that reads things aloud and never mentions them is
//  leaving its own output worse for no reason.
//

import SwiftUI
import AVFoundation

struct VoicePickerView: View {

    @AppStorage(SpeechManager.chosenVoiceKey) private var chosenVoice = ""
    @AppStorage("Speech_Rate") private var rate: Double = 0.5
    @ObservedObject private var miSpeaks = MiSpeaksBridge.shared

    @State private var previewing: String?
    private let preview = AVSpeechSynthesizer()

    /// What a preview says. Long enough to hear rhythm and a couple of
    /// consonants, short enough not to be a nuisance when comparing five voices.
    private static let sample = "The gryphon turned once, and the valley opened up beneath it."

    private var grouped: [(quality: String, voices: [AVSpeechSynthesisVoice])] {
        let all = SpeechManager.availableVoices()
        return [
            ("Premium", all.filter { $0.quality == .premium }),
            ("Enhanced", all.filter { $0.quality == .enhanced }),
            ("Standard", all.filter { $0.quality == .default })
        ].filter { !$0.voices.isEmpty }
    }

    var body: some View {
        Form {
            if miSpeaks.availability != .notInstalled {
                Section("Mi Speaks") {
                    MiSpeaksRow()
                }
            }

            Section {
                HStack {
                    Text("Speed")
                    Slider(value: $rate, in: 0.3...0.7)
                    Text(String(format: "%.2fx", rate / 0.5))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44)
                }
            }

            ForEach(grouped, id: \.quality) { group in
                Section {
                    ForEach(group.voices, id: \.identifier) { voice in
                        row(for: voice)
                    }
                } header: {
                    Text(group.quality)
                } footer: {
                    if group.quality == "Standard", grouped.count == 1 {
                        betterVoices
                    }
                }
            }

            if grouped.contains(where: { $0.quality == "Standard" }) {
                Section { betterVoices }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voice")
        .onAppear { miSpeaks.refresh() }
        .onDisappear { preview.stopSpeaking(at: .immediate) }
    }

    private func row(for voice: AVSpeechSynthesisVoice) -> some View {
        Button {
            chosenVoice = voice.identifier
            // The resolved voice is cached for the life of the process, so a
            // new choice would otherwise take a relaunch to be heard.
            SpeechManager.forgetResolvedVoice()
            speak(voice)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: chosenVoice == voice.identifier
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosenVoice == voice.identifier ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(voice.name)
                    Text(Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                Button {
                    speak(voice)
                } label: {
                    Image(systemName: previewing == voice.identifier
                          ? "stop.circle" : "play.circle")
                        .font(.title3)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Hear it")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func speak(_ voice: AVSpeechSynthesisVoice) {
        if previewing == voice.identifier {
            preview.stopSpeaking(at: .immediate)
            previewing = nil
            return
        }
        preview.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: Self.sample)
        utterance.voice = voice
        utterance.rate = Float(rate)
        preview.speak(utterance)
        previewing = voice.identifier
    }

    /// The part almost nobody finds on their own.
    private var betterVoices: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Better voices are a free download", systemImage: "arrow.down.circle")
                .font(.callout.weight(.medium))
            #if os(macOS)
            Text("System Settings → Accessibility → Spoken Content → System Voice → Manage Voices. The ones marked Premium are much better than anything installed by default, and work offline once downloaded.")
            #else
            Text("Settings → Accessibility → Spoken Content → Voices. The ones marked Premium are much better than anything installed by default, and work offline once downloaded.")
            #endif
            #if os(macOS)
            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpeakableItems") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
            #endif
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What Ari can say about Mi Speaks, and why.
struct MiSpeaksRow: View {

    @ObservedObject private var bridge = MiSpeaksBridge.shared
    @AppStorage("Speech_PreferMiSpeaks") private var prefer = true

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle("Use Mi Speaks voices when available", isOn: $prefer)
                .disabled(!bridge.availability.isReady)

            HStack(spacing: 6) {
                Image(systemName: bridge.availability.isReady
                      ? "checkmark.seal.fill" : "info.circle")
                    .foregroundStyle(bridge.availability.isReady ? .green : .secondary)
                Text(bridge.availability.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if bridge.availability.isReady, !bridge.voices.isEmpty {
                Text("\(bridge.voices.count) neural voices available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
