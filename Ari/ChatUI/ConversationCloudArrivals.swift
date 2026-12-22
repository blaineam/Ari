//
//  ConversationCloudArrivals.swift
//  Ari
//
//  Conversations that reach this device after the launch read.
//
//  The conversation folder used to be read exactly once per launch, by a plain
//  directory listing, and `index.json` was the gate: when it had not arrived
//  within its few seconds the load saw an empty index, waited for nothing, and
//  finished with no conversations at all. The Mac rewrites that file on nearly
//  every save, so on an iPhone it is the one file most likely to be still on
//  its way. Files that landed a moment later were never looked at again, and
//  the list stayed empty until some later launch happened to win the race.
//  7.1.3 and 7.1.7 made the one read wait longer; neither made it look twice.
//
//  Three pieces fix that:
//  - `ConversationCloudListing` remembers what iCloud says the folder holds,
//    so a device never mistakes "not here yet" for "does not exist".
//  - `ConversationCloudWatcher` asks iCloud for the folder's contents (a plain
//    listing never does), requests what is missing and reports arrivals.
//  - `ConversationStoreRepair.arrivedConversations` reads the files that are
//    here and not in memory. It only reads: nothing in the shared folder is
//    written, moved or deleted by an arrival.
//

import Foundation
import os

private let arrivalLog = Logger(subsystem: "com.blaineam.Ari", category: "ConversationArrivals")

// MARK: - What iCloud says is there

/// The file names iCloud last reported for the conversations folder.
/// Nil until it has answered once.
final class ConversationCloudListing: @unchecked Sendable {
    static let shared = ConversationCloudListing()

    private let lock = NSLock()
    private var stored: Set<String>?

    var names: Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ names: Set<String>?) {
        lock.lock()
        defer { lock.unlock() }
        stored = names
    }
}

// MARK: - Reading what arrived

extension ConversationStoreRepair {

    struct Arrivals {
        /// Conversations that are on disk and were not held in memory.
        var found: [Conversation] = []
        /// Files iCloud holds that are not on this device yet.
        var stillInCloud = 0
        /// Files here that would not open, by name: a missing key, or a
        /// half-delivered file. Left in place and tried again when they change.
        var unreadable: Set<String> = []
    }

    /// Whether a file may be created at `url` without shadowing one that other
    /// devices already have. Overwriting a file that is here is not this
    /// function's business and is always allowed.
    static func mayCreate(_ url: URL, inICloud: Bool, listing: Set<String>?) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        if isOnlyInCloud(url) { return false }
        guard inICloud else { return true }
        guard let listing else { return false }
        return !listing.contains(url.lastPathComponent)
    }

    /// Whether the shared folder may hold conversations this device cannot see
    /// yet: iCloud has not answered, or answered with files.
    static func mayHoldUnseenStore(inICloud: Bool, listing: Set<String>?) -> Bool {
        guard inICloud else { return false }
        guard let listing else { return true }
        return listing.contains { name in
            name == "index.json"
                || primaryID(name, ext: "json") != nil
                || primaryID(name, ext: "encrypted") != nil
        }
    }

    /// The conversations in `directory` that are not in `held` or `deleted`.
    ///
    /// Goes by the files, not by the index, so a late, short or missing index
    /// hides nothing. Read-only.
    static func arrivedConversations(
        in directory: URL,
        held: Set<UUID>,
        deleted: Set<UUID>,
        skipping unreadable: Set<String> = [],
        listing: Set<String>? = nil,
        decrypt: Decrypt
    ) -> Arrivals {
        var result = Arrivals()
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var seen = held.union(deleted)

        // Private files first: if a conversation exists both ways, a
        // privacy change is mid-sync, and the private one is the safe reading.
        for ext in ["encrypted", "json"] {
            for name in onDisk {
                guard let id = primaryID(name, ext: ext), !seen.contains(id) else { continue }
                if unreadable.contains(name) {
                    result.unreadable.insert(name)
                    continue
                }
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                      let plain = ext == "encrypted" ? (try? decrypt(data)) : data,
                      var conversation = try? decoder.decode(Conversation.self, from: plain) else {
                    result.unreadable.insert(name)
                    continue
                }
                seen.insert(id)
                if ext == "encrypted" {
                    conversation.isPrivate = true
                } else if conversation.isPrivate {
                    continue
                }
                if !isPlaceholder(conversation) { result.found.append(conversation) }
            }
        }

        let here = Set(onDisk)
        let expected = Set(onDisk.compactMap(nameBehindPlaceholder)).union(listing ?? [])
        result.stillInCloud = expected.filter { name in
            guard !here.contains(name),
                  let id = primaryID(name, ext: "json") ?? primaryID(name, ext: "encrypted") else { return false }
            return !seen.contains(id)
        }.count
        return result
    }

    /// "<name>" for iCloud's ".<name>.icloud" stand-in, nil for anything else.
    static func nameBehindPlaceholder(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return nil }
        return String(name.dropFirst().dropLast(".icloud".count))
    }
}

// MARK: - Being told

/// Asks iCloud what the conversations folder holds, requests whatever is not
/// on this device, and says when the answer changes.
@MainActor
final class ConversationCloudWatcher {

    /// Called on the main thread after every answer from iCloud, once
    /// `ConversationCloudListing` has been updated.
    var onChange: (() -> Void)?

    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var pending: DispatchWorkItem?
    private var requested: [String: Date] = [:]
    private let requestQueue = DispatchQueue(label: "com.ari.conversation-downloads", qos: .utility)

    func start() {
        guard query == nil else { return }
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        // By name only, and by folder below: a path predicate has to match
        // iCloud's own spelling of the container path, which differs by
        // platform ("/private/var" against "/var").
        query.predicate = NSPredicate(format: "%K LIKE '*.json' OR %K LIKE '*.encrypted'",
                                      NSMetadataItemFSNameKey, NSMetadataItemFSNameKey)
        query.notificationBatchingInterval = 1
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: query, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.schedule() }
            })
        }
        self.query = query
        query.start()
    }

    /// A download of a hundred files is a hundred updates; read once per burst.
    private func schedule() {
        guard pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.pending = nil
                self.read()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func read() {
        guard let query else { return }
        query.disableUpdates()
        var names: Set<String> = []
        var missing: [URL] = []
        for index in 0..<query.resultCount {
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  Self.isInConversationsFolder(url) else { continue }
            let name = ConversationStoreRepair.nameBehindPlaceholder(url.lastPathComponent) ?? url.lastPathComponent
            names.insert(name)
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            if status != NSMetadataUbiquitousItemDownloadingStatusCurrent { missing.append(url) }
        }
        query.enableUpdates()

        ConversationCloudListing.shared.record(names)
        request(missing)
        onChange?()
    }

    /// Asks for files not here yet, each at most every 20 seconds: iCloud
    /// drops requests now and then, and asking on every update is a flood.
    private func request(_ urls: [URL]) {
        let now = Date()
        let due = urls.filter { now.timeIntervalSince(requested[$0.lastPathComponent] ?? .distantPast) > 20 }
        guard !due.isEmpty else { return }
        for url in due { requested[url.lastPathComponent] = now }
        arrivalLog.notice("Requesting \(due.count, privacy: .public) conversation files from iCloud")
        requestQueue.async {
            for url in due { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
        }
    }

    /// ".../Documents/conversations/<file>" and nothing deeper or elsewhere.
    nonisolated static func isInConversationsFolder(_ url: URL) -> Bool {
        let folder = url.deletingLastPathComponent()
        return folder.lastPathComponent == "conversations"
            && folder.deletingLastPathComponent().lastPathComponent == "Documents"
    }
}
