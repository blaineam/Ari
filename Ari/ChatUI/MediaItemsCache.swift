//
//  MediaItemsCache.swift
//  Ari
//
//  Caches the gallery's media items so the list is not rebuilt on every view
//  pass.
//
//  `buildMediaItems` is called from several places in ChatView's body and in
//  the gallery sheet modifier, so it ran three to five times for every single
//  ChatView evaluation — measured on device with per-second accounting — each
//  call allocating a fresh array. SwiftUI saw new identity every time and
//  reloaded the gallery, which is what made it flicker and lose the user's
//  place while a queue ran.
//
//  Deliberately NOT an ObservableObject: this must never be a source of view
//  invalidation. It is a plain cache read during body evaluation.
//
//  Keyed on a fingerprint of the messages the items derive from, so it rebuilds
//  when the conversation's media actually changes rather than when a view
//  happened to re-evaluate.
//

import Foundation
import MediaStream

final class MediaItemsCache {
    static let shared = MediaItemsCache()

    private var conversationID: UUID?
    private var fingerprint: String?
    private var cached: [any MediaItem] = []

    private init() {}

    @MainActor
    func items(for conversationID: UUID, fingerprint: String) -> [any MediaItem]? {
        guard self.conversationID == conversationID,
              self.fingerprint == fingerprint else { return nil }
        return cached
    }

    @MainActor
    func store(_ items: [any MediaItem], for conversationID: UUID, fingerprint: String) {
        self.conversationID = conversationID
        self.fingerprint = fingerprint
        self.cached = items
    }

    /// Drop the cache — used when something outside the message list changes
    /// what the gallery should show (a sensitive-content reveal, for example).
    @MainActor
    func invalidate() {
        conversationID = nil
        fingerprint = nil
        cached = []
    }
}
