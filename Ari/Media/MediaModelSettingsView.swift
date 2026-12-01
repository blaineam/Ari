//
//  MediaModelSettingsView.swift
//  Ari
//
//  What's downloaded, what it cost, and where it came from.
//
//  Models arrive when a feature first needs one, which is convenient right up
//  until someone wants to know why the app is using a gigabyte. This lists
//  them: size, licence, the page they came from, and a way to remove one
//  without hunting through Application Support.
//

import SwiftUI
import AVFoundation

struct MediaModelSettingsView: View {

    @ObservedObject private var store = MediaModelStore.shared
    @State private var failure: String?

    @AppStorage(InvisibleWatermark.settingsKey) private var watermarkEnabled = true

    @AppStorage(SpeechManager.chosenVoiceKey) private var chosenVoice = ""
    @State private var choosingVoice = false

    @ObservedObject private var elevenLabs = ElevenLabsVoiceStore.shared

    private var chosenVoiceName: String {
        if elevenLabs.isReadyForReplies {
            return "ElevenLabs · \(elevenLabs.selectedVoiceName ?? "")"
        }
        guard !chosenVoice.isEmpty,
              let voice = AVSpeechSynthesisVoice(identifier: chosenVoice) else {
            return "Best available"
        }
        return voice.name
    }

    var body: some View {
        Section {
            // A list of names in a Picker could not say which of two voices
            // called Samantha was the premium one, and offered no way to hear
            // either. The chooser is its own page now, with previews and the
            // quality shown.
            // A sheet, not a NavigationLink. The macOS settings window is an
            // HStack of a sidebar and a detail view with no NavigationStack
            // anywhere in it, so a link had nothing to push into and simply did
            // nothing when clicked — which is indistinguishable from the app
            // having no voice chooser at all.
            #if os(macOS)
            Button {
                choosingVoice = true
            } label: {
                LabeledContent("Spoken replies use") {
                    HStack(spacing: 4) {
                        Text(chosenVoiceName)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #else
            // iOS pushes the chooser. A sheet opened from a Section inside the settings SHEET closed the whole
            // settings sheet a moment after it appeared (the nested presentation was torn down when the form
            // refreshed under it); the settings here already sit in a navigation stack, so a link is the
            // natural, stable way in.
            NavigationLink {
                VoicePickerView()
            } label: {
                LabeledContent("Spoken replies use") {
                    Text(chosenVoiceName)
                }
            }
            #endif
            MiSpeaksRow()
        } header: {
            Text("Voice")
        }
        #if os(macOS)
        .sheet(isPresented: $choosingVoice) {
            VoicePickerView()
                .frame(minWidth: 460, minHeight: 520)
                .overlay(alignment: .topTrailing) {
                    Button("Done") { choosingVoice = false }
                        .padding(12)
                }
        }
        #endif

        Section {
            Toggle("Mark generated pictures", isOn: $watermarkEnabled)
            Text("An invisible mark in the picture itself, so it can be recognised as generated "
                 + "after it has been saved and re-saved. It survives ordinary compression, and it "
                 + "says the picture came from Ari — not who made it.")
                .font(.caption)
                .foregroundColor(.secondary)
        } header: {
            Text("Provenance")
        }

        Section {
            ForEach(MediaModelCatalog.all) { model in
                row(for: model)
            }
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Enhancement models")
        } footer: {
            Text("Downloaded the first time you use one, and kept until you remove it.")
                .font(.caption)
        }

        OnDeviceImageModelsSection()
    }

    @ViewBuilder
    private func row(for model: MediaModel) -> some View {
        // `installedRevision` is read so the row refreshes after an install or
        // a removal — `isInstalled` touches the file system, which publishes
        // nothing on its own.
        let _ = store.installedRevision
        let installed = store.isInstalled(model)
        let progress = store.downloadProgress[model.id]

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.displayName)
                    Text(model.purpose)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let progress {
                    ProgressView(value: progress)
                        .frame(width: 80)
                } else if installed {
                    Button("Remove", role: .destructive) { store.remove(model) }
                        .buttonStyle(.borderless)
                } else {
                    Button("Download") { download(model) }
                        .buttonStyle(.borderless)
                }
            }

            HStack(spacing: 6) {
                Text(installed
                     ? "\(store.diskUsage(of: model) / 1_000_000) MB on disk"
                     : "\(model.approximateMegabytes) MB download")
                Text("·")
                Text(model.licence)
                Text("·")
                Link("Source", destination: model.sourcePage)
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func download(_ model: MediaModel) {
        failure = nil
        Task {
            do {
                try await store.install(model)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
