//
//  SoundboardView.swift
//  Ari
//
//  Music, alongside Film Studio and Photo Studio: connect a Suno account,
//  describe a song, agree to the credits, then play and keep what comes back.
//

import SwiftUI

enum SoundboardWindow {
    static let windowID = "ari.soundboard"
}

struct SoundboardView: View {
    @ObservedObject private var suno: SunoAccount
    @StateObject private var board: SoundboardModel
    @ObservedObject private var player: SunoSongPlayer
    @Environment(\.dismiss) private var dismiss

    @State private var askingToMake = false

    init(account: SunoAccount? = nil, board: SoundboardModel? = nil) {
        let account = account ?? .shared
        _suno = ObservedObject(wrappedValue: account)
        let model = board ?? SoundboardModel(account: account)
        _board = StateObject(wrappedValue: model)
        _player = ObservedObject(wrappedValue: model.player)
    }

    var body: some View {
        Form {
            Section {
                if suno.isBlockedByFortressMode {
                    Label("Fortress Mode is on, so Suno is off.", systemImage: "lock.shield")
                } else if suno.isSignedIn {
                    Label("Suno is connected.", systemImage: "checkmark.circle.fill")
                    Button("Disconnect Suno", role: .destructive) {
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
                makeSection
                if !board.songs.isEmpty { songsSection }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Soundboard")
        .onAppear {
            suno.reload()
            if suno.isSignedIn, !suno.isBlockedByFortressMode {
                board.resumeUnfinished()
                Task { await board.refreshCredits() }
            }
        }
        .onChange(of: suno.isSignedIn) { _, signedIn in
            if signedIn { Task { await board.refreshCredits() } }
        }
        .confirmationDialog("Make songs with Suno?", isPresented: $askingToMake, titleVisibility: .visible) {
            Button("Make 2 Songs") { Task { await board.makeSongs() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Suno makes 2 songs for each request, and this uses your Suno credits. Only what you typed here is sent.")
        }
        .alert("Use a download credit?", isPresented: Binding(
            get: { board.creditQuestion != nil },
            set: { if !$0 { board.creditQuestion = nil } })) {
            Button("Save Song") {
                if let song = board.creditQuestion {
                    board.creditQuestion = nil
                    Task { await board.save(song, confirmed: true) }
                }
            }
            Button("Cancel", role: .cancel) { board.creditQuestion = nil }
        } message: {
            Text("Saving this song to Ari uses one of your Suno download credits.")
        }
        #if !os(macOS)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        #endif
    }

    private var makeSection: some View {
        Section {
            TextField("Describe the song you want", text: $board.prompt, axis: .vertical)
                .lineLimit(2...6)
            Toggle("No vocals", isOn: $board.instrumental)
            Button {
                askingToMake = true
            } label: {
                Label("Make Song", systemImage: "waveform.badge.plus")
            }
            .disabled(!board.canMake)
            if board.isStarting { ProgressView().controlSize(.small) }
            if let credits = board.credits {
                Text("Suno credits left: \(credits.songs). Download credits left: \(credits.downloads).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let message = board.message {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } header: {
            Text("New Song")
        } footer: {
            Text("Suno writes the lyrics and style from your description. It makes 2 songs each time, and you are asked before any credits are used.")
        }
    }

    private var songsSection: some View {
        Section("Your Songs") {
            ForEach(board.songs) { song in
                songRow(song)
            }
        }
    }

    private func songRow(_ song: SunoSong) -> some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: song.coverURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "music.note").foregroundStyle(.secondary)
            }
            .frame(width: 52, height: 52)
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(song.title).font(.headline)
                if song.isMaking {
                    Label("Suno is making this song", systemImage: "hourglass").font(.footnote)
                } else if song.status == "error" {
                    Label("Suno could not make this song", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                } else if let duration = song.duration {
                    Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if song.status != "error", !song.isMaking || song.status == "streaming" {
                    HStack(spacing: 14) {
                        if board.file(for: song) != nil {
                            Button {
                                board.play(song)
                            } label: {
                                if player.playingID == song.id {
                                    Label("Stop", systemImage: "stop.fill")
                                } else {
                                    Label("Play", systemImage: "play.fill")
                                }
                            }
                        } else if song.status == "complete" {
                            Button {
                                Task { await board.save(song) }
                            } label: {
                                Label("Save to Ari", systemImage: "arrow.down.circle")
                            }
                            .disabled(board.savingID != nil)
                        }
                        if let page = song.songPage {
                            Link(destination: page) { Label("Open on Suno", systemImage: "arrow.up.right.square") }
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.footnote)
                }
                if board.savingID == song.id { ProgressView().controlSize(.small) }
                if let lyrics = song.lyrics {
                    DisclosureGroup("Lyrics") {
                        Text(lyrics).font(.footnote).textSelection(.enabled)
                    }
                    .font(.footnote)
                }
            }
        }
        .contextMenu {
            Button("Remove from Ari", role: .destructive) { board.remove(song) }
        }
        #if !os(macOS)
        .swipeActions {
            Button("Remove", role: .destructive) { board.remove(song) }
        }
        #endif
    }
}
