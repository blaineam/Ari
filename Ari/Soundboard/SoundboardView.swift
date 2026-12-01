//
//  SoundboardView.swift
//  Ari
//
//  Music, alongside Film Studio and Photo Studio. This first stage connects the
//  Suno account and shows what Suno offers; the song controls are built from
//  that list.
//

import SwiftUI

enum SoundboardWindow {
    static let windowID = "ari.soundboard"
}

struct SoundboardView: View {
    @ObservedObject private var suno = SunoAccount.shared
    @Environment(\.dismiss) private var dismiss

    @State private var details: String?
    @State private var isLoadingDetails = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                if suno.isBlockedByFortressMode {
                    Label("Fortress Mode is on, so Suno is off.", systemImage: "lock.shield")
                } else if suno.isSignedIn {
                    Label("Suno is connected.", systemImage: "checkmark.circle.fill")
                    Button("Disconnect Suno", role: .destructive) {
                        details = nil
                        Task { await suno.signOut() }
                    }
                } else {
                    Button {
                        Task { await suno.signIn() }
                    } label: {
                        Label("Connect Suno", systemImage: "music.note")
                    }
                    .disabled(suno.isBusy)
                    if suno.isBusy {
                        ProgressView().controlSize(.small)
                    }
                }
                if let problem = suno.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Suno")
            } footer: {
                Text("You sign in on Suno's own page; Ari never sees your password. Songs you make use your Suno credits. Soundboard sends Suno only what you do here, never your conversations. Suno's terms and privacy policy apply.")
            }

            if suno.isSignedIn, !suno.isBlockedByFortressMode {
                toolSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Soundboard")
        .onAppear { suno.reload() }
        #if !os(macOS)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        #endif
    }

    private var toolSection: some View {
        Section {
            Button("Check What Suno Offers") { loadDetails { try await suno.toolDescription() } }
                .disabled(isLoadingDetails)
            Button(String("Check Song Format")) { loadDetails { try await suno.replyFormat() } }
                .disabled(isLoadingDetails)
            if isLoadingDetails {
                ProgressView().controlSize(.small)
            }
            if let details {
                Button(copied ? "Copied" : "Copy Details") { copy(details) }
                Text(verbatim: details)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        } footer: {
            Text("This lists Suno's song tools. It uses no credits and contains no sign-in details.")
        }
    }

    private func loadDetails(_ load: @escaping () async throws -> String) {
        isLoadingDetails = true
        copied = false
        Task {
            defer { isLoadingDetails = false }
            do {
                details = try await load()
                suno.problem = nil
            } catch {
                suno.problem = error.localizedDescription
            }
        }
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        copied = true
    }
}
