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

enum SoundboardSource: String, Codable, CaseIterable, Identifiable {
    case suno
    case elevenLabs

    var id: String { rawValue }
    var name: String { self == .suno ? "Suno" : "ElevenLabs" }
}

/// One piece of music in the collection, from either service.
struct SoundboardTrack: Codable, Identifiable, Equatable {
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
    var source: SoundboardSource = .suno
    /// What was typed to make it, kept so it can be edited and made again.
    var prompt: String?

    init(id: String, title: String, duration: Double? = nil, lyrics: String? = nil, style: String? = nil,
         coverURL: URL? = nil, songPage: URL? = nil, status: String, created: Date,
         fileName: String? = nil, source: SoundboardSource = .suno, prompt: String? = nil) {
        self.id = id; self.title = title; self.duration = duration; self.lyrics = lyrics
        self.style = style; self.coverURL = coverURL; self.songPage = songPage
        self.status = status; self.created = created; self.fileName = fileName; self.source = source
        self.prompt = prompt
    }

    /// Older saved collections have no source: they were all Suno's.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  title: try c.decode(String.self, forKey: .title),
                  duration: try c.decodeIfPresent(Double.self, forKey: .duration),
                  lyrics: try c.decodeIfPresent(String.self, forKey: .lyrics),
                  style: try c.decodeIfPresent(String.self, forKey: .style),
                  coverURL: try c.decodeIfPresent(URL.self, forKey: .coverURL),
                  songPage: try c.decodeIfPresent(URL.self, forKey: .songPage),
                  status: try c.decode(String.self, forKey: .status),
                  created: try c.decode(Date.self, forKey: .created),
                  fileName: try c.decodeIfPresent(String.self, forKey: .fileName),
                  source: try c.decodeIfPresent(SoundboardSource.self, forKey: .source) ?? .suno,
                  prompt: try c.decodeIfPresent(String.self, forKey: .prompt))
    }

    /// Text to start an edit from: what was typed, else the style Suno wrote, else the title.
    var remakeText: String? {
        for text in [prompt, style, title] {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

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
    static func songs(in result: MCPToolResult, now: Date = Date()) -> [SoundboardTrack] {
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

    static func song(_ clip: [String: Any], now: Date = Date()) -> SoundboardTrack? {
        guard let id = clip["id"] as? String, !id.isEmpty else { return nil }
        let metadata = clip["metadata"] as? [String: Any] ?? [:]
        let title = (clip["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let created = (clip["created_at"] as? String).flatMap { Self.date($0) } ?? now
        var status = clip["status"] as? String ?? "pending"
        if clip["error"] is [String: Any] || (clip["error"] as? String)?.isEmpty == false { status = "error" }
        return SoundboardTrack(
            id: id,
            title: title.isEmpty ? String(localized: "Untitled") : title,
            duration: (metadata["duration"] as? NSNumber)?.doubleValue,
            lyrics: nonEmpty(metadata["lyrics"] as? String),
            style: nonEmpty(metadata["style"] as? String),
            coverURL: secureURL(clip["cover_image_url"] as? String),
            songPage: secureURL(clip["song_url"] as? String),
            status: status,
            created: created,
            fileName: nil, source: .suno)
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

// MARK: - What to ask Suno for

enum SunoVoice: String, CaseIterable, Identifiable {
    case any, male, female
    var id: String { rawValue }
}

/// One request for songs. Suno has two modes and they cannot be mixed: a
/// description alone (Suno writes the lyrics and style), or custom lyrics with
/// an optional style and title.
struct SunoSongRequest: Equatable {
    var description: String?
    var lyrics: String?
    var style: String?
    var title: String?
    var instrumental = false
    var voice: SunoVoice = .any

    func arguments(key: String) -> [String: Any] {
        var arguments: [String: Any] = ["idempotency_key": key]
        func put(_ name: String, _ value: String?) {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { arguments[name] = trimmed }
        }
        if let description {
            put("description", description)
        } else {
            put("lyrics", lyrics)
            put("style", style)
            put("title", title)
        }
        if instrumental {
            arguments["instrumental"] = true
        } else if voice != .any {
            arguments["vocal_gender"] = voice.rawValue
        }
        return arguments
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
        try await startSongs(SunoSongRequest(description: description, instrumental: instrumental), key: key)
    }

    func startSongs(_ request: SunoSongRequest, key: String) async throws -> [String] {
        let client = try await connectedClient()
        let result = try await client.callTool(name: "audio-create", arguments: request.arguments(key: key))
        try SunoReply.check(result)
        let ids = SunoReply.clipIDs(in: result)
        guard !ids.isEmpty else { throw SunoSongError.noSongsStarted }
        return ids
    }

    /// Waits up to about a minute for the songs, returning how they stand.
    func checkSongs(ids: [String]) async throws -> [SoundboardTrack] {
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



extension SunoAccount {

    /// One page of the person's Suno library, newest first.
    func libraryPage(cursor: String?) async throws -> (songs: [SoundboardTrack], next: String?) {
        let client = try await connectedClient()
        var arguments: [String: Any] = ["limit": 50]
        if let cursor { arguments["cursor"] = cursor }
        let result = try await client.callTool(name: "library-list", arguments: arguments)
        try SunoReply.check(result)
        let songs = SunoReply.songs(in: result).filter { $0.status == "complete" }
        let next = SunoReply.objects(result).lazy.compactMap { $0["next_cursor"] as? String }.first
        return (songs, next?.isEmpty == false ? next : nil)
    }
}
