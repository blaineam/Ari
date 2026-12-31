//
//  ConversationStoreRepair.swift
//  Ari
//
//  Keeping the per-file conversation store whole across devices.
//
//  Every device writes `conversations/index.json`, and every device lists
//  conversations from it. Private conversations were listed ONLY from it —
//  the self-heal that rebuilds the index from disk deliberately skipped
//  encrypted files — and every save rewrote the index from whatever that
//  device happened to hold in memory. One device with a partial private list
//  (an index it read before iCloud finished delivering, a file it could not
//  decrypt yet) therefore rewrote the index without the rest, iCloud carried
//  that index to every other device, and from then on nobody loaded them.
//  Measured on 2026-09-16: 69 private conversation files on disk, 3 in the
//  index.
//
//  Separately, iCloud Drive resolves two devices writing the same file by
//  keeping one and saving the other beside it as "<id> 2.json". Nothing read
//  those, so the messages only the losing copy had simply disappeared.
//
//  The functions here are pure over a directory and take their crypto as
//  parameters, so tests run them against temporary folders and a fake cipher
//  — never the real container or the real passphrase.
//

import Foundation
import CryptoKit
import os

private let repairLog = Logger(subsystem: "com.blaineam.Ari", category: "ConversationRepair")

enum ConversationStoreRepair {

    typealias Decrypt = (Data) throws -> Data
    typealias Encrypt = (Data) throws -> Data

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// The id of a primary conversation file: exactly "<UUID>.<ext>".
    static func primaryID(_ name: String, ext: String) -> UUID? {
        guard name.hasSuffix(".\(ext)") else { return nil }
        return UUID(uuidString: String(name.dropLast(ext.count + 1)))
    }

    /// The id of an iCloud conflict copy: "<UUID> <n>.<ext>".
    static func conflictID(_ name: String, ext: String) -> UUID? {
        guard name.hasSuffix(".\(ext)") else { return nil }
        let stem = name.dropLast(ext.count + 1)
        guard let space = stem.lastIndex(of: " "),
              Int(stem[stem.index(after: space)...]) != nil else { return nil }
        return UUID(uuidString: String(stem[..<space]))
    }

    static func isPlaceholder(_ conversation: Conversation) -> Bool {
        conversation.messages.count == 1
            && conversation.messages.first?.content == defaultMessage.content
            && conversation.history.isEmpty
    }

    // MARK: - Private conversations the index lost

    /// Private conversations on disk that the index does not list.
    ///
    /// Each is decrypted and returned; one that cannot be decrypted (the key
    /// is not here yet) is left exactly where it is, to be found next time.
    static func unindexedPrivateConversations(
        in directory: URL,
        index: [ChatModel.ConversationIndexEntry],
        decrypt: Decrypt
    ) -> [Conversation] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        let indexed = Set(index.map(\.id))
        var found: [Conversation] = []
        var unreadable = 0
        for name in names {
            guard let id = primaryID(name, ext: "encrypted"), !indexed.contains(id) else { continue }
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let plain = try? decrypt(data),
                  var conversation = try? decoder().decode(Conversation.self, from: plain) else {
                unreadable += 1
                continue
            }
            guard !isPlaceholder(conversation) else { continue }
            conversation.isPrivate = true
            found.append(conversation)
        }
        if !found.isEmpty || unreadable > 0 {
            repairLog.notice("Private conversations missing from the index: recovered \(found.count, privacy: .public), unreadable \(unreadable, privacy: .public)")
        }
        return found
    }

    // MARK: - iCloud conflict copies

    /// Folds iCloud's conflict copies back into their conversations.
    ///
    /// Messages only a copy had are added (by message id, in time order),
    /// the result is written over the primary file, and the copy is moved to
    /// `archive` — kept, not deleted, and out of the way of the next load.
    /// Returns the conversations that changed.
    static func mergeConflictCopies(
        in directory: URL,
        into conversations: [Conversation],
        archive: URL,
        decrypt: Decrypt,
        encrypt: Encrypt
    ) -> [Conversation] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }

        var copies: [UUID: [(name: String, isPrivate: Bool)]] = [:]
        for name in names {
            if let id = conflictID(name, ext: "json") {
                copies[id, default: []].append((name, false))
            } else if let id = conflictID(name, ext: "encrypted") {
                copies[id, default: []].append((name, true))
            }
        }
        guard !copies.isEmpty else { return [] }

        var changed: [Conversation] = []
        for conversation in conversations {
            guard let found = copies[conversation.id] else { continue }
            var merged = conversation
            var consumed: [String] = []
            for copy in found where copy.isPrivate == conversation.isPrivate {
                let url = directory.appendingPathComponent(copy.name)
                guard let data = try? Data(contentsOf: url),
                      let plain = copy.isPrivate ? (try? decrypt(data)) : data,
                      let other = try? decoder().decode(Conversation.self, from: plain) else {
                    continue
                }
                merged = union(merged, with: other)
                consumed.append(copy.name)
            }
            guard !consumed.isEmpty else { continue }

            let added = merged.messages.count - conversation.messages.count
            if added > 0 {
                let primary = directory.appendingPathComponent(
                    "\(conversation.id.uuidString).\(conversation.isPrivate ? "encrypted" : "json")")
                guard let json = try? encoder().encode(merged),
                      let bytes = conversation.isPrivate ? (try? encrypt(json)) : json,
                      (try? bytes.write(to: primary, options: .atomic)) != nil else {
                    // Could not write the merge; leave the copies for next time.
                    continue
                }
                changed.append(merged)
            }
            try? fm.createDirectory(at: archive, withIntermediateDirectories: true)
            for name in consumed {
                let destination = archive.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(name)")
                try? fm.moveItem(at: directory.appendingPathComponent(name), to: destination)
            }
            repairLog.notice("Merged \(consumed.count, privacy: .public) conflict copy/copies into \(conversation.id.uuidString.prefix(8), privacy: .public): +\(max(added, 0), privacy: .public) messages")
        }
        return changed
    }

    /// `primary` with every message only `other` has, in time order.
    ///
    /// A plain union by message id rather than `ConversationMerge`, which
    /// reports "nothing new" when the result equals its local side — exactly
    /// the case of a conflict copy that holds everything and more.
    static func union(_ primary: Conversation, with other: Conversation) -> Conversation {
        let known = Set(primary.messages.map(\.id))
        let extra = other.messages.filter { !known.contains($0.id) }
        guard !extra.isEmpty else { return primary }
        var result = primary
        result.messages.append(contentsOf: extra)
        result.messages.sort { $0.timestamp < $1.timestamp }
        result.lastModified = max(primary.lastModified, other.lastModified)
        return result
    }

    // MARK: - Writing the index without losing entries

    /// The index to write: this device's entries, plus every entry already on
    /// disk that this device does not hold, still has its file, and was not
    /// deleted here.
    ///
    /// A device only knows what it loaded. Writing just that is what erased
    /// other devices' private conversations from everyone's list.
    static func preservingIndex(
        _ entries: [ChatModel.ConversationIndexEntry],
        existing: [ChatModel.ConversationIndexEntry],
        directory: URL,
        held: Set<UUID>,
        deleted: Set<UUID>
    ) -> [ChatModel.ConversationIndexEntry] {
        let written = Set(entries.map(\.id))
        // This device's entries win for the conversations it holds, except for
        // a pin/archive choice the index already records as newer: another
        // device made it, and this one has not seen it yet. Writing its own
        // older answer over it would carry that to every device.
        let recorded = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = entries.map { entry -> ChatModel.ConversationIndexEntry in
            guard let theirs = recorded[entry.id]?.organization,
                  (entry.organizationModified ?? .distantPast) < theirs.modified else { return entry }
            var entry = entry
            entry.isPinned = theirs.isPinned
            entry.isArchived = theirs.isArchived
            entry.organizationModified = theirs.modified
            return entry
        }
        let kept = existing.filter { entry in
            guard !written.contains(entry.id), !held.contains(entry.id), !deleted.contains(entry.id) else {
                return false
            }
            let file = directory.appendingPathComponent(
                "\(entry.id.uuidString).\(entry.isPrivate ? "encrypted" : "json")")
            return existsHereOrInCloud(file)
                || ConversationCloudListing.shared.names?.contains(file.lastPathComponent) == true
        }
        if !kept.isEmpty {
            repairLog.notice("Index write kept \(kept.count, privacy: .public) entries this device does not hold")
        }
        return (entries + kept).map(\.redacted)
    }

    // MARK: - Files iCloud has not downloaded yet

    /// iCloud Drive's stand-in for a file it has not downloaded:
    /// ".<name>.icloud" beside where the file will be.
    static func placeholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    static func existsHereOrInCloud(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: url.path) || fm.fileExists(atPath: placeholder(for: url).path)
    }

    /// True when the file exists, but only in iCloud so far.
    static func isOnlyInCloud(_ url: URL) -> Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: url.path) && fm.fileExists(atPath: placeholder(for: url).path)
    }

    /// Whether this device may write the index now.
    ///
    /// Not while the real one is still in the cloud: whatever this device
    /// wrote would be written in ignorance of it, and iCloud would then carry
    /// that over the real index to every device.
    ///
    /// Nor while there is no index here and iCloud has not said whether there
    /// is one: a phone whose folder had not been delivered yet looked like a
    /// fresh install, and wrote an empty index into the shared folder.
    static func mayWriteIndex(at url: URL, isEmpty: Bool = false) -> Bool {
        let inICloud = iCloudManager.shared.isInICloud(url)
        let isNew = !FileManager.default.fileExists(atPath: url.path)
        let allowed = mayCreate(url, inICloud: inICloud, listing: ConversationCloudListing.shared.names)
            && !(inICloud && isNew && isEmpty)
        if !allowed {
            repairLog.notice("Index write skipped: index.json is still in iCloud, or iCloud has not said")
        }
        return allowed
    }

    /// Whether the per-file store exists here, downloaded or not.
    ///
    /// The load used to decide between "per-file", "migrate the old single
    /// file" and "fresh install" on whether index.json was on disk. An index
    /// not yet downloaded sent a device down the other two paths, both of
    /// which write an index — from the legacy file's handful of conversations,
    /// or empty — over the real one.
    static func hasPerFileStore(_ directory: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return false
        }
        return names.contains { name in
            name == "index.json"
                || (name.hasPrefix(".") && name.hasSuffix(".icloud"))
                || primaryID(name, ext: "json") != nil
                || primaryID(name, ext: "encrypted") != nil
        }
    }

    /// Asks iCloud for everything in the directory it has not delivered.
    static func requestDownloads(in directory: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        var requested = 0
        for name in names where name.hasPrefix(".") && name.hasSuffix(".icloud") {
            let real = String(name.dropFirst().dropLast(".icloud".count))
            try? fm.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
            requested += 1
        }
        if requested > 0 {
            repairLog.notice("Requested \(requested, privacy: .public) conversation files from iCloud")
        }
    }

    /// Waits for a file iCloud is still delivering. True once it is here.
    static func waitForDownload(_ url: URL, timeout: TimeInterval = 15) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        guard fm.fileExists(atPath: placeholder(for: url).path) else { return false }
        try? fm.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if fm.fileExists(atPath: url.path) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        repairLog.warning("\(url.lastPathComponent, privacy: .public) did not arrive from iCloud within \(Int(timeout), privacy: .public)s")
        return fm.fileExists(atPath: url.path)
    }

    /// Waits for a whole SET of files iCloud is still delivering, in one
    /// shared window.
    ///
    /// Not `waitForDownload` in a loop. That spends the budget on whoever is
    /// first in line and reaches the stragglers with nothing left: the
    /// conversation index carries regular conversations first and appends
    /// private ones at the end, so a phone walking it per entry burned the
    /// whole budget on the regular files and handed every private entry a
    /// zero-second wait. iCloud delivers in parallel, so the honest shape is
    /// one deadline that every file races against together — it privileges
    /// nobody and it starves nobody.
    ///
    /// Returns the files that still had not arrived when the window closed.
    @discardableResult
    static func waitForDownloads(_ urls: [URL], timeout: TimeInterval = 30) -> [URL] {
        let fm = FileManager.default
        // Only files iCloud actually holds. One with neither a copy here nor a
        // placeholder is not coming, and waiting out the window on it would
        // cost every launch the full timeout for nothing.
        var missing = urls.filter { isOnlyInCloud($0) }
        guard !missing.isEmpty else { return [] }
        repairLog.notice("Waiting on \(missing.count, privacy: .public) conversation files from iCloud")

        let deadline = Date().addingTimeInterval(timeout)
        var tick = 0
        while Date() < deadline {
            // Re-ask every couple of seconds. A request iCloud dropped — or
            // never got, because the placeholder appeared after
            // requestDownloads ran — otherwise never comes back.
            if tick % 8 == 0 {
                for url in missing { try? fm.startDownloadingUbiquitousItem(at: url) }
            }
            tick += 1
            Thread.sleep(forTimeInterval: 0.25)
            missing.removeAll { fm.fileExists(atPath: $0.path) }
            if missing.isEmpty { return [] }
        }
        repairLog.warning("\(missing.count, privacy: .public) conversation files did not arrive from iCloud within \(Int(timeout), privacy: .public)s")
        return missing
    }

    static func readIndex(at url: URL) -> [ChatModel.ConversationIndexEntry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? decoder().decode([ChatModel.ConversationIndexEntry].self, from: data)
        else { return [] }
        return entries
    }
}

// MARK: - Lost keys

extension ConversationStoreRepair {

    /// Private files in `directory` that no key Ari currently holds opens.
    static func unopenedPrivateFiles(in directory: URL, decrypt: Decrypt) -> [Data] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names.compactMap { name -> Data? in
            guard primaryID(name, ext: "encrypted") != nil,
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  (try? decrypt(data)) == nil else { return nil }
            return data
        }
    }

    /// Every 32-byte key a stored value could hold: the raw bytes (how the
    /// first versions kept it), base64 text (the passphrase item), or a
    /// passphrase history.
    static func keys(in value: Data) -> [SymmetricKey] {
        var raw: [Data] = []
        if value.count == 32 { raw.append(value) }
        if let text = String(data: value, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let decoded = Data(base64Encoded: text), decoded.count == 32 {
            raw.append(decoded)
        }
        if let history = try? JSONDecoder().decode([PassphraseManager.PassphraseEntry].self, from: value) {
            raw += history.compactMap { Data(base64Encoded: $0.passphraseBase64) }.filter { $0.count == 32 }
        }
        return raw.map { SymmetricKey(data: $0) }
    }

    /// The candidates that open at least one of `sealed`, each tried against
    /// the smallest files first and dropped at its first success.
    static func keysOpening(_ sealed: [Data], among candidates: [SymmetricKey]) -> [SymmetricKey] {
        let boxes = sealed.sorted { $0.count < $1.count }
            .compactMap { try? AES.GCM.SealedBox(combined: $0) }
        var seen = Set<Data>()
        return candidates.filter { key in
            let bytes = key.withUnsafeBytes { Data($0) }
            guard seen.insert(bytes).inserted else { return false }
            return boxes.contains { (try? AES.GCM.open($0, using: key)) != nil }
        }
    }

    /// Everywhere a key could still be stored: every item under Ari's keychain
    /// services (any account, synced or not, and the Mac's login keychain),
    /// and the iCloud key-value store and defaults entries the versions before
    /// January used.
    static func storedKeyCandidates() -> [SymmetricKey] {
        var values = KeychainManager.shared.everyStoredValue(
            services: ["com.blainemiller.Ari", "com.ari.encryption"])
        let cloud = NSUbiquitousKeyValueStore.default
        cloud.synchronize()
        let defaults = UserDefaults.standard
        let texts = [cloud.string(forKey: "encryptionPassphrase"),
                     defaults.string(forKey: "encryptionPassphrase_local")]
        values += texts.compactMap { $0?.data(using: .utf8) }
        values += [cloud.data(forKey: "passphraseHistory"),
                   defaults.data(forKey: "passphraseHistory_local")].compactMap { $0 }
        return values.flatMap(keys(in:))
    }

    /// Finds keys for private files nothing currently opens, and keeps them.
    ///
    /// The files written before 2026-08-21 lost their key when it moved to
    /// the iCloud Keychain (see `KeychainManager.readAllData`). If a copy of
    /// that key survives anywhere this app can read, adding it to the history
    /// is enough: `decryptWithHistory` opens those files from then on.
    /// Returns how many keys were added.
    @discardableResult
    static func recoverKeys(for directory: URL, decrypt: Decrypt,
                            defaults: UserDefaults = .standard, now: Date = Date()) -> Int {
        // Opening every private file costs a full pass over them, so this runs
        // at most once a day; `-AriRecoverKeys` forces it.
        let stamp = "ConversationStoreRepair.lastKeyRecovery"
        let forced = ProcessInfo.processInfo.arguments.contains("-AriRecoverKeys")
        if !forced, let last = defaults.object(forKey: stamp) as? Date,
           now.timeIntervalSince(last) < 24 * 60 * 60 {
            return 0
        }
        defaults.set(now, forKey: stamp)
        let unopened = unopenedPrivateFiles(in: directory, decrypt: decrypt)
        guard !unopened.isEmpty else { return 0 }
        let recovered = keysOpening(unopened, among: storedKeyCandidates())
        if !recovered.isEmpty {
            PassphraseManager.shared.adoptRecoveredKeys(recovered)
        }
        let stillUnopened = recovered.isEmpty
            ? unopened.count
            : unopenedPrivateFiles(in: directory, decrypt: decrypt).count
        repairLog.notice("Key recovery: \(unopened.count, privacy: .public) private files unreadable, \(recovered.count, privacy: .public) keys found, \(stillUnopened, privacy: .public) still unreadable")
        DispatchDiagnosticLog.log("key recovery: \(unopened.count) unreadable private files, \(recovered.count) keys recovered, \(stillUnopened) still unreadable")
        return recovered.count
    }
}
