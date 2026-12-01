//
//  SunoSongs.swift
//  Ari
//
//  Making, finding, saving and playing songs through the person's own Suno
//  account. Everything that reaches Suno goes through `SunoAccount`, so Fortress
//  Mode already applies. Only what is typed into Soundboard is ever sent.
//
//  The reply layouts here come from Suno's own tool descriptions and a read-only
//  check of a real account (field names only). Parsing is deliberately forgiving:
//  an unknown layout becomes a plain error, never a guess at a charge.
//

import AVFoundation
import Combine
import Foundation

// MARK: - Songs

struct SunoSong: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var duration: Double?
    var lyrics: String?
    var style: String?
    var coverURL: URL?
    var songPage: URL?
    /// pending, streaming, complete or error.
    var status: String
    var created: Date
    /// The saved copy inside Ari, once there is one.
    var fileName: String?

    var isFinished: Bool { status == "complete" || status == "error" }
    var isMaking: Bool { !isFinished }
}

struct SunoCredits: Equatable {
    var songs: Int
    var downloads: Int
}

enum SunoDownload: Equatable {
    case ready(URL)
    /// Suno would spend one of the person's download credits; ask first.
    case needsCredit
    case preparing
}

enum SunoSongError: LocalizedError, Equatable {
    case refused(String)
    case unreadable
    case noSongsStarted

    var errorDescription: String? {
        switch self {
        case .refused(let why):
            return String(localized: "Suno said no: \(why)")
        case .unreadable:
            return String(localized: "Suno answered in a way Ari did not understand.")
        case .noSongsStarted:
            return String(localized: "Suno did not start any songs.")
        }
    }
}

// MARK: - Reading Suno's replies

enum SunoReply {

    /// The JSON in a reply, from its structured half or from its text.
    static func objects(_ result: MCPToolResult) -> [[String: Any]] {
        var found: [[String: Any]] = []
        if let structured = result.structured { found.append(structured) }
        for item in result.content {
            guard let text = item.textValue,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { continue }
            if let dictionary = object as? [String: Any] { found.append(dictionary) }
        }
        return found
    }

    /// Throws Suno's own words when a call was refused.
    static func check(_ result: MCPToolResult) throws {
        guard result.isError else { return }
        let words = SunoReply.objects(result).lazy
            .compactMap { ($0["error"] as? String) ?? ($0["message"] as? String) }.first
            ?? result.content.compactMap(\.textValue).joined(separator: " ")
        throw SunoSongError.refused(String(words.prefix(240)))
    }

    /// Ids of the songs a creation started: `clip_ids`, as Suno documents.
    static func clipIDs(in result: MCPToolResult) -> [String] {
        for object in objects(result) {
            if let ids = object["clip_ids"] as? [String], !ids.isEmpty { return ids }
            if let clips = object["clips"] as? [[String: Any]] {
                let ids = clips.compactMap { $0["id"] as? String }
                if !ids.isEmpty { return ids }
            }
            if let id = object["id"] as? String { return [id] }
        }
        return []
    }

    /// Songs in a reply: the `clips` of a wait, or the reply itself when it is one song.
    static func songs(in result: MCPToolResult, now: Date = Date()) -> [SunoSong] {
        for object in objects(result) {
            if let clips = object["clips"] as? [[String: Any]], !clips.isEmpty {
                return clips.compactMap { song($0, now: now) }
            }
            if let items = object["items"] as? [[String: Any]] {
                return items.compactMap { song($0, now: now) }
            }
            if let one = song(object, now: now) { return [one] }
        }
        return []
    }

    static func song(_ clip: [String: Any], now: Date = Date()) -> SunoSong? {
        guard let id = clip["id"] as? String, !id.isEmpty else { return nil }
        let metadata = clip["metadata"] as? [String: Any] ?? [:]
        let title = (clip["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let created = (clip["created_at"] as? String).flatMap { Self.date($0) } ?? now
        var status = clip["status"] as? String ?? "pending"
        if clip["error"] is [String: Any] || (clip["error"] as? String)?.isEmpty == false { status = "error" }
        return SunoSong(
            id: id,
            title: title.isEmpty ? String(localized: "Untitled") : title,
            duration: (metadata["duration"] as? NSNumber)?.doubleValue,
            lyrics: nonEmpty(metadata["lyrics"] as? String),
            style: nonEmpty(metadata["style"] as? String),
            coverURL: secureURL(clip["cover_image_url"] as? String),
            songPage: secureURL(clip["song_url"] as? String),
            status: status,
            created: created,
            fileName: nil)
    }

    /// `account-usage`, whose layout was read from a real account.
    static func credits(in result: MCPToolResult) -> SunoCredits? {
        for object in objects(result) {
            guard let account = object["suno_account"] as? [String: Any] else { continue }
            return SunoCredits(
                songs: (account["credits_remaining"] as? NSNumber)?.intValue ?? 0,
                downloads: (account["download_credits_remaining"] as? NSNumber)?.intValue ?? 0)
        }
        return nil
    }

    static func download(in result: MCPToolResult) -> SunoDownload? {
        var links: [String] = []
        for item in result.content {
            if case .resourceLink(let uri, _, _) = item { links.append(uri) }
        }
        for object in objects(result) {
            let status = (object["status"] as? String)?.lowercased() ?? ""
            let reason = (object["reason"] as? String)?.lowercased() ?? ""
            if status == "requires_credit" || reason == "requires_credit" { return .needsCredit }
            if status == "processing" { return .preparing }
            for key in ["url", "download_url"] {
                if let link = object[key] as? String { links.append(link) }
            }
        }
        if let url = links.lazy.compactMap({ secureURL($0) }).first { return .ready(url) }
        return nil
    }

    /// Only https addresses are ever opened or fetched.
    static func secureURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func nonEmpty(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? plain.date(from: text)
    }
}

// MARK: - Calls

extension SunoAccount {

    func credits() async throws -> SunoCredits {
        let client = try await connectedClient()
        let result = try await client.callTool(name: "account-usage", arguments: [:])
        try SunoReply.check(result)
        guard let credits = SunoReply.credits(in: result) else { throw SunoSongError.unreadable }
        return credits
    }

    /// Asks Suno for songs. Through Suno's connector one request makes two songs
    /// and spends credits, so callers confirm with the person first. Max Mode is
    /// never set. The key makes a retried request return the same songs instead
    /// of charging again.
    func startSongs(description: String, instrumental: Bool, key: String) async throws -> [String] {
        let client = try await connectedClient()
        var arguments: [String: Any] = ["description": description, "idempotency_key": key]
        if instrumental { arguments["instrumental"] = true }
        let result = try await client.callTool(name: "audio-create", arguments: arguments)
        try SunoReply.check(result)
        let ids = SunoReply.clipIDs(in: result)
        guard !ids.isEmpty else { throw SunoSongError.noSongsStarted }
        return ids
    }

    /// Waits up to about a minute for the songs, returning how they stand.
    func checkSongs(ids: [String]) async throws -> [SunoSong] {
        let client = try await connectedClient()
        let result = try await client.callTool(name: "audio-wait",
                                               arguments: ["ids": ids, "until": "complete"])
        try SunoReply.check(result)
        let songs = SunoReply.songs(in: result)
        guard !songs.isEmpty else { throw SunoSongError.unreadable }
        return songs
    }

    /// A link to the song's file. Without `confirm` this never spends anything.
    func downloadLink(id: String, confirm: Bool) async throws -> SunoDownload {
        let client = try await connectedClient()
        var arguments: [String: Any] = ["id": id, "format": "mp3"]
        if confirm { arguments["confirm"] = true }
        let result = try await client.callTool(name: "audio-download", arguments: arguments)
        if result.isError, SunoReply.download(in: result) == .needsCredit { return .needsCredit }
        try SunoReply.check(result)
        guard let answer = SunoReply.download(in: result) else { throw SunoSongError.unreadable }
        return answer
    }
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

    func load() -> [SunoSong] {
        guard let data = try? Data(contentsOf: index),
              let songs = try? JSONDecoder().decode([SunoSong].self, from: data) else { return [] }
        return songs
    }

    func save(_ songs: [SunoSong]) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(songs).write(to: index, options: .atomic)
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

    func remove(_ song: SunoSong) {
        if let name = song.fileName { try? FileManager.default.removeItem(at: fileURL(name)) }
    }
}

// MARK: - Playing

@MainActor
final class SunoSongPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingID: String?
    private var player: AVAudioPlayer?

    func toggle(id: String, file: URL) {
        if playingID == id { stop(); return }
        stop()
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let next = try AVAudioPlayer(contentsOf: file)
            next.delegate = self
            guard next.play() else { return }
            player = next
            playingID = id
        } catch {
            playingID = nil
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == finished { self.stop() }
        }
    }
}

// MARK: - What Soundboard's screen shows

@MainActor
final class SoundboardModel: ObservableObject {

    @Published var prompt = ""
    @Published var instrumental = false
    @Published private(set) var songs: [SunoSong]
    @Published private(set) var credits: SunoCredits?
    @Published private(set) var isStarting = false
    @Published private(set) var savingID: String?
    @Published var message: String?
    /// A song waiting for the person to agree to spend a download credit.
    @Published var creditQuestion: SunoSong?

    let player = SunoSongPlayer()
    private let account: SunoAccount
    private let store: SunoSongStore
    private let download: (URL) async throws -> Data
    private var watching: [String: Task<Void, Never>] = [:]

    init(account: SunoAccount? = nil, store: SunoSongStore = .live,
         download: @escaping (URL) async throws -> Data = SoundboardModel.fetch) {
        self.account = account ?? .shared
        self.store = store
        self.download = download
        self.songs = store.load()
    }

    static func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
            throw SunoSongError.unreadable
        }
        return data
    }

    var canMake: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isStarting
    }

    func file(for song: SunoSong) -> URL? {
        guard let name = song.fileName else { return nil }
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

    /// Call only after the person has agreed to spend credits.
    func makeSongs() async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        message = nil
        do {
            let ids = try await account.startSongs(description: text, instrumental: instrumental,
                                                   key: UUID().uuidString)
            let now = Date()
            for id in ids where !songs.contains(where: { $0.id == id }) {
                songs.insert(SunoSong(id: id, title: String(localized: "Making song…"), status: "pending",
                                      created: now), at: 0)
            }
            persist()
            prompt = ""
            watch(ids)
            await refreshCredits()
        } catch {
            message = error.localizedDescription
        }
    }

    /// Follows songs that are still being made, including after a relaunch.
    func resumeUnfinished() {
        let ids = songs.filter(\.isMaking).map(\.id)
        if !ids.isEmpty { watch(ids) }
    }

    private func watch(_ ids: [String]) {
        let key = ids.sorted().joined(separator: ",")
        guard watching[key] == nil else { return }
        watching[key] = Task { [weak self] in
            // Each check waits up to a minute on Suno's side.
            for _ in 0..<12 {
                guard let self, !Task.isCancelled else { break }
                do {
                    let latest = try await self.account.checkSongs(ids: ids)
                    self.merge(latest)
                    if latest.allSatisfy(\.isFinished) { break }
                } catch {
                    self.message = error.localizedDescription
                    break
                }
            }
            self?.watching[key] = nil
        }
    }

    private func merge(_ latest: [SunoSong]) {
        for song in latest {
            guard let at = songs.firstIndex(where: { $0.id == song.id }) else { continue }
            var merged = song
            merged.fileName = songs[at].fileName
            songs[at] = merged
        }
        persist()
    }

    /// Without `confirmed` this never spends anything; Suno says if a download
    /// credit is needed and the person is asked.
    func save(_ song: SunoSong, confirmed: Bool = false) async {
        guard savingID == nil else { return }
        savingID = song.id
        defer { savingID = nil }
        message = nil
        do {
            for _ in 0..<4 {
                switch try await account.downloadLink(id: song.id, confirm: confirmed) {
                case .needsCredit:
                    creditQuestion = song
                    return
                case .preparing:
                    continue
                case .ready(let url):
                    let data = try await download(url)
                    let name = try store.write(data, id: song.id)
                    if let at = songs.firstIndex(where: { $0.id == song.id }) { songs[at].fileName = name }
                    persist()
                    return
                }
            }
            message = String(localized: "Suno is still preparing the song. Try again in a moment.")
        } catch {
            message = error.localizedDescription
        }
    }

    func play(_ song: SunoSong) {
        guard let url = file(for: song) else { return }
        player.toggle(id: song.id, file: url)
        objectWillChange.send()
    }

    /// Removes it from Ari only; it stays in the person's Suno library.
    func remove(_ song: SunoSong) {
        if player.playingID == song.id { player.stop() }
        store.remove(song)
        songs.removeAll { $0.id == song.id }
        persist()
    }

    private func persist() { store.save(songs) }
}
