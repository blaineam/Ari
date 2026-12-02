//
//  SoundboardView.swift
//  Ari
//
//  Music, alongside Film Studio and Photo Studio. Describe a song, choose
//  Suno or ElevenLabs to make it with your own account, agree to the credits it
//  uses, then play and keep what comes back.
//

import AVFoundation
import Combine
import MediaPlayer
import SwiftUI
import WebKit

enum SoundboardWindow {
    static let windowID = "ari.soundboard"
}

struct SoundboardView: View {
    @ObservedObject private var suno: SunoAccount
    @ObservedObject private var eleven = ElevenLabsVoiceStore.shared
    @StateObject private var board: SoundboardModel
    @StateObject private var web = SunoWebPlayer()
    @StateObject private var controls = SoundboardMediaControls()
    @ObservedObject private var player: SoundboardPlayer
    @Environment(\.dismiss) private var dismiss

    @State private var askingToMake = false
    @State private var keyDraft = ""
    @State private var lyricsTrack: SoundboardTrack?
    @State private var naming: PlaylistNaming?
    @State private var nameDraft = ""

    init(account: SunoAccount? = nil, board: SoundboardModel? = nil) {
        let account = account ?? .shared
        _suno = ObservedObject(wrappedValue: account)
        let model = board ?? (account === SunoAccount.shared ? SoundboardModel.shared : SoundboardModel(account: account))
        _board = StateObject(wrappedValue: model)
        _player = ObservedObject(wrappedValue: model.player)
    }

    var body: some View {
        ZStack {
            SoundboardBackdrop()
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    sourcePicker
                    composer.id("composer")
                    library
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: board.editSignal) { _, _ in
                withAnimation { proxy.scrollTo("composer", anchor: .top) }
            }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if web.track != nil {
                    SunoWebDock(web: web, board: board) { board.webTrack = nil }
                }
                if board.currentTrack != nil { nowPlaying }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 680)
        #endif
        #if os(macOS)
        .navigationTitle("Soundboard")
        #else
        // The screen has its own header; a second title would repeat it.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        #endif
        .onAppear {
            suno.reload()
            if suno.isSignedIn, !suno.isBlockedByFortressMode {
                board.resumeUnfinished()
                Task { await board.refreshCredits() }
                Task { await board.syncLibrary() }
            }
        }
        .onChange(of: suno.isSignedIn) { _, signedIn in
            if signedIn {
                Task { await board.refreshCredits() }
                Task { await board.syncLibrary() }
            }
        }
        .onDisappear { player.stop(); web.stop(); controls.detach() }
        .confirmationDialog(confirmTitle, isPresented: $askingToMake, titleVisibility: .visible) {
            Button(board.source == .suno ? "Make 2 Songs" : "Make Music") {
                Task { await board.makeMusic() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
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
        .sheet(item: $lyricsTrack) { track in
            LyricsSheet(track: track)
        }
        .alert(naming?.title ?? "", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Playlist name", text: $nameDraft)
            Button(naming?.buttonTitle ?? "") {
                switch naming {
                case .new(let track):
                    if let id = board.createPlaylist(named: nameDraft, adding: track) { board.selectedPlaylistID = id }
                case .rename(let id): board.renamePlaylist(id, to: nameDraft)
                case nil: break
                }
                naming = nil
            }
            Button("Cancel", role: .cancel) { naming = nil }
        }
        .onChange(of: board.webTrack) { _, track in web.load(track) }
        .onAppear {
            web.nextToWarm = { board.nextWebTrack }
            web.onEnded = { Task { await board.playNext() } }
            web.onNext = { Task { await board.playNext() } }
            web.onPrevious = { Task { await board.playPrevious() } }
            controls.attach(board: board, web: web)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(SoundboardStyle.accent)
                Image(systemName: "music.note.list")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Soundboard").font(.title.weight(.bold))
                Text("Make music with your own Suno or ElevenLabs account.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if suno.isSignedIn, !suno.isBlockedByFortressMode {
                Menu {
                    Button("Sync from Suno") { Task { await board.syncLibrary(quiet: false) } }
                    Button("Disconnect Suno", role: .destructive) {
                        Task { await suno.signOut() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Suno account")
            }
        }
    }

    // MARK: Source

    private var sourcePicker: some View {
        HStack(spacing: 8) {
            ForEach(SoundboardSource.allCases) { option in
                Button {
                    withAnimation(.snappy) { board.source = option }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: option == .suno ? "waveform" : "speaker.wave.3.fill")
                        Text(verbatim: option.name).font(.headline)
                        Circle()
                            .fill(isReady(option) ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background {
                        if board.source == option {
                            Capsule().fill(SoundboardStyle.accent)
                        } else {
                            Capsule().fill(.quaternary)
                        }
                    }
                    .foregroundStyle(board.source == option ? Color.white : Color.primary)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(board.source == option ? .isSelected : [])
            }
        }
    }

    private func isReady(_ source: SoundboardSource) -> Bool {
        switch source {
        case .suno: return suno.isSignedIn && !suno.isBlockedByFortressMode
        case .elevenLabs: return eleven.hasKey && !eleven.isBlockedByFortressMode
        }
    }

    private var isBlocked: Bool {
        board.source == .suno ? suno.isBlockedByFortressMode : eleven.isBlockedByFortressMode
    }

    // MARK: Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isBlocked {
                if board.source == .suno {
                    Label("Fortress Mode is on, so Suno is off.", systemImage: "lock.shield")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Label("Fortress Mode is on, so ElevenLabs voices are off.", systemImage: "lock.shield")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            } else if !isReady(board.source) {
                connectCard
            } else {
                describeCard
            }
            if board.source == .suno, let problem = suno.problem {
                problemLabel(problem)
            }
            if let message = board.message {
                problemLabel(message)
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.08)))
    }

    private func problemLabel(_ text: String) -> some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.subheadline)
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var connectCard: some View {
        switch board.source {
        case .suno:
            VStack(alignment: .leading, spacing: 12) {
                Text("Connect your Suno account").font(.headline)
                Text("You sign in on Suno's own page; Ari never sees your password. Songs you make use your Suno credits. Soundboard sends Suno only what you do here, never your conversations. Suno's terms and privacy policy apply.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    Task { await suno.signIn() }
                } label: {
                    Label("Connect Suno", systemImage: "music.note")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SoundboardButtonStyle())
                .disabled(suno.isBusy)
                if suno.isBusy { ProgressView().controlSize(.small) }
            }
        case .elevenLabs:
            VStack(alignment: .leading, spacing: 12) {
                Text("Add your ElevenLabs key").font(.headline)
                Text("Music uses your own ElevenLabs account and credits, and needs a paid ElevenLabs plan. The key stays in this device's Keychain. Soundboard sends ElevenLabs only the description you type, never your conversations.")
                    .font(.subheadline).foregroundStyle(.secondary)
                SecureField("ElevenLabs API key", text: $keyDraft)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Button {
                    if eleven.saveKey(keyDraft) { keyDraft = "" }
                } label: {
                    Label("Save Key", systemImage: "key.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(SoundboardButtonStyle())
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                if let problem = eleven.problem {
                    problemLabel(problem)
                }
            }
        }
    }

    private var describeCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if board.source == .suno {
                Picker("Mode", selection: $board.customMode) {
                    Text("Describe").tag(false)
                    Text("Custom").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if board.source == .suno, board.customMode {
                customFields
            } else {
                promptEditor
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SoundboardStyle.ideas, id: \.self) { idea in
                        Button {
                            let words = NSLocalizedString(idea, comment: "")
                            if board.source == .suno, board.customMode {
                                let spacer = board.style.isEmpty || board.style.hasSuffix(" ") ? "" : ", "
                                board.style += spacer + words
                            } else {
                                let spacer = board.prompt.isEmpty || board.prompt.hasSuffix(" ") ? "" : ", "
                                board.prompt += spacer + words
                            }
                        } label: {
                            Text(LocalizedStringKey(idea))
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.quaternary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Toggle("No vocals", isOn: $board.instrumental)
            if board.source == .suno, !board.instrumental {
                Picker("Voice", selection: $board.voice) {
                    Text("Any voice").tag(SunoVoice.any)
                    Text("Male").tag(SunoVoice.male)
                    Text("Female").tag(SunoVoice.female)
                }
                .pickerStyle(.segmented)
            }
            if board.source == .elevenLabs {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Length")
                        Spacer()
                        Text(verbatim: SoundboardStyle.time(board.seconds))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $board.seconds, in: ElevenLabsMusic.lengthRange, step: 5)
                }
            }
            Button {
                askingToMake = true
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        if board.isStarting { ProgressView().controlSize(.small) }
                        Text(board.isStarting ? "Making…" : "Make Music").font(.headline)
                    }
                    costNote.font(.caption).opacity(0.85)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(SoundboardButtonStyle())
            .disabled(!board.canMake)
            footnote
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var promptEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $board.prompt)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 92, maxHeight: 180)
                .padding(8)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            if board.prompt.isEmpty {
                Text("Describe the music you want…")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 16)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Suno's custom mode: the words, the style and the title, each on its own.
    private var customFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title (optional)", text: $board.title)
                .textFieldStyle(.roundedBorder)
            TextField("Style, like indie folk, warm, acoustic", text: $board.style, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
            if !board.instrumental {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $board.lyrics)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 150, maxHeight: 320)
                        .padding(8)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    if board.lyrics.isEmpty {
                        Text("Lyrics. Use [Verse] and [Chorus] lines to shape the song.")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var costNote: some View {
        if board.source == .suno {
            if let credits = board.credits {
                Text("Suno credits left: \(credits.songs). Download credits left: \(credits.downloads).")
            } else {
                Text("Uses your Suno credits")
            }
        } else {
            Text("Uses your ElevenLabs credits")
        }
    }

    @ViewBuilder
    private var footnote: some View {
        if board.source == .suno {
            Text("Suno writes the lyrics and style from your description. It makes 2 songs each time, and you are asked before any credits are used.")
        } else {
            Text("ElevenLabs makes one piece of music from your description. Do not name real artists or songs: ElevenLabs does not allow it. You are asked before any credits are used.")
        }
    }

    private var confirmTitle: LocalizedStringKey {
        board.source == .suno ? "Make songs with Suno?" : "Make music with ElevenLabs?"
    }

    private var confirmMessage: LocalizedStringKey {
        board.source == .suno
            ? "Suno makes 2 songs for each request, and this uses your Suno credits. Only what you typed here is sent."
            : "This uses your ElevenLabs credits. Only what you typed here is sent."
    }

    // MARK: Library

    @ViewBuilder
    private var library: some View {
        if board.tracks.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 34)).foregroundStyle(.secondary)
                Text("Nothing here yet").font(.headline)
                Text("Music you make will appear here, ready to play.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                playlistBar
                HStack {
                    Text(verbatim: board.selectedPlaylist?.name ?? String(localized: "Your Music"))
                        .font(.title3.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if board.selectedPlaylist != nil, board.visibleTracks.contains(where: { board.isPlayable($0) }) {
                        Button { Task { await board.playAll() } } label: {
                            Label("Play", systemImage: "play.fill").font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent).tint(.purple)
                        .controlSize(.small)
                    }
                }
                if board.visibleTracks.isEmpty {
                    Text("No songs in this playlist yet. Use the menu on a song to add it.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 16)], spacing: 18) {
                    ForEach(board.visibleTracks) { track in
                        TrackCard(
                            track: track,
                            isPlaying: player.currentID == track.id && player.isPlaying,
                            isLoading: player.currentID == track.id && player.isLoading,
                            isSaved: board.file(for: track) != nil,
                            isSaving: board.savingID == track.id,
                            playlists: board.playlists,
                            currentPlaylistID: board.selectedPlaylistID,
                            play: { Task { await board.play(track) } },
                            save: { Task { await board.save(track) } },
                            showLyrics: { lyricsTrack = track },
                            edit: { board.edit(track) },
                            editLyrics: { board.editLyricsAndStyle(track) },
                            toggleIn: { board.toggle(track, in: $0) },
                            newPlaylist: { nameDraft = ""; naming = .new(track) },
                            remove: { board.remove(track) }
                        )
                    }
                }
            }
        }
    }

    // MARK: Playlists

    private var playlistBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(String(localized: "All Music"), selected: board.selectedPlaylistID == nil) {
                    board.selectedPlaylistID = nil
                }
                ForEach(board.playlists) { list in
                    chip(list.name, selected: board.selectedPlaylistID == list.id) {
                        board.selectedPlaylistID = list.id
                    }
                    .contextMenu {
                        Button { nameDraft = list.name; naming = .rename(list.id) } label: {
                            Label("Rename Playlist", systemImage: "pencil")
                        }
                        Button(role: .destructive) { board.deletePlaylist(list.id) } label: {
                            Label("Delete Playlist", systemImage: "trash")
                        }
                    }
                }
                Button { nameDraft = ""; naming = .new(nil) } label: {
                    Label("New Playlist", systemImage: "plus").font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().strokeBorder(.secondary.opacity(0.5)))
                }
                .buttonStyle(.plain)
                if let list = board.selectedPlaylist {
                    Menu {
                        Button { nameDraft = list.name; naming = .rename(list.id) } label: {
                            Label("Rename Playlist", systemImage: "pencil")
                        }
                        Button(role: .destructive) { board.deletePlaylist(list.id) } label: {
                            Label("Delete Playlist", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Playlist options")
                }
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(selected ? AnyShapeStyle(SoundboardStyle.accent)
                                                    : AnyShapeStyle(.white.opacity(0.10))))
                .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: Now playing

    @ViewBuilder
    private var nowPlaying: some View {
        if let track = board.currentTrack {
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    TrackArt(track: track).frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(verbatim: track.source.name).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button { Task { await board.playPrevious() } } label: {
                        Image(systemName: "backward.fill").frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain).disabled(!board.hasPrevious)
                    .accessibilityLabel("Previous song")
                    Button {
                        player.toggle()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3).frame(width: 40, height: 40)
                            .background(SoundboardStyle.accent, in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                    Button { Task { await board.playNext() } } label: {
                        Image(systemName: "forward.fill").frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain).disabled(!board.hasNext)
                    .accessibilityLabel("Next song")
                    Button {
                        player.stop()
                    } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                }
                HStack(spacing: 8) {
                    Text(verbatim: SoundboardStyle.time(player.position))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Slider(
                        value: Binding(get: { min(player.position, max(player.duration, 1)) },
                                       set: { player.seek(to: $0) }),
                        in: 0...max(player.duration, 1))
                    .disabled(player.duration <= 0)
                    Text(verbatim: SoundboardStyle.time(player.duration))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

// MARK: - Pieces

private struct TrackCard: View {
    let track: SoundboardTrack
    let isPlaying: Bool
    let isLoading: Bool
    let isSaved: Bool
    let isSaving: Bool
    let playlists: [SoundboardPlaylist]
    let currentPlaylistID: String?
    let play: () -> Void
    let save: () -> Void
    let showLyrics: () -> Void
    let edit: () -> Void
    let editLyrics: () -> Void
    let toggleIn: (String) -> Void
    let newPlaylist: () -> Void
    let remove: () -> Void

    private var canPlay: Bool {
        track.status != "error" && (isSaved || (track.source == .suno && track.status != "pending"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                TrackArt(track: track)
                if track.isMaking && track.status == "pending" {
                    Color.black.opacity(0.35)
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Making…").font(.caption.weight(.semibold)).foregroundStyle(.white)
                    }
                } else if track.status == "error" {
                    Color.black.opacity(0.45)
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.white)
                } else if canPlay {
                    Button(action: play) {
                        ZStack {
                            Circle().fill(.black.opacity(0.4))
                            if isLoading {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.title2).foregroundStyle(.white)
                            }
                        }
                        .frame(width: 54, height: 54)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPlaying ? "Pause" : "Play")
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text(verbatim: track.source.name)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }

            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if track.status == "error" {
                        Text("Suno could not make this song").font(.caption).foregroundStyle(.orange)
                    } else if track.isMaking {
                        Text("Suno is making this song").font(.caption).foregroundStyle(.secondary)
                    } else if let duration = track.duration {
                        Text(verbatim: SoundboardStyle.time(duration)).font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Menu {
                    if track.source == .suno, !isSaved, track.status == "complete" {
                        Button { save() } label: { Label("Save to Ari", systemImage: "arrow.down.circle") }
                            .disabled(isSaving)
                    }
                    if track.lyrics != nil {
                        Button { showLyrics() } label: { Label("Lyrics", systemImage: "text.alignleft") }
                    }
                    if track.status == "complete" {
                        Menu {
                            ForEach(playlists) { list in
                                Button { toggleIn(list.id) } label: {
                                    if list.trackIDs.contains(track.id) {
                                        Label { Text(verbatim: list.name) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(verbatim: list.name)
                                    }
                                }
                            }
                            Button { newPlaylist() } label: { Label("New Playlist", systemImage: "plus") }
                        } label: { Label("Add to Playlist", systemImage: "music.note.list") }
                    }
                    if let current = currentPlaylistID {
                        Button { toggleIn(current) } label: {
                            Label("Remove from This Playlist", systemImage: "minus.circle")
                        }
                    }
                    if track.source == .suno, track.status == "complete", track.lyrics != nil || track.style != nil {
                        Button { editLyrics() } label: {
                            Label("Edit Lyrics and Style", systemImage: "text.badge.plus")
                        }
                    }
                    if track.isFinished, track.remakeText != nil {
                        Button { edit() } label: { Label("Edit and Make New", systemImage: "square.and.pencil") }
                    }
                    if let page = track.songPage {
                        Link(destination: page) { Label("Open on Suno", systemImage: "arrow.up.right.square") }
                    }
                    Button(role: .destructive) { remove() } label: {
                        Label("Remove from Ari", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.body.weight(.semibold))
                        .foregroundStyle(.secondary).frame(width: 28, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
            if isSaving { ProgressView().controlSize(.small) }
        }
    }
}

private struct TrackArt: View {
    let track: SoundboardTrack

    var body: some View {
        ZStack {
            SoundboardStyle.art(for: track.id)
            Image(systemName: track.source == .suno ? "music.note" : "waveform")
                .font(.system(size: 30, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            if let cover = track.coverURL {
                AsyncImage(url: cover) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
        }
        .clipped()
    }
}

private struct LyricsSheet: View {
    let track: SoundboardTrack
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(track.lyrics ?? "")
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .navigationTitle(track.title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }
}

private struct SoundboardButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 13).padding(.horizontal, 16)
            .foregroundStyle(.white)
            .background(SoundboardStyle.accent.opacity(isEnabled ? 1 : 0.4),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

private struct SoundboardBackdrop: View {
    var body: some View {
        LinearGradient(colors: [Color.indigo.opacity(0.22), Color.purple.opacity(0.10), Color.clear],
                       startPoint: .top, endPoint: .bottom)
            .background(Color.platformBackground)
            .ignoresSafeArea()
    }
}

private extension Color {
    static var platformBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }
}

enum SoundboardStyle {
    static let accent = LinearGradient(colors: [Color.indigo, Color.purple, Color.pink.opacity(0.9)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Starting points for a description: words, not names, because ElevenLabs
    /// refuses real artists and songs.
    static let ideas: [String] = [
        "Lo-fi beats", "Cinematic and tense", "Acoustic folk", "Upbeat pop", "Dreamy synthwave", "Calm piano",
    ]

    /// Art for a track with no cover: a gradient that is the same every time
    /// for the same song, kept to cool and pink hues, away from yellow.
    static func art(for id: String) -> LinearGradient {
        var hash: UInt64 = 5381
        for byte in id.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
        let first = 0.45 + Double(hash % 1000) / 1000 * 0.5
        let second = 0.45 + Double((hash / 1000) % 1000) / 1000 * 0.5
        return LinearGradient(
            colors: [Color(hue: first, saturation: 0.65, brightness: 0.85),
                     Color(hue: second, saturation: 0.75, brightness: 0.55)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds.rounded(.down))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }
}


// MARK: - Listening on Suno's page

/// Suno lets other apps play a song only through its own pages, so its embeddable
/// player is loaded here and kept alive: minimizing the dock keeps the music going.
/// Only suno.com is loaded.
@MainActor
final class SunoWebPlayer: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published private(set) var track: SoundboardTrack?
    @Published var isMinimized = false
    @Published private(set) var isPlaying = false
    /// True from asking for a song until it is playing, so the system's controls
    /// keep showing "playing" across the change from one song to the next.
    @Published private(set) var isStarting = false
    private var startingTimeout: Task<Void, Never>?
    @Published var showsFullPage = false
    /// The page that is shown, and the one whose song is playing.
    @Published private(set) var webView: WKWebView
    /// A page loading the next song while the current one still plays (muted), so
    /// the app is never silent between songs and iOS does not stop it in the
    /// background. It takes over when its own song starts.
    private var pending: WKWebView? { didSet { refreshExtras() } }
    /// The song after this one, loaded ahead and paused, so moving on needs no page
    /// load: a page that is not on screen (the app in the background) cannot start
    /// a song, but one that is already loaded can simply be played.
    private struct WarmPage { let trackID: String; let view: WKWebView; var isReady = false }
    private var warm: WarmPage? { didSet { refreshExtras() } }
    /// Pages other than the current one, which the screen keeps on (invisibly) so
    /// they count as visible and can load.
    @Published private(set) var extraViews: [WKWebView] = []
    /// Asks the board for the song that follows the current one in Suno's player.
    var nextToWarm: (() -> SoundboardTrack?)?
    private func refreshExtras() { extraViews = [pending, warm?.view].compactMap { $0 } }
    /// Called when Suno's player reports the song has finished.
    var onEnded: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    /// Reports the player's own audio events to Ari (playing, paused, ended, and the
    /// system's Next and Previous) and keeps the song from repeating. The page's play
    /// button is pressed from Ari's side (`start`), because a page that is not on
    /// screen has its own timers paused. Nothing leaves the page.
    private static let hook = """
    (function () {
      if (window.__ariHooked) { return; }
      window.__ariHooked = true;
      function say(word) { window.webkit.messageHandlers.ariEnded.postMessage(word); }
      // The page owns the system's media controls while its audio plays, so Next and
      // Previous have to be offered through the page's own media session.
      function offerSkips() {
        if (!navigator.mediaSession) { return; }
        try {
          navigator.mediaSession.setActionHandler('nexttrack', function () { say('next'); });
          navigator.mediaSession.setActionHandler('previoustrack', function () { say('previous'); });
        } catch (e) {}
      }
      offerSkips();
      function hook(media) {
        if (media.__ari) { return; }
        media.__ari = true;
        media.loop = false;
        if (window.__ariWarm) { media.muted = true; }
        media.addEventListener('ended', function () { say('ended'); });
        media.addEventListener('playing', function () { offerSkips(); say('playing'); });
        media.addEventListener('pause', function () { say('paused'); });
      }
      function scan() { document.querySelectorAll('audio').forEach(hook); }
      scan();
      new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true });
    })();
    """

    /// Suno's embed page sets the real audio only when its one play button is
    /// pressed (calling play() on the placeholder audio breaks it). Answers whether
    /// the song's audio is there yet, pressing the button when it is not.
    private static let startScript = """
    (function () {
      var media = document.querySelector('audio');
      if (media && media.src.indexOf('blob:') === 0) { return 'ready'; }
      var button = document.querySelector('button');
      if (button) { button.click(); return 'pressed'; }
      return 'waiting';
    })();
    """

    private static let holdScript = "document.querySelectorAll('audio').forEach(function (a) { a.pause(); a.muted = true; });"
    private static let releaseScript = """
    window.__ariWarm = false;
    document.querySelectorAll('audio').forEach(function (a) {
      if (a.src.indexOf('blob:') === 0) { a.muted = false; a.play(); }
    });
    """

    /// Plays or pauses the song in Suno's player.
    private static let toggleScript = """
    (function () { var a = document.querySelector('audio');
      if (!a || a.src.indexOf('blob:') !== 0) { return; }
      if (a.paused) { a.play(); } else { a.pause(); } })();
    """

    private static let muteScript = "document.querySelectorAll('audio').forEach(function (a) { a.muted = true; });"

    override init() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        super.init()
        webView = makeWebView()
    }

    private func makeWebView(warm: Bool = false) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let controller = WKUserContentController()
        if warm {
            controller.addUserScript(WKUserScript(source: "window.__ariWarm = true;",
                                                  injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        controller.addUserScript(WKUserScript(source: Self.hook, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        controller.add(WeakScriptHandler(self), name: "ariEnded")
        configuration.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        #if os(iOS)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        #endif
        return view
    }

    private func discard(_ view: WKWebView) {
        view.configuration.userContentController.removeAllUserScripts()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "ariEnded")
        view.load(URLRequest(url: URL(string: "about:blank")!))
    }

    nonisolated func userContentController(_ controller: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        guard message.name == "ariEnded", let word = message.body as? String,
              let source = message.webView else { return }
        let sender = ObjectIdentifier(source)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let pending = self.pending, ObjectIdentifier(pending) == sender {
                // Only the arrival of the next song matters from a page still loading.
                if word == "playing" { self.promotePending() }
                return
            }
            if let warm = self.warm, ObjectIdentifier(warm.view) == sender {
                // A song loaded ahead starts muted the moment its audio is there; stop it.
                if word == "playing", !warm.isReady {
                    _ = try? await warm.view.evaluateJavaScript(Self.holdScript)
                    self.warm?.isReady = true
                }
                return
            }
            guard ObjectIdentifier(self.webView) == sender else { return }
            // The old page is only being kept alive; what it reports no longer counts.
            if self.pending != nil { return }
            switch word {
            case "ended": self.isPlaying = false; self.onEnded?()
            case "playing":
                let first = !self.isPlaying
                self.isPlaying = true
                self.markStarting(false)
                if first { self.prepareNext() }
            case "paused": self.isPlaying = false
            case "next": self.onNext?()
            case "previous": self.onPrevious?()
            default: break
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let page = ObjectIdentifier(webView)
        Task { @MainActor [weak self] in self?.start(page: page) }
    }

    /// Presses the embed page's play button from here, again every couple of
    /// seconds until the song's audio is there. Works with the app in the background.
    private func start(page: ObjectIdentifier) {
        guard !showsFullPage, track != nil else { return }
        let view: WKWebView
        var songID = track?.id
        if let pending, ObjectIdentifier(pending) == page { view = pending }
        else if ObjectIdentifier(webView) == page { view = webView }
        else if let warm, ObjectIdentifier(warm.view) == page { view = warm.view; songID = warm.trackID }
        else { return }
        let id = songID
        Task { [weak self, weak view] in
            for _ in 0..<10 {
                guard let self, let view, !self.showsFullPage else { return }
                // Stop pressing once the page is no longer one this player holds.
                let held = self.webView === view || self.pending === view || self.warm?.view === view
                guard held, id != nil else { return }
                let state = try? await view.evaluateJavaScript(Self.startScript) as? String
                if state == "ready" { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The next song has started: show its page and let go of the old one.
    private func promotePending() {
        guard let next = pending else { return }
        let old = webView
        pending = nil
        webView = next
        discard(old)
        isPlaying = true
        markStarting(false)
        prepareNext()
    }

    /// The song loaded ahead becomes the current one, with no page load.
    private func promoteWarm() {
        guard let ready = warm?.view else { return }
        let old = webView
        warm = nil
        webView = ready
        discard(old)
        ready.evaluateJavaScript(Self.releaseScript, completionHandler: nil)
        prepareNext()
    }

    /// Loads the song that follows, paused, so skipping or the end of this one is instant.
    func prepareNext() {
        guard !showsFullPage, let next = nextToWarm?(), next.id != track?.id else {
            if let stale = warm { discard(stale.view); warm = nil }
            return
        }
        if warm?.trackID == next.id { return }
        if let stale = warm { discard(stale.view) }
        guard let url = Self.embedURL(for: next) else { warm = nil; return }
        let view = makeWebView(warm: true)
        warm = WarmPage(trackID: next.id, view: view)
        view.load(URLRequest(url: url))
    }

    private static func embedURL(for track: SoundboardTrack) -> URL? {
        guard track.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return URL(string: "https://suno.com/embed/\(track.id)")
    }

    func load(_ next: SoundboardTrack?) {
        guard next?.id != track?.id else { return }
        guard next != nil else { stop(); return }
        let hadSong = track != nil
        // A player the person minimized stays minimized for the next song.
        if !hadSong { isMinimized = false }
        track = next
        showsFullPage = false
        isPlaying = false
        markStarting(true)
        #if os(iOS)
        // Playback category, so the music continues with the screen locked or
        // Ari in the background, and shows in the system's media controls.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        guard let url = address else { return }
        if let ready = warm, ready.trackID == next?.id {
            if ready.isReady {
                promoteWarm()
                return
            }
            // Still loading: let it finish, and play as soon as it can.
            warm = nil
            if let stale = pending { discard(stale) }
            pending = ready.view
            ready.view.evaluateJavaScript(Self.releaseScript, completionHandler: nil)
            return
        }
        if hadSong {
            // The old song keeps playing, muted, until the new page's song starts.
            webView.evaluateJavaScript(Self.muteScript, completionHandler: nil)
            if let stale = pending { discard(stale) }
            let incoming = makeWebView()
            pending = incoming
            incoming.load(URLRequest(url: url))
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func reload() {
        if let stale = pending { discard(stale); pending = nil }
        if let stale = warm { discard(stale.view); warm = nil }
        guard let url = address else {
            webView.load(URLRequest(url: URL(string: "about:blank")!))
            return
        }
        webView.load(URLRequest(url: url))
    }

    /// The embeddable player; the full song page asks phones to get the Suno app.
    var address: URL? {
        guard let track else { return nil }
        if showsFullPage { return track.songPage }
        guard track.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return track.songPage }
        return URL(string: "https://suno.com/embed/\(track.id)")
    }

    private func markStarting(_ starting: Bool) {
        startingTimeout?.cancel()
        isStarting = starting
        guard starting else { return }
        // A song that never starts must not look like it is playing forever.
        startingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.isStarting else { return }
            self.stop()
        }
    }

    func togglePlayback() {
        webView.evaluateJavaScript(Self.toggleScript, completionHandler: nil)
    }

    func stop() {
        track = nil
        isPlaying = false
        markStarting(false)
        if let stale = pending { discard(stale); pending = nil }
        if let stale = warm { discard(stale.view); warm = nil }
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }
}

/// Holds whichever web view the player is showing, so the page never rebuilds (and
/// never stops) when the dock is resized, and a new song's page can take over.
#if os(iOS)
private struct SunoWebSurface: UIViewRepresentable {
    let webView: WKWebView
    let extras: [WKWebView]
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ host: UIView, context: Context) {
        let wanted = [webView] + extras
        for view in host.subviews where !wanted.contains(where: { $0 === view }) { view.removeFromSuperview() }
        for (index, view) in wanted.enumerated() where view.superview !== host {
            view.frame = host.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(view)
            _ = index
        }
        // Other pages sit behind the current one, nearly invisible but on screen, so
        // they load like a visible page does.
        for view in extras { view.alpha = 0.01; view.isUserInteractionEnabled = false; host.sendSubviewToBack(view) }
        webView.alpha = 1
        webView.isUserInteractionEnabled = true
        host.bringSubviewToFront(webView)
    }
}
#else
private struct SunoWebSurface: NSViewRepresentable {
    let webView: WKWebView
    let extras: [WKWebView]
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ host: NSView, context: Context) {
        let wanted = [webView] + extras
        for view in host.subviews where !wanted.contains(where: { $0 === view }) { view.removeFromSuperview() }
        for view in wanted where view.superview !== host {
            view.frame = host.bounds
            view.autoresizingMask = [.width, .height]
            host.addSubview(view)
        }
        for view in extras { view.alphaValue = 0.01 }
        webView.alphaValue = 1
    }
}
#endif

/// A bar with the song's name, minimize and close, over Suno's player. Minimized,
/// the player shrinks out of sight but keeps playing.
private struct SunoWebDock: View {
    @ObservedObject var web: SunoWebPlayer
    @ObservedObject var board: SoundboardModel
    let onClose: () -> Void

    var body: some View {
        if let track = web.track {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    TrackArt(track: track).frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text("Playing from Suno").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if track.songPage != nil, !web.isMinimized {
                        Button(web.showsFullPage ? "Player" : "Song Page") {
                            web.showsFullPage.toggle()
                            web.isMinimized = false
                            web.reload()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                    Button { Task { await board.playPrevious() } } label: { Image(systemName: "backward.fill") }
                        .buttonStyle(.borderless).disabled(!board.hasPrevious)
                        .accessibilityLabel("Previous song")
                    Button { web.togglePlayback() } label: {
                        Image(systemName: web.isPlaying ? "pause.fill" : "play.fill").frame(width: 24)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(web.isPlaying ? "Pause" : "Play")
                    Button { Task { await board.playNext() } } label: { Image(systemName: "forward.fill") }
                        .buttonStyle(.borderless).disabled(!board.hasNext)
                        .accessibilityLabel("Next song")
                    Button {
                        withAnimation(.snappy) { web.isMinimized.toggle() }
                    } label: {
                        Image(systemName: web.isMinimized ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(web.isMinimized ? "Show player" : "Minimize player")
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Stop and close player")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                // Kept in the screen at a sliver of a point when minimized, so Suno's
                // player is never torn down.
                SunoWebSurface(webView: web.webView, extras: web.extraViews)
                    .frame(height: web.isMinimized ? 1 : (web.showsFullPage ? 460 : 190))
                    .opacity(web.isMinimized ? 0.01 : 1)
                    .allowsHitTesting(!web.isMinimized)
                    .clipped()
            }
            .background(.ultraThinMaterial)
            .overlay(alignment: .top) { Divider() }
        }
    }
}


/// Keeps the page's message handler from holding the player alive.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}


/// What the naming alert is for.
private enum PlaylistNaming {
    case new(SoundboardTrack?)
    case rename(String)

    var title: LocalizedStringKey {
        switch self {
        case .new: return "New Playlist"
        case .rename: return "Rename Playlist"
        }
    }
    var buttonTitle: LocalizedStringKey {
        switch self {
        case .new: return "Create"
        case .rename: return "Rename"
        }
    }
}


// MARK: - Lock screen and media keys

/// Shows the song in the system's media controls (lock screen, Control Center,
/// headphones, Mac media keys) and answers them. Only a title, the source and the
/// cover, which the screen already shows, are handed to the system.
@MainActor
final class SoundboardMediaControls: ObservableObject {
    private weak var board: SoundboardModel?
    private weak var web: SunoWebPlayer?
    private var bag: Set<AnyCancellable> = []
    private var artwork: (id: String, art: MPMediaItemArtwork)?
    private var artworkLoading: String?

    func attach(board: SoundboardModel, web: SunoWebPlayer) {
        guard self.board == nil else { return }
        self.board = board
        self.web = web
        registerCommands()
        let player = board.player
        // `@Published` announces before it changes; hopping to the next turn of the
        // run loop reads the new values.
        Publishers.MergeMany([
            player.$currentID.map { _ in }.eraseToAnyPublisher(),
            player.$isPlaying.map { _ in }.eraseToAnyPublisher(),
            player.$duration.map { _ in }.eraseToAnyPublisher(),
            web.$track.map { _ in }.eraseToAnyPublisher(),
            web.$isPlaying.map { _ in }.eraseToAnyPublisher(),
            web.$isStarting.map { _ in }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.refresh() }
        .store(in: &bag)
    }

    func detach() {
        bag.removeAll()
        board = nil
        web = nil
        let center = MPRemoteCommandCenter.shared()
        for command in [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
                        center.nextTrackCommand, center.previousTrackCommand,
                        center.changePlaybackPositionCommand] {
            command.removeTarget(nil)
            command.isEnabled = false
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func registerCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in self?.setPlaying(true); return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.setPlaying(false); return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.setPlaying(nil); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.board?.playNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.board?.playPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                guard let self, self.web?.track == nil else { return }
                self.board?.player.seek(to: event.positionTime)
            }
            return .success
        }
    }

    /// nil toggles. Commands arrive on any thread.
    nonisolated private func setPlaying(_ wanted: Bool?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let web = self.web, web.track != nil {
                if wanted == nil || wanted != web.isPlaying { web.togglePlayback() }
            } else if let player = self.board?.player, player.currentID != nil {
                if wanted == nil || wanted != player.isPlaying { player.toggle() }
            }
        }
    }

    private func refresh() {
        guard let board, let web else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [:]
        let track: SoundboardTrack
        if let current = web.track {
            track = current
            let active = web.isPlaying || web.isStarting
            info[MPNowPlayingInfoPropertyPlaybackRate] = active ? 1.0 : 0.0
            if let length = current.duration { info[MPMediaItemPropertyPlaybackDuration] = length }
            center.playbackState = active ? .playing : .paused
        } else if let current = board.currentTrack {
            track = current
            let player = board.player
            info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.position
            if player.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = player.duration }
            center.playbackState = player.isPlaying ? .playing : .paused
        } else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = "Soundboard · " + track.source.name
        if let artwork, artwork.id == track.id { info[MPMediaItemPropertyArtwork] = artwork.art }
        center.nowPlayingInfo = info
        loadArtwork(for: track)
    }

    private func loadArtwork(for track: SoundboardTrack) {
        guard artwork?.id != track.id, artworkLoading != track.id, let url = track.coverURL else { return }
        artworkLoading = track.id
        Task { [weak self] in
            let data = try? await URLSession(configuration: .ephemeral).data(from: url).0
            await MainActor.run {
                guard let self else { return }
                self.artworkLoading = nil
                #if canImport(UIKit)
                let image = data.flatMap { UIImage(data: $0) }
                #else
                let image = data.flatMap { NSImage(data: $0) }
                #endif
                guard let image else { return }
                self.artwork = (track.id, MPMediaItemArtwork(boundsSize: image.size) { _ in image })
                self.refresh()
            }
        }
    }
}
