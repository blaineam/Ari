//
//  ModelStorage.swift
//  Ari
//
//  The one place that decides where downloaded language-model data lives.
//
//  macOS: ~/Library/Application Support/Ari/Models/{huggingface/models, mlx-models}
//  (inside the app container when sandboxed). Documents is the user's own
//  folder on a Mac, so model data never goes there.
//  iOS / iPadOS / visionOS: the app container's Documents folder, as before.
//
//  Every model path lookup (resolver, delete, scan, import, download) goes
//  through `MLXModelDownloader.modelsDirectory` / `hubCacheDirectory`, which read
//  from here. `HubApi` is always given `hubDownloadBase` explicitly because its
//  own default is `Documents/huggingface`.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum ModelStorage {

    // MARK: Locations

    /// Test hook: when set, replaces the platform root and skips the launch migration.
    nonisolated(unsafe) static var rootOverride: URL?

    /// Root that holds `huggingface/` and `mlx-models/`.
    static var root: URL {
        if let rootOverride { return rootOverride }
        _ = launchMigration
        return platformRoot()
    }

    static func platformRoot(fileManager fm: FileManager = .default) -> URL {
        #if os(macOS)
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Ari/Models", isDirectory: true)
        #else
        return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
    }

    /// Symlink farm the resolver checks first (`mlx-models/<name>` -> hub snapshot).
    static var modelsDirectory: URL {
        let dir = root.appendingPathComponent("mlx-models", isDirectory: true)
        ensureExists(dir)
        return dir
    }

    /// Base handed to `HubApi(downloadBase:)`; snapshots land in `<base>/models/<repo id>`.
    static var hubDownloadBase: URL {
        root.appendingPathComponent("huggingface", isDirectory: true)
    }

    static var hubCacheDirectory: URL {
        hubDownloadBase.appendingPathComponent("models", isDirectory: true)
    }

    private static func ensureExists(_ dir: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dir.path) else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(macOS)
        if rootOverride == nil { excludeFromBackup(root) }
        #endif
    }

    /// Model data is large and re-downloadable: keep it out of Time Machine and iCloud backups.
    static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    // MARK: Launch migration

    /// Runs once per process, before any path is handed out.
    private static let launchMigration: Void = {
        #if os(macOS)
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let target = platformRoot()
        migrateLegacyLayout(legacyRoot: docs, newRoot: target)
        if fm.fileExists(atPath: target.path) { excludeFromBackup(target) }
        #endif
    }()

    /// Touch at launch so the migration happens before the first model lookup.
    static func prepare() { _ = root }

    struct MigrationReport: Equatable {
        var movedHubEntries = 0
        var movedModelEntries = 0
        var relinkedSymlinks = 0
        var leftInPlace: [String] = []
        var removedEmptyFolders = 0
    }

    /// Moves `<legacyRoot>/huggingface/models` and `<legacyRoot>/mlx-models` under `newRoot`.
    ///
    /// Only `rename(2)` is used: same volume, no copy, and a rename that cannot be done
    /// (other volume, name taken) leaves the source untouched. Nothing is deleted except
    /// legacy folders that are empty afterwards. Safe to run any number of times.
    @discardableResult
    static func migrateLegacyLayout(legacyRoot: URL, newRoot: URL) -> MigrationReport {
        var report = MigrationReport()
        let fm = FileManager.default
        let legacyHub = legacyRoot.appendingPathComponent("huggingface/models", isDirectory: true)
        let legacyMLX = legacyRoot.appendingPathComponent("mlx-models", isDirectory: true)
        let newHub = newRoot.appendingPathComponent("huggingface/models", isDirectory: true)
        let newMLX = newRoot.appendingPathComponent("mlx-models", isDirectory: true)

        let hubExists = isDirectory(legacyHub)
        let mlxExists = isDirectory(legacyMLX)
        guard hubExists || mlxExists else { return report }

        // Prefixes a symlink in mlx-models may use to name the old hub folder.
        var oldHubPrefixes = [legacyHub.path, legacyHub.resolvingSymlinksInPath().path]
        oldHubPrefixes = Array(Set(oldHubPrefixes))

        try? fm.createDirectory(at: newRoot, withIntermediateDirectories: true)

        // 1. Hub snapshots.
        if hubExists {
            if !fm.fileExists(atPath: newHub.path) {
                try? fm.createDirectory(at: newHub.deletingLastPathComponent(), withIntermediateDirectories: true)
                if rename(legacyHub, newHub) { report.movedHubEntries += 1 }
                else { report.leftInPlace.append(legacyHub.path) }
            } else {
                // New hub already exists (earlier partial run or fresh download): merge by org / repo.
                for org in children(of: legacyHub) {
                    let newOrg = newHub.appendingPathComponent(org.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: newOrg.path) {
                        if rename(org, newOrg) { report.movedHubEntries += 1 } else { report.leftInPlace.append(org.path) }
                        continue
                    }
                    for repo in children(of: org) {
                        let dest = newOrg.appendingPathComponent(repo.lastPathComponent)
                        if fm.fileExists(atPath: dest.path) { report.leftInPlace.append(repo.path); continue }
                        if rename(repo, dest) { report.movedHubEntries += 1 } else { report.leftInPlace.append(repo.path) }
                    }
                    removeIfEmpty(org, &report)
                }
            }
        }

        // 2. mlx-models entries (symlinks into the hub, or real folders).
        if mlxExists {
            try? fm.createDirectory(at: newMLX, withIntermediateDirectories: true)
            for entry in children(of: legacyMLX) {
                let name = entry.lastPathComponent
                let dest = newMLX.appendingPathComponent(name)
                if let linkTarget = try? fm.destinationOfSymbolicLink(atPath: entry.path) {
                    let absolute = linkTarget.hasPrefix("/")
                        ? linkTarget
                        : entry.deletingLastPathComponent().appendingPathComponent(linkTarget).standardized.path
                    var newTarget = absolute
                    for prefix in oldHubPrefixes where absolute == prefix || absolute.hasPrefix(prefix + "/") {
                        newTarget = newHub.path + absolute.dropFirst(prefix.count)
                        break
                    }
                    let relinked = newTarget != absolute
                    // Never point a link at a snapshot that did not make it across: one still at the old place was held
                    // back (a different download may already sit under its name in the new one).
                    if relinked && (fm.fileExists(atPath: absolute) || !fm.fileExists(atPath: newTarget)) { report.leftInPlace.append(entry.path); continue }
                    // Anything already at the destination (even a dangling link) is only replaced
                    // when it is itself a symlink, never a real folder.
                    if (try? fm.destinationOfSymbolicLink(atPath: dest.path)) != nil {
                        try? fm.removeItem(at: dest)
                    } else if fm.fileExists(atPath: dest.path) {
                        report.leftInPlace.append(entry.path); continue
                    }
                    do {
                        try fm.createSymbolicLink(atPath: dest.path, withDestinationPath: newTarget)
                        // Verified: the new link reads back and (if the old one resolved) resolves.
                        let ok = (try? fm.destinationOfSymbolicLink(atPath: dest.path)) == newTarget
                        if ok {
                            try? fm.removeItem(at: entry)
                            report.movedModelEntries += 1
                            if relinked { report.relinkedSymlinks += 1 }
                        } else { report.leftInPlace.append(entry.path) }
                    } catch { report.leftInPlace.append(entry.path) }
                } else {
                    if fm.fileExists(atPath: dest.path) { report.leftInPlace.append(entry.path); continue }
                    if rename(entry, dest) { report.movedModelEntries += 1 } else { report.leftInPlace.append(entry.path) }
                }
            }
        }

        // 3. Remove legacy folders only when nothing is left in them.
        removeIfEmpty(legacyMLX, &report)
        removeIfEmpty(legacyHub, &report)
        removeIfEmpty(legacyRoot.appendingPathComponent("huggingface", isDirectory: true), &report)
        return report
    }

    // MARK: Helpers

    private static func rename(_ from: URL, _ to: URL) -> Bool {
        Darwin.rename(from.path, to.path) == 0
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func children(of dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
    }

    /// Removes `dir` if it holds nothing but Finder droppings. Never removes anything with content.
    private static func removeIfEmpty(_ dir: URL, _ report: inout MigrationReport) {
        let fm = FileManager.default
        guard isDirectory(dir) else { return }
        let items = children(of: dir)
        guard items.allSatisfy({ $0.lastPathComponent == ".DS_Store" }) else { return }
        for item in items { try? fm.removeItem(at: item) }
        if (try? fm.removeItem(at: dir)) != nil { report.removedEmptyFolders += 1 }
    }
}
