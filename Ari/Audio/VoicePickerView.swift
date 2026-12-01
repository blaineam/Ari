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
import ElevenLabsVoice

/// Plays a preview, and knows when it stopped.
///
/// Both pickers used to set a "now playing" flag when a preview started, and
/// neither had anything to clear it. AVAudioPlayer and AVSpeechSynthesizer
/// both report completion through a delegate, and a SwiftUI View is a struct
/// that cannot be one — so the button stayed a stop button over silence, and
/// the next tap was spent cancelling a preview that had already finished.
///
/// The id is whatever the caller uses to tell its rows apart, so a list can
/// mark the row that is actually sounding.
@MainActor
final class NarrationPreviewer: NSObject, ObservableObject {

    @Published private(set) var playing: String?
    @Published private(set) var rendering: String?

    private var player: AVAudioPlayer?
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func stop() {
        player?.stop()
        player = nil
        synthesizer.stopSpeaking(at: .immediate)
        playing = nil
        rendering = nil
    }

    /// Speaks with the system synthesiser. A second call for the row that is
    /// already sounding stops it, which is what the stop button means.
    func speakSystem(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Double, id: String) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = Float(rate)
        playing = id
        synthesizer.speak(utterance)
    }

    /// Fetches the sample from ElevenLabs and plays it. A failure is left
    /// silent: the store says why, which another voice would only hide.
    func speakCloud(_ text: String, voiceID: String, rate: Double, id: String) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        rendering = id
        Task { [weak self] in
            let audio = try? await ElevenLabsVoiceStore.shared.preview(text, voiceID: voiceID, rate: rate)
            // Another row was chosen while this one was on its way.
            guard let self, self.rendering == id else { return }
            self.rendering = nil
            guard let audio, let sound = try? AVAudioPlayer(data: audio) else { return }
            sound.delegate = self
            self.player = sound
            self.playing = id
            sound.play()
        }
    }

    /// Renders through Mi Speaks and plays the result.
    ///
    /// This is a round trip to another app, so it takes a second or two and
    /// the caller shows `rendering` for that row rather than appearing to do
    /// nothing. If the render fails the line is still spoken, in whatever
    /// system voice is to hand — silence would read as a broken button.
    func speakStudio(_ text: String, voiceID: String?, rate: Double, id: String) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        rendering = id
        Task { [weak self] in
            guard let self else { return }
            defer { if self.rendering == id { self.rendering = nil } }
            do {
                let url = try await MiSpeaksBridge.shared.speak(text, voiceID: voiceID, rate: rate)
                let sound = try AVAudioPlayer(contentsOf: url)
                sound.delegate = self
                self.player = sound
                self.playing = id
                sound.play()
            } catch {
                self.speakSystem(text, voice: nil, rate: rate, id: id)
            }
        }
    }
}

extension NarrationPreviewer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.player = nil
            self.playing = nil
        }
    }
}

extension NarrationPreviewer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.player == nil else { return }
            self.playing = nil
        }
    }
}

struct VoicePickerView: View {

    @AppStorage(SpeechManager.chosenVoiceKey) private var chosenVoice = ""
    @AppStorage("Speech_MiSpeaksVoice") private var chosenMiSpeaksVoice = ""
    @AppStorage("Speech_Rate") private var rate: Double = 0.5
    @AppStorage("Speech_ShowAllLanguages") private var showAllLanguages = false
    @ObservedObject private var miSpeaks = MiSpeaksBridge.shared
    @ObservedObject private var elevenLabs = ElevenLabsVoiceStore.shared

    @StateObject private var previewer = NarrationPreviewer()

    /// What a preview says. Long enough to hear rhythm and a couple of
    /// consonants, short enough not to be a nuisance when comparing five voices.
    private static let sample = "The gryphon turned once, and the valley opened up beneath it."

    /// System voices for the languages this person actually reads.
    ///
    /// The list was every voice the system has — Hungarian, Tamil, Czech,
    /// Turkish — which is forty-odd rows of noise around the handful anybody
    /// will ever pick. Mi Speaks filters to the user's own languages by
    /// default and offers a switch for the rest; so does this.
    private var systemVoices: [AVSpeechSynthesisVoice] {
        let all = SpeechManager.availableVoices()
        guard !showAllLanguages else { return all }
        let wanted = Set(Locale.preferredLanguages.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 })
        let mine = all.filter { voice in
            wanted.contains(Locale(identifier: voice.language).language.languageCode?.identifier ?? voice.language)
        }
        // Never show an empty list because the filter was too clever.
        return mine.isEmpty ? all : mine
    }

    var body: some View {
        Form {
            if !miSpeaks.voices.isEmpty {
                Section {
                    ForEach(miSpeaks.voices) { voice in
                        studioRow(voice)
                    }
                } header: {
                    Text("Studio voices — Mi Speaks")
                } footer: {
                    Text("Neural, rendered on this device. Used for film narration and, if you've switched it on, for finished chat replies.")
                        .font(.caption)
                }
            }

            Section("Mi Speaks") {
                MiSpeaksRow()
            }

            ElevenLabsVoiceSections { voice in
                elevenLabsRow(voice)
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
                Text("Applies to every voice; ElevenLabs voices go from 0.7x to 1.2x. Kokoro has no expressiveness control of its own — the character comes from the voice you pick.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(systemVoices, id: \.identifier) { voice in
                    systemRow(voice)
                }
            } header: {
                HStack {
                    Text("System voices")
                    Spacer()
                    Toggle("All languages", isOn: $showAllLanguages)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                }
            } footer: {
                betterVoices
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voice")
        .onAppear { miSpeaks.refresh() }
        .onDisappear { previewer.stop() }
    }

    // MARK: Rows

    private func studioRow(_ voice: MiSpeaksBridge.Voice) -> some View {
        row(
            id: voice.id,
            name: voice.name,
            detail: Locale.current.localizedString(forIdentifier: voice.language ?? "en-US") ?? "Neural",
            badge: "Studio",
            selected: chosenMiSpeaksVoice == voice.id
                || (chosenMiSpeaksVoice.isEmpty && voice.id == miSpeaks.voices.first?.id),
            busy: previewer.rendering == voice.id
        ) {
            chosenMiSpeaksVoice = voice.id
        } play: {
            previewStudio(voice)
        }
    }

    private func elevenLabsRow(_ voice: ElevenLabsVoice) -> some View {
        row(
            id: voice.id,
            name: voice.name,
            detail: voice.category?.capitalized ?? "ElevenLabs",
            badge: nil,
            selected: elevenLabs.selectedVoiceID == voice.id,
            busy: previewer.rendering == voice.id
        ) {
            elevenLabs.select(voice)
        } play: {
            previewer.speakCloud(Self.sample, voiceID: voice.id, rate: rate, id: voice.id)
        }
    }

    private func systemRow(_ voice: AVSpeechSynthesisVoice) -> some View {
        row(
            id: voice.identifier,
            name: voice.name,
            detail: Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language,
            badge: quality(voice),
            selected: chosenVoice == voice.identifier,
            busy: false
        ) {
            chosenVoice = voice.identifier
            // The resolved voice is cached for the life of the process, so a
            // new choice would otherwise take a relaunch to be heard.
            SpeechManager.forgetResolvedVoice()
        } play: {
            speakSystem(voice)
        }
    }

    /// One row, the same shape whichever engine owns the voice — the badge is
    /// what distinguishes them, not a different layout.
    private func row(
        id: String,
        name: String,
        detail: String,
        badge: String?,
        selected: Bool,
        busy: Bool,
        choose: @escaping () -> Void,
        play: @escaping () -> Void
    ) -> some View {
        Button(action: choose) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(name)
                        if let badge {
                            Text(badge)
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(.quaternary))
                        }
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button(action: play) {
                        Image(systemName: previewer.playing == id ? "stop.circle" : "play.circle")
                            .font(.title3)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Hear it")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func quality(_ voice: AVSpeechSynthesisVoice) -> String? {
        switch voice.quality {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return nil
        }
    }

    // MARK: Previews

    private func speakSystem(_ voice: AVSpeechSynthesisVoice) {
        previewer.speakSystem(Self.sample, voice: voice, rate: rate, id: voice.identifier)
    }

    private func previewStudio(_ voice: MiSpeaksBridge.Voice) {
        previewer.speakStudio(Self.sample, voiceID: voice.id, rate: rate, id: voice.id)
    }

    /// The part almost nobody finds on their own.
    private var betterVoices: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Better system voices are a free download", systemImage: "arrow.down.circle")
                .font(.callout.weight(.medium))
            #if os(macOS)
            Text("System Settings → Accessibility → Spoken Content → System Voice → Manage Voices. The ones marked Premium are much better than anything installed by default, and work offline once downloaded.")
            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpeakableItems") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
            #else
            Text("Settings → Accessibility → Spoken Content → Voices. The ones marked Premium are much better than anything installed by default, and work offline once downloaded.")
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
    @AppStorage(SpeechManager.neuralRepliesKey) private var neuralReplies = true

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

            if bridge.availability.isReady {
                Toggle("Read chat replies in a Mi Speaks voice", isOn: $neuralReplies)
                // The cost is real and worth stating rather than discovering: a
                // rendered voice cannot begin until the sentence exists, so the
                // reply is held until it is finished and then read in one piece.
                // Better voice, later start. Which of those matters more is not
                // something the app can decide for somebody.
                Text(neuralReplies
                     ? "The reply is read once it has finished arriving, rather than sentence by sentence as it streams — a short pause first, then a much better voice."
                     : "Replies are read as they stream in, using the system voice chosen below.")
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

// MARK: - Picking a voice where the narration is written

/// The narrator's voice, chosen next to the words it will read.
///
/// The full chooser lives in Settings, which is the wrong place to be standing
/// when you are writing a film: deciding who reads a line is part of writing it,
/// and sending someone to another window to hear a different voice means they
/// will keep whichever one they started with. This is the same choice, in the
/// studio, reading and writing the same defaults — so the two can never drift.
struct NarrationVoiceControl: View {

    @AppStorage(SpeechManager.chosenVoiceKey) private var chosenVoice = ""
    @AppStorage("Speech_MiSpeaksVoice") private var chosenMiSpeaksVoice = ""
    @AppStorage("Speech_Rate") private var rate: Double = 0.5
    @ObservedObject private var bridge = MiSpeaksBridge.shared

    /// What a preview says, when there is nothing else to say.
    var sample: String = "The gryphon turned once, and the valley opened up beneath it."

    @StateObject private var previewer = NarrationPreviewer()

    /// One control, one preview — the id only has to be stable.
    private let previewID = "narration"


    private var usingMiSpeaks: Bool {
        bridge.availability.isReady && !bridge.voices.isEmpty
            && (UserDefaults.standard.object(forKey: "Speech_PreferMiSpeaks") as? Bool ?? true)
    }

    private var currentName: String {
        if usingMiSpeaks {
            return bridge.voices.first { $0.id == chosenMiSpeaksVoice }?.name
                ?? bridge.voices.first?.name ?? "Mi Speaks"
        }
        guard !chosenVoice.isEmpty,
              let voice = AVSpeechSynthesisVoice(identifier: chosenVoice) else {
            return "Best available"
        }
        return voice.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("Voice")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Menu {
                    if usingMiSpeaks {
                        Section("Mi Speaks") {
                            ForEach(bridge.voices) { voice in
                                Button(voice.name) { chosenMiSpeaksVoice = voice.id }
                            }
                        }
                    }
                    Section(usingMiSpeaks ? "System" : "") {
                        Button("Best available") {
                            chosenVoice = ""
                            SpeechManager.forgetResolvedVoice()
                        }
                        ForEach(SpeechManager.availableVoices().prefix(24), id: \.identifier) { voice in
                            Button(qualityLabel(voice)) {
                                chosenVoice = voice.identifier
                                SpeechManager.forgetResolvedVoice()
                            }
                        }
                    }
                } label: {
                    Text(currentName)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if previewer.rendering == previewID {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        preview()
                    } label: {
                        Image(systemName: previewer.playing == previewID ? "stop.circle" : "play.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Hear this voice")
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Image(systemName: "tortoise")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Slider(value: $rate, in: 0.3...0.7)
                Image(systemName: "hare")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }


        }
        .onAppear { bridge.refresh() }
        .onDisappear { previewer.stop() }
    }

    /// Names alone cannot say which Samantha is the good one.
    private func qualityLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: return "\(voice.name) — Premium"
        case .enhanced: return "\(voice.name) — Enhanced"
        default: return voice.name
        }
    }

    /// Previews in the voice that will actually read the line.
    ///
    /// This used the system synthesiser even when a Studio voice was selected,
    /// on the reasoning that a round trip to another app is slower than the
    /// decision it informs. That was wrong: a preview exists to answer "what
    /// will this sound like", and answering it in a different voice entirely
    /// answers nothing. Two seconds and a spinner is the honest cost.
    private func preview() {
        guard usingMiSpeaks else {
            previewer.speakSystem(
                sample,
                voice: chosenVoice.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: chosenVoice),
                rate: rate,
                id: previewID
            )
            return
        }
        previewer.speakStudio(
            sample,
            voiceID: chosenMiSpeaksVoice.isEmpty ? bridge.voices.first?.id : chosenMiSpeaksVoice,
            rate: rate,
            id: previewID
        )
    }
}
