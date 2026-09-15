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

    var body: some View {
        Section {
            Picker("Spoken replies use", selection: $chosenVoice) {
                Text("Best available").tag("")
                ForEach(SpeechManager.availableVoices(), id: \.identifier) { voice in
                    Text("\(voice.name) — \(voice.language)").tag(voice.identifier)
                }
            }
            .onChange(of: chosenVoice) { _, _ in SpeechManager.forgetResolvedVoice() }
            Text("More voices can be added in System Settings › Accessibility › Spoken Content.")
                .font(.caption)
                .foregroundColor(.secondary)
        } header: {
            Text("Voice")
        }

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
