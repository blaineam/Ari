//
//  FilmLibraryStorage.swift
//  Ari
//
//  Where films live, so a film started on the Mac opens on the iPhone.
//
//  Films used to live in Application Support — a folder that never leaves
//  the device — as one index.json holding every film. They now live in Ari's
//  iCloud Drive container, and each film keeps its own `film.json` inside
//  its own folder beside its clips. There is deliberately no shared index:
//  a shared index written by every device is exactly what lost private
//  conversations (see ConversationStoreRepair), and a folder listing cannot
//  be overwritten by a device that knows less.
//
//  Pure functions over directories so they can be tested on temporary
//  folders.
//

import Foundation
import os

private let filmLog = Logger(subsystem: "com.blaineam.Ari", category: "FilmLibrary")

enum FilmLibraryStorage {

    static let filmFile = "film.json"
    static let legacyIndex = "index.json"

    /// The same encoding the old index used, so dates read back identically.
    static func encode(_ film: Storyboard) throws -> Data {
        try JSONEncoder().encode(film)
    }

    static func decode(_ data: Data) -> Storyboard? {
        try? JSONDecoder().decode(Storyboard.self, from: data)
    }

    // MARK: Reading

    /// Every film in `directory`, newest first.
    ///
    /// Folders whose `film.json` iCloud has not delivered yet are asked for
    /// and skipped this time; the next read finds them.
    static func films(in directory: URL) -> [Storyboard] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return [] }
        var films: [Storyboard] = []
        for folder in entries {
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            requestDownloads(in: folder)
            if let film = newestFilm(in: folder) {
                films.append(film)
            }
        }
        return films.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// The newest of `film.json` and any iCloud conflict copies of it.
    static func newestFilm(in folder: URL) -> Storyboard? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let candidates = names.filter { $0 == filmFile || isConflictCopy($0) }
        return candidates
            .compactMap { name in (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap(decode) }
            .max { $0.modifiedAt < $1.modifiedAt }
    }

    /// "film 2.json", which is how iCloud keeps the other side of a conflict.
    static func isConflictCopy(_ name: String) -> Bool {
        guard name.hasPrefix("film "), name.hasSuffix(".json") else { return false }
        return Int(name.dropFirst("film ".count).dropLast(".json".count)) != nil
    }

    /// Asks iCloud for anything in `folder` it has not downloaded.
    static func requestDownloads(in folder: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(".") && name.hasSuffix(".icloud") {
            let real = String(name.dropFirst().dropLast(".icloud".count))
            try? fm.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(real))
        }
    }

    /// True if the file is here, or is in iCloud waiting to be downloaded.
    static func existsHereOrInCloud(_ url: URL) -> Bool {
        let fm = FileManager.default
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: url.path) || fm.fileExists(atPath: placeholder.path)
    }

    /// Waits for iCloud to deliver a file, asking for it first. True once the
    /// file is here; false if it never existed or did not arrive in time.
    ///
    /// A film opened on a second device refers to clips that are still in
    /// the cloud, and every reader — the poster, the player, the assembler —
    /// used to check `fileExists` once and treat "not yet" as "never".
    static func downloaded(_ url: URL, timeout: TimeInterval) async -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        guard existsHereOrInCloud(url) else { return false }
        try? fm.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return false }
            if fm.fileExists(atPath: url.path) { return true }
        }
        return fm.fileExists(atPath: url.path)
    }

    /// Waits for all of them at once.
    static func downloadAll(_ urls: [URL], timeout: TimeInterval) async {
        await withTaskGroup(of: Void.self) { group in
            for url in urls {
                group.addTask { _ = await downloaded(url, timeout: timeout) }
            }
        }
    }

    // MARK: Writing

    static func write(_ film: Storyboard, in directory: URL) throws {
        let folder = directory.appendingPathComponent(film.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encode(film).write(to: folder.appendingPathComponent(filmFile), options: .atomic)
    }

    // MARK: Moving the library

    /// Turns an old single-index library into per-film files, in place.
    ///
    /// The index is renamed rather than deleted, and a film whose folder
    /// already has a newer `film.json` is left as it is.
    static func splitLegacyIndex(in directory: URL) {
        let fm = FileManager.default
        let index = directory.appendingPathComponent(legacyIndex)
        guard let data = try? Data(contentsOf: index) else { return }
        let films: [Storyboard]
        if let all = try? JSONDecoder().decode([Storyboard].self, from: data) {
            films = all
        } else if let each = try? JSONDecoder().decode([Failable].self, from: data) {
            films = each.compactMap(\.value)
        } else {
            filmLog.warning("Legacy film index unreadable; left in place")
            return
        }
        for film in films {
            let folder = directory.appendingPathComponent(film.id.uuidString, isDirectory: true)
            if let existing = newestFilm(in: folder), existing.modifiedAt >= film.modifiedAt { continue }
            try? write(film, in: directory)
        }
        try? fm.moveItem(at: index, to: directory.appendingPathComponent("\(legacyIndex).migrated"))
        filmLog.notice("Split the legacy film index into \(films.count, privacy: .public) film files")
    }

    private struct Failable: Decodable {
        let value: Storyboard?
        init(from decoder: Decoder) throws { value = try? Storyboard(from: decoder) }
    }

    /// Moves every film from a device-only library into the shared one.
    ///
    /// A film only here is moved whole. A film in both places keeps the newer
    /// `film.json`, and gains any take or narration file only the local copy
    /// had — a render is never thrown away because the other side was edited
    /// later. `move` is how a file enters iCloud (`setUbiquitous` in the app;
    /// a plain move in tests).
    static func migrate(from local: URL, to shared: URL,
                        move: (URL, URL) throws -> Void) {
        let fm = FileManager.default
        guard local.standardizedFileURL != shared.standardizedFileURL else { return }
        splitLegacyIndex(in: local)
        guard let folders = try? fm.contentsOfDirectory(
            at: local, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
        try? fm.createDirectory(at: shared, withIntermediateDirectories: true)

        var moved = 0
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            let destination = shared.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            if !fm.fileExists(atPath: destination.path) {
                do {
                    try move(folder, destination)
                    moved += 1
                } catch {
                    filmLog.error("Could not move film \(folder.lastPathComponent, privacy: .public) to iCloud: \(error.localizedDescription, privacy: .public)")
                }
                continue
            }
            // In both places: keep every file, and the newer description.
            if let names = try? fm.contentsOfDirectory(atPath: folder.path) {
                for name in names where name != filmFile && !name.hasPrefix(".") {
                    let target = destination.appendingPathComponent(name)
                    guard !fm.fileExists(atPath: target.path) else { continue }
                    try? move(folder.appendingPathComponent(name), target)
                }
            }
            if let here = newestFilm(in: folder) {
                let there = newestFilm(in: destination)
                if there == nil || here.modifiedAt > there!.modifiedAt {
                    try? write(here, in: shared)
                }
            }
            moved += 1
        }
        if moved > 0 {
            filmLog.notice("Moved \(moved, privacy: .public) film(s) into iCloud")
        }
    }
}
