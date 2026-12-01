//
//  ElevenLabsVoiceSections.swift
//  Ari
//
//  The ElevenLabs part of the voice chooser: the key, the permission, the
//  model and the voices.
//

import ElevenLabsVoice
import SwiftUI

struct ElevenLabsVoiceSections<Row: View>: View {

    @ObservedObject private var store = ElevenLabsVoiceStore.shared
    /// A row in the chooser's own style for one voice.
    let row: (ElevenLabsVoice) -> Row

    @State private var typedKey = ""
    @State private var askingPermission = false

    var body: some View {
        Section {
            if store.isBlockedByFortressMode {
                note("Fortress Mode is on, so ElevenLabs voices are off.")
            } else if store.hasKey {
                signedIn
            } else {
                signedOut
            }

            if let problem = store.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("ElevenLabs")
        } footer: {
            Text("Optional. Uses your own ElevenLabs account and credits. Private conversations are always read on this device.")
                .font(.caption)
        }
        .alert("Send replies to ElevenLabs?", isPresented: $askingPermission) {
            Button("Cancel", role: .cancel) {}
            Button("Allow") { store.repliesEnabled = true }
        } message: {
            Text("While this is on, the text of replies that Ari reads aloud is sent to ElevenLabs with your API key and uses your ElevenLabs credits. ElevenLabs' terms and privacy policy apply. Private conversations and Fortress Mode keep to on-device voices.")
        }
        .task(id: store.hasKey) {
            if store.hasKey, store.voices.isEmpty { await store.loadVoices() }
        }

        if !store.isBlockedByFortressMode, store.hasKey, !store.voices.isEmpty {
            Section {
                ForEach(store.voices) { voice in
                    row(voice)
                }
            } header: {
                Text("ElevenLabs voices")
            } footer: {
                Text("Playing a sample also uses your ElevenLabs credits.")
                    .font(.caption)
            }
        }
    }

    @ViewBuilder private var signedOut: some View {
        SecureField("ElevenLabs API key", text: $typedKey)
            .autocorrectionDisabled()
            #if !os(macOS)
            .textInputAutocapitalization(.never)
            #endif
            .onSubmit(save)
        Button("Save API Key", action: save)
            .disabled(typedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        note("Create a key that can use Text to Speech and read Voices, and give it a credit limit.")
        Link("Get an API key", destination: URL(string: "https://elevenlabs.io/app/settings/api-keys")!)
            .font(.callout)
    }

    @ViewBuilder private var signedIn: some View {
        Toggle("Read chat replies with ElevenLabs", isOn: Binding(
            get: { store.repliesEnabled },
            set: { wanted in
                if wanted { askingPermission = true } else { store.repliesEnabled = false }
            }
        ))
        .disabled(store.selectedVoiceID.isEmpty && !store.repliesEnabled)

        Picker("Model", selection: Binding(get: { store.model }, set: { store.model = $0 })) {
            ForEach(ElevenLabsModel.allCases) { model in
                Text(verbatim: model.displayName).tag(model)
            }
        }

        HStack {
            Button("Reload Voices") { Task { await store.loadVoices() } }
                .disabled(store.isLoadingVoices)
            if store.isLoadingVoices {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("Remove API Key", role: .destructive) {
                typedKey = ""
                store.removeKey()
            }
        }
        // Without this a Form row makes both buttons fire from one tap.
        .buttonStyle(.borderless)
    }

    private func save() {
        if store.saveKey(typedKey) { typedKey = "" }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
