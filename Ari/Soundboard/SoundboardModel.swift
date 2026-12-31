//
//  SoundboardModel.swift
//  Ari
//
//  What Soundboard's screen shows: the music made with the person's own Suno or
//  ElevenLabs account, kept on this device, and the player that plays it.
//  Everything that reaches a service goes through `SunoAccount` or the
//  ElevenLabs store, so Fortress Mode already applies, and only what is typed
//  into Soundboard is ever sent.
//

import AVFoundation
import Combine
import Foundation

// MARK: - Playlists

/// A named, ordered list of songs the person puts together.
struct SoundboardPlaylist: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var trackIDs: [String] = []
}

// MARK: - The collection kept on this device

struct SunoSongStore {
    let folder: URL

    static var live: SunoSongStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return SunoSongStore(folder: base.appendingPathComponent("Soundboard", isDirectory: true))
    }

    private var index: URL { folder.appendingPathComponent("songs.json") }

    func fileURL(_ name: String) -> URL {
        folder.appendingPathComponent("Audio", isDirectory: true)
            .appendingPathComponent((name as NSString).lastPathComponent)
    }

    func load() -> [SoundboardTrack] {
        guard let data = try? Data(contentsOf: index),
              let tracks = try? JSONDecoder().decode([SoundboardTrack].self, from: data) else { return [] }
        return tracks
    }

    private var playlistIndex: URL { folder.appendingPathComponent("playlists.json") }

    func loadPlaylists() -> [SoundboardPlaylist] {
        guard let data = try? Data(contentsOf: playlistIndex),
              let lists = try? JSONDecoder().decode([SoundboardPlaylist].self, from: data) else { return [] }
        return lists
    }

    func savePlaylists(_ lists: [SoundboardPlaylist]) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(lists).write(to: playlistIndex, options: .atomic)
        } catch {}
    }

    func save(_ tracks: [SoundboardTrack]) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(tracks).write(to: index, options: .atomic)
        } catch {
            // The next change writes it again; nothing here is irreplaceable.
        }
    }

    func write(_ data: Data, id: String) throws -> String {
        let name = id.filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".mp3"
        let url = fileURL(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return name
    }

    func remove(_ track: SoundboardTrack) {
        if let name = track.fileName { try? FileManager.default.removeItem(at: fileURL(name)) }
    }
}

// MARK: - Playing

/// Plays a saved file or streams a song, with a position to show and move.
@MainActor
final class SoundboardPlayer: ObservableObject {
    /// The track that is loaded, playing or paused.
    @Published private(set) var currentID: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    /// Called once when the loaded track cannot be played.
    var onFailure: ((String) -> Void)?
    /// Called when the loaded track plays to its end.
    var onFinished: (() -> Void)?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var cancellables: Set<AnyCancellable> = []

    /// Other addresses to try, in order, when the one being played fails.
    private var fallbacks: [(url: URL, headers: [String: String])] = []

    func play(id: String, url: URL, headers: [String: String] = [:],
              fallbacks: [(url: URL, headers: [String: String])] = []) {
        begin(id: id, url: url, headers: headers)
        self.fallbacks = fallbacks
    }

    private func begin(id: String, url: URL, headers: [String: String]) {
        stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        let asset = headers.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let next = AVPlayer(playerItem: item)
        player = next
        currentID = id
        isLoading = true

        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                guard let self, self.player === next else { return }
                if status == .readyToPlay {
                    self.isLoading = false
                    let seconds = item.duration.seconds
                    if seconds.isFinite, seconds > 0 { self.duration = seconds }
                } else if status == .failed {
                    self.fail()
                }
            }
        }.store(in: &cancellables)
        item.publisher(for: \.duration).receive(on: DispatchQueue.main).sink { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === next else { return }
                if time.seconds.isFinite, time.seconds > 0 { self.duration = time.seconds }
            }
        }.store(in: &cancellables)
        next.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                guard let self, self.player === next else { return }
                self.isPlaying = status == .playing
                if status == .playing { self.isLoading = false }
            }
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player === next else { return }
                    self.position = 0
                    self.isPlaying = false
                    next.seek(to: .zero)
                    self.onFinished?()
                }
            }.store(in: &cancellables)
        timeObserver = next.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === next, time.seconds.isFinite else { return }
                self.position = time.seconds
            }
        }
        next.play()
    }

    func toggle() {
        guard let player else { return }
        if isPlaying {
            player.pause()
        } else {
            if duration > 0, position >= duration - 0.3 { player.seek(to: .zero) }
            player.play()
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        position = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player = nil
        cancellables.removeAll()
        currentID = nil
        fallbacks = []
        isPlaying = false
        isLoading = false
        position = 0
        duration = 0
    }

    private func fail() {
        if let id = currentID, !fallbacks.isEmpty {
            let next = fallbacks.removeFirst()
            let rest = fallbacks
            begin(id: id, url: next.url, headers: next.headers)
            fallbacks = rest
            return
        }
        stop()
        onFailure?(String(localized: "This song could not be played."))
    }
}

// MARK: - What Soundboard's screen shows

@MainActor
final class SoundboardModel: ObservableObject {

    /// The one board the Soundboard screen and conversations share.
    static let shared = SoundboardModel(account: .shared)

    static let sourceKey = "Soundboard_Source"
    static let lengthKey = "Soundboard_Seconds"

    @Published private(set) var playlists: [SoundboardPlaylist] = []
    /// The playlist being looked at; nil shows all music.
    @Published var selectedPlaylistID: String?
    @Published private(set) var isSyncing = false
    /// Counts edits, so the screen can scroll back to the composer.
    @Published private(set) var editSignal = 0
    /// The song whose Suno page is open for listening.
    @Published var webTrack: SoundboardTrack?
    @Published var prompt = ""
    @Published var instrumental = false
    @Published var source: SoundboardSource {
        didSet { defaults.set(source.rawValue, forKey: Self.sourceKey) }
    }
    /// ElevenLabs lets the person choose a length; Suno decides its own.
    @Published var seconds: Double {
        didSet { defaults.set(seconds, forKey: Self.lengthKey) }
    }
    @Published private(set) var tracks: [SoundboardTrack]
    @Published private(set) var credits: SunoCredits?
    @Published private(set) var isStarting = false
    /// Suno's custom mode: lyrics, style and title written by the person.
    @Published var customMode = false
    @Published var lyrics = ""
    @Published var style = ""
    @Published var title = ""
    @Published var voice: SunoVoice = .any
    @Published private(set) var savingID: String?
    @Published var message: String?
    /// A song waiting for the person to agree to spend a download credit.
    @Published var creditQuestion: SoundboardTrack?

    let player = SoundboardPlayer()
    private let account: SunoAccount
    private let store: SunoSongStore
    private let defaults: UserDefaults
    private let download: (URL) async throws -> Data
    private let compose: (String, Double, Bool) async throws -> Data
    private var watching: [String: Task<Void, Never>] = [:]

    init(account: SunoAccount? = nil, store: SunoSongStore = .live, defaults: UserDefaults = .standard,
         download: @escaping (URL) async throws -> Data = SoundboardModel.fetch,
         compose: ((String, Double, Bool) async throws -> Data)? = nil) {
        self.account = account ?? .shared
        self.store = store
        self.defaults = defaults
        self.download = download
        self.compose = compose ?? { prompt, seconds, instrumental in
            try await ElevenLabsVoiceStore.shared.composeMusic(
                prompt: prompt, seconds: seconds, instrumental: instrumental)
        }
        self.tracks = store.load()
        self.playlists = store.loadPlaylists()
        self.source = defaults.string(forKey: Self.sourceKey).flatMap(SoundboardSource.init) ?? .suno
        let saved = defaults.double(forKey: Self.lengthKey)
        self.seconds = ElevenLabsMusic.lengthRange.contains(saved) ? saved : 60
        player.onFailure = { [weak self] text in self?.message = text }
        player.onFinished = { [weak self] in Task { await self?.playNext() } }
    }

    static func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
            throw SunoSongError.unreadable
        }
        return data
    }

    var canMake: Bool {
        guard !isStarting else { return false }
        func has(_ text: String) -> Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if source == .suno, customMode {
            // Words to sing, or, with no vocals, at least a style to play.
            return instrumental ? (has(style) || has(lyrics)) : has(lyrics)
        }
        return has(prompt)
    }

    /// What Suno is asked for, from the composer as it stands.
    private var sunoRequest: SunoSongRequest {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if customMode {
            return SunoSongRequest(description: nil, lyrics: instrumental ? nil : lyrics, style: style,
                                   title: title, instrumental: instrumental, voice: voice)
        }
        return SunoSongRequest(description: text, instrumental: instrumental, voice: voice)
    }

    func file(for track: SoundboardTrack) -> URL? {
        guard let name = track.fileName else { return nil }
        let url = store.fileURL(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func refreshCredits() async {
        do {
            credits = try await account.credits()
        } catch {
            credits = nil
        }
    }

    // MARK: Making

    /// Call only after the person has agreed to the credits it spends.
    func makeMusic() async {
        switch source {
        case .suno: await makeWithSuno()
        case .elevenLabs: await makeWithElevenLabs()
        }
    }

    private func makeWithSuno() async {
        let request = sunoRequest
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canMake else { return }
        let wasCustom = customMode
        let made = title
        if await launchSuno(request, text: text, title: wasCustom ? made : nil) {
            prompt = ""
            if wasCustom { lyrics = ""; style = ""; title = "" }
        }
    }

    /// Asks Suno for songs and starts following them. True when Suno started them.
    private func launchSuno(_ request: SunoSongRequest, text: String, title: String?) async -> Bool {
        guard !isStarting else { return false }
        isStarting = true
        defer { isStarting = false }
        message = nil
        do {
            // One key for both tries: if the first answer is lost to a timeout after
            // Suno already started the songs, the retry returns them without charging again.
            let key = UUID().uuidString
            let ids: [String]
            do {
                ids = try await account.startSongs(request, key: key)
            } catch where Self.isTimeout(error) {
                ids = try await account.startSongs(request, key: key)
            }
            let now = Date()
            let custom = request.description == nil
            let shownTitle = title?.trimmingCharacters(in: .whitespaces) ?? ""
            for id in ids where !tracks.contains(where: { $0.id == id }) {
                tracks.insert(SoundboardTrack(
                    id: id,
                    title: custom && !shownTitle.isEmpty ? shownTitle : String(localized: "Making song…"),
                    lyrics: custom ? request.lyrics : nil, style: custom ? request.style : nil,
                    status: "pending", created: now, prompt: custom ? nil : text), at: 0)
            }
            persist()
            watch(ids)
            await refreshCredits()
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    // MARK: From a conversation

    /// True when a song can be made with Suno right now.
    var sunoIsReady: Bool { account.isSignedIn && !account.isBlockedByFortressMode }

    /// Makes the songs a conversation proposed. Call only after the person agreed
    /// to the credits; the composer is left as it was.
    func make(_ proposal: SongProposal) async -> Bool {
        guard sunoIsReady, let request = proposal.request else { return false }
        return await launchSuno(request, text: proposal.description ?? "", title: proposal.title)
    }

    /// Puts a proposed song in the composer to adjust before making it.
    func load(_ proposal: SongProposal) {
        source = .suno
        instrumental = proposal.instrumental
        voice = proposal.voice
        if proposal.request?.description != nil {
            customMode = false
            prompt = proposal.description ?? ""
        } else {
            customMode = true
            lyrics = proposal.lyrics ?? ""
            style = proposal.style ?? ""
            title = proposal.title ?? ""
        }
        editSignal += 1
    }

    private func makeWithElevenLabs() async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        message = nil
        let id = "eleven-" + UUID().uuidString
        let title = String(text.prefix(48))
        var pending = SoundboardTrack(id: id, title: title, style: text, status: "pending",
                                      created: Date(), source: .elevenLabs, prompt: text)
        tracks.insert(pending, at: 0)
        do {
            let audio = try await compose(text, seconds, instrumental)
            pending.fileName = try store.write(audio, id: id)
            pending.status = "complete"
            pending.duration = (try? AVAudioPlayer(data: audio))?.duration ?? seconds
            replace(pending)
            prompt = ""
        } catch {
            tracks.removeAll { $0.id == id }
            if !(error is CancellationError) { message = ElevenLabsMusic.message(for: error) }
        }
        persist()
    }

    /// Follows songs that are still being made, including after a relaunch.
    func resumeUnfinished() {
        let ids = tracks.filter { $0.source == .suno && $0.isMaking }.map(\.id)
        if !ids.isEmpty { watch(ids) }
        // An ElevenLabs track that was being made when Ari quit never arrives.
        let lost = tracks.filter { $0.source == .elevenLabs && $0.isMaking }
        if !lost.isEmpty {
            tracks.removeAll { track in lost.contains { $0.id == track.id } }
            persist()
        }
    }

    private func watch(_ ids: [String]) {
        let key = ids.sorted().joined(separator: ",")
        guard watching[key] == nil else { return }
        watching[key] = Task { [weak self] in
            // Each check waits up to a minute on Suno's side.
            // A wait that runs past the connection's limit is not a failure: the songs
            // are still being made, so ask again.
            for _ in 0..<24 {
                guard let self, !Task.isCancelled else { break }
                do {
                    let latest = try await self.account.checkSongs(ids: ids)
                    self.merge(latest)
                    if latest.allSatisfy(\.isFinished) { break }
                } catch where Self.isTimeout(error) {
                    try? await Task.sleep(for: .seconds(2))
                } catch {
                    self.message = error.localizedDescription
                    break
                }
            }
            self?.watching[key] = nil
        }
    }

    nonisolated static func isTimeout(_ error: Error) -> Bool {
        if (error as? URLError)?.code == .timedOut { return true }
        return (error as NSError).code == NSURLErrorTimedOut || error.localizedDescription.lowercased().contains("timed out")
    }

    private func merge(_ latest: [SoundboardTrack]) {
        for track in latest {
            guard let at = tracks.firstIndex(where: { $0.id == track.id }) else { continue }
            var merged = track
            merged.fileName = tracks[at].fileName
            merged.prompt = tracks[at].prompt
            tracks[at] = merged
        }
        persist()
    }

    private func replace(_ track: SoundboardTrack) {
        if let at = tracks.firstIndex(where: { $0.id == track.id }) { tracks[at] = track }
    }

    // MARK: Keeping

    /// Without `confirmed` this never spends anything; Suno says if a download
    /// credit is needed and the person is asked.
    func save(_ track: SoundboardTrack, confirmed: Bool = false) async {
        guard track.source == .suno, savingID == nil else { return }
        savingID = track.id
        defer { savingID = nil }
        message = nil
        do {
            for _ in 0..<4 {
                switch try await account.downloadLink(id: track.id, confirm: confirmed) {
                case .needsCredit:
                    creditQuestion = track
                    return
                case .preparing:
                    continue
                case .ready(let url):
                    let data = try await download(url)
                    let name = try store.write(data, id: track.id)
                    if let at = tracks.firstIndex(where: { $0.id == track.id }) { tracks[at].fileName = name }
                    persist()
                    return
                }
            }
            message = String(localized: "Suno is still preparing the song. Try again in a moment.")
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Listening

    /// A saved song plays from this device. A Suno song that is not saved is
    /// streamed from Suno with the person's own sign-in, so it can be heard
    /// without spending a download credit.
    func play(_ track: SoundboardTrack) async {
        if player.currentID == track.id {
            player.toggle()
            return
        }
        if let file = file(for: track) {
            webTrack = nil
            player.play(id: track.id, url: file)
            return
        }
        guard track.source == .suno, track.status != "error" else { return }
        // Suno does not let other apps stream its songs; it asks that a song is
        // played at its own page. Saved copies play natively above.
        guard !account.isBlockedByFortressMode else {
            message = String(localized: "Fortress Mode is on, so Ari will not contact Suno.")
            return
        }
        if track.songPage != nil {
            player.stop()
            webTrack = track
        } else {
            message = String(localized: "Save this song to Ari to listen to it here.")
        }
    }

    // MARK: Playlist

    /// Finished music that can be played from here: a saved file, or a Suno
    /// song with a page to play at.
    func isPlayable(_ track: SoundboardTrack) -> Bool {
        guard track.status == "complete" else { return false }
        return file(for: track) != nil || (track.source == .suno && track.songPage != nil)
    }

    /// True while a song is loaded in either player.
    var isMusicActive: Bool { webTrack != nil || player.currentID != nil }

    /// The song that is playing, whether in Ari's player or Suno's.
    var nowPlayingID: String? { webTrack?.id ?? player.currentID }

    /// Plays the next (or previous) playable song in the list, so a run of songs
    /// plays through. Stops at the end of the list.
    func playNext() async { await step(1) }
    func playPrevious() async { await step(-1) }

    private func step(_ direction: Int) async {
        let list = queue
        guard let id = nowPlayingID, let at = list.firstIndex(where: { $0.id == id }) else { return }
        var index = at + direction
        while list.indices.contains(index) {
            if isPlayable(list[index]) {
                await play(list[index])
                return
            }
            index += direction
        }
    }

    var hasNext: Bool { neighbor(1) }
    var hasPrevious: Bool { neighbor(-1) }

    private func neighbor(_ direction: Int) -> Bool {
        let list = queue
        guard let id = nowPlayingID, let at = list.firstIndex(where: { $0.id == id }) else { return false }
        var index = at + direction
        while list.indices.contains(index) {
            if isPlayable(list[index]) { return true }
            index += direction
        }
        return false
    }

    // MARK: Playlists

    var selectedPlaylist: SoundboardPlaylist? { playlists.first { $0.id == selectedPlaylistID } }

    /// What the screen lists: the chosen playlist in its own order, else everything.
    var visibleTracks: [SoundboardTrack] {
        guard let list = selectedPlaylist else { return tracks }
        return list.trackIDs.compactMap { id in tracks.first { $0.id == id } }
    }

    /// What plays through: the list on screen, or all music if the playing song
    /// is not in it.
    private var queue: [SoundboardTrack] {
        let shown = visibleTracks
        if let id = nowPlayingID, shown.contains(where: { $0.id == id }) { return shown }
        return tracks
    }

    /// Plays the visible list from its first playable song.
    func playAll() async {
        if let first = visibleTracks.first(where: { isPlayable($0) }) { await play(first) }
    }

    /// App Store screenshots and the website: a few finished songs and a playlist, in memory only,
    /// so no account is needed and nothing real is shown or saved.
    func seedScreenshotSongs() {
        guard AriScreenshotMode.isActive else { return }
        let titles = [
            String(localized: "Golden Hour Drive"), String(localized: "Rainy Sunday Piano"),
            String(localized: "Sunrise Over the Ridge"), String(localized: "Last Train Home"),
            String(localized: "Porch Light Waltz"), String(localized: "Salt and Static"),
        ]
        // Distinct enough that each song gets its own cover colours.
        let demoIDs = ["a3f81c7e", "5d02be94", "e79c4a16", "1b6d83f0", "c48e25a9", "7f0b9d32"]
        let lengths: [Double] = [196, 158, 214, 181, 167, 203]
        let now = Date()
        tracks = titles.enumerated().map { index, title in
            SoundboardTrack(id: demoIDs[index], title: title, duration: lengths[index],
                            status: "complete", created: now.addingTimeInterval(Double(-index) * 3600))
        }
        let drive = SoundboardPlaylist(name: String(localized: "Road Trip"),
                                       trackIDs: [demoIDs[0], demoIDs[2], demoIDs[3]])
        let quiet = SoundboardPlaylist(name: String(localized: "Quiet Evenings"),
                                       trackIDs: [demoIDs[1], demoIDs[4]])
        playlists = [drive, quiet]
        selectedPlaylistID = nil
    }

    @discardableResult
    func createPlaylist(named name: String, adding track: SoundboardTrack? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let list = SoundboardPlaylist(name: String(trimmed.prefix(60)), trackIDs: track.map { [$0.id] } ?? [])
        playlists.append(list)
        persistPlaylists()
        return list.id
    }

    func renamePlaylist(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let at = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[at].name = String(trimmed.prefix(60))
        persistPlaylists()
    }

    func deletePlaylist(_ id: String) {
        playlists.removeAll { $0.id == id }
        if selectedPlaylistID == id { selectedPlaylistID = nil }
        persistPlaylists()
    }

    /// Adds, or takes the song out if it is already in the playlist.
    func toggle(_ track: SoundboardTrack, in id: String) {
        guard let at = playlists.firstIndex(where: { $0.id == id }) else { return }
        if playlists[at].trackIDs.contains(track.id) {
            playlists[at].trackIDs.removeAll { $0 == track.id }
        } else {
            playlists[at].trackIDs.append(track.id)
        }
        persistPlaylists()
    }

    private func persistPlaylists() { store.savePlaylists(playlists) }

    // MARK: Editing

    /// Puts what made a song into the composer, to change and make anew. The song
    /// itself is never changed.
    func edit(_ track: SoundboardTrack) {
        // A Suno song made from its own lyrics comes back as lyrics and style.
        if track.source == .suno, track.prompt == nil, track.lyrics != nil || track.style != nil {
            editLyricsAndStyle(track)
            return
        }
        guard let text = track.remakeText else { return }
        customMode = false
        source = track.source
        prompt = text
        if track.source == .elevenLabs, let length = track.duration {
            seconds = min(max(length.rounded(), ElevenLabsMusic.lengthRange.lowerBound),
                          ElevenLabsMusic.lengthRange.upperBound)
        }
        editSignal += 1
    }

    /// Puts a Suno song's lyrics, style and title in the custom fields to change.
    func editLyricsAndStyle(_ track: SoundboardTrack) {
        guard track.source == .suno else { return }
        source = .suno
        customMode = true
        lyrics = track.lyrics ?? ""
        style = track.style ?? ""
        let untitled = String(localized: "Untitled")
        title = track.title == untitled ? "" : track.title
        instrumental = false
        editSignal += 1
    }

    // MARK: Syncing

    /// Brings the person's Suno library into Soundboard, so songs made before
    /// Ari, or on another device, are here too. Songs already here are kept as
    /// they are (saved copies and lyrics included).
    func syncLibrary(quiet: Bool = true) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            var cursor: String?
            var added = false
            for _ in 0..<6 {
                let page = try await account.libraryPage(cursor: cursor)
                for track in page.songs where !tracks.contains(where: { $0.id == track.id }) {
                    tracks.append(track)
                    added = true
                }
                guard let next = page.next else { break }
                cursor = next
            }
            if added {
                tracks.sort { $0.created > $1.created }
                persist()
            }
        } catch {
            if !quiet { message = String(localized: "Could not load your Suno library.") }
        }
    }

    /// Removes it from Ari only; a Suno song stays in the person's Suno library.
    func remove(_ track: SoundboardTrack) {
        if player.currentID == track.id { player.stop() }
        store.remove(track)
        tracks.removeAll { $0.id == track.id }
        for index in playlists.indices { playlists[index].trackIDs.removeAll { $0 == track.id } }
        persist()
        persistPlaylists()
    }

    var currentTrack: SoundboardTrack? {
        player.currentID.flatMap { id in tracks.first { $0.id == id } }
    }

    private func persist() { store.save(tracks) }
}


// MARK: - Songs proposed in a conversation

extension Notification.Name {
    /// Asks the chat screen to open Soundboard.
    static let openSoundboard = Notification.Name("AriOpenSoundboard")
}

/// A song the assistant proposes in a reply, as a fenced block:
///
///     ```song
///     {"title": "...", "style": "...", "lyrics": "...", "voice": "female"}
///     ```
///
/// Nothing is made until the person taps Make and agrees to the credits.
struct SongProposal: Equatable {
    static let fenceLanguage = "song"

    var title: String?
    var style: String?
    var lyrics: String?
    var description: String?
    var voice: SunoVoice = .any
    var instrumental = false

    init?(json: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return nil
        }
        func text(_ key: String, limit: Int) -> String? {
            // Smaller models often send tags as a list.
            let raw = (object[key] as? String)
                ?? (object[key] as? [String])?.joined(separator: ", ") ?? ""
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : String(value.prefix(limit))
        }
        title = text("title", limit: 100)
        style = text("style", limit: 500)
        lyrics = text("lyrics", limit: 5000)
        description = text("description", limit: 1000)
        voice = SunoVoice(rawValue: (object["voice"] as? String)?.lowercased() ?? "any") ?? .any
        instrumental = object["instrumental"] as? Bool ?? false
        guard request != nil else { return nil }
    }

    /// A reply's fenced block as a proposal. Models sometimes label it `json`, so
    /// that is accepted when it plainly describes a song.
    static func from(language: String?, content: String) -> SongProposal? {
        switch language?.lowercased() {
        case fenceLanguage:
            return SongProposal(json: content)
        case "json":
            guard let object = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any],
                  object["title"] != nil, object["style"] != nil || object["lyrics"] != nil else { return nil }
            return SongProposal(json: content)
        default:
            return nil
        }
    }

    /// Lyrics, or a style for an instrumental, make a custom request; otherwise a
    /// description (or the style) lets Suno write the words.
    var request: SunoSongRequest? {
        if lyrics != nil || (instrumental && style != nil) {
            return SunoSongRequest(description: nil, lyrics: instrumental ? nil : lyrics, style: style,
                                   title: title, instrumental: instrumental, voice: voice)
        }
        if let words = description ?? style {
            return SunoSongRequest(description: words, instrumental: instrumental, voice: voice)
        }
        return nil
    }

    /// The text given to the assistant, once per conversation, when Suno is ready.
    static let assistantHint = """
    [Soundboard] The user has Suno connected. When they ask you to make, write or compose a song \
    or music, write one short sentence and then include exactly one fenced code block whose \
    language is `song` (not json), holding JSON like this example:
    ```song
    {"title": "Paws on the Porch", "style": "country, warm, nostalgic", "lyrics": "[Verse 1]\\nLine one\\nLine two\\n\\n[Chorus]\\nLine three\\nLine four", "voice": "male", "instrumental": false}
    ```
    "style" is one string of genre and mood tags. Write the complete lyrics yourself in "lyrics", \
    using [Verse] and [Chorus] lines and \\n for line breaks, unless the user wants Suno to write \
    them (then leave "lyrics" out and add "description"). Never say a song has been made: the app \
    shows a Make button and the user decides. Do not name real artists or songs. Only use the \
    block when asked for a song or music.
    """
}
