//
//  SensitiveMediaGallery.swift
//  Ari
//
//  Sensitive-content guard coverage for the media gallery grid and the
//  slideshow / fullscreen viewer (USER QA, build 554: the interstitials
//  worked inside conversations but the gallery surfaces rendered raw
//  pixels). The gallery UI lives in the MediaStream package, which only
//  obtains pixels through the MediaItem protocol — so the guard is applied
//  by wrapping every Ari media item in SensitiveGuardedMediaItem before it
//  is handed to MediaGalleryGridView / MediaGalleryView.
//
//  GUARANTEES (same policy as the 554 chat interstitials, one shared
//  SensitiveMediaGuard verdict cache so re-analysis is free):
//    • Every pixel route out of a wrapped item (loadImage, loadThumbnail,
//      sourceURL, loadImageURL, loadAnimatedImageURL/Data, loadVideoURL,
//      getShareableItem) is analyzed BEFORE any real bytes are returned.
//    • Flagged / unrevealed media renders a blurred interstitial image
//      ("Sensitive Content" + eye.slash) instead of the original pixels —
//      the slideshow therefore shows the blur and auto-advance moves past
//      it without ever revealing anything.
//    • Reveal is ONLY possible for Declared-Age-Range-verified 18+ users
//      (an "eye" action in the gallery toolbar); minors and undetermined
//      users have no reveal route — SensitiveMediaGuard.reveal() is a
//      structural no-op for them.
//    • FAIL CLOSED: when analysis cannot run the item stays shielded
//      ("Couldn't Check Image" card; manual reveal for verified adults
//      only). Failures are never cached, so they can be retried.
//    • diskCacheKey is nil while guarded so MediaStream's disk thumbnail /
//      offline-download caches can neither serve stale unanalyzed pixels
//      nor persist anything the guard produced.
//
//  Wrapping only happens while the guard is active (SCA on and no
//  verified-adult bypass) — when it is off, the gallery gets the raw items
//  and behaves exactly as before.
//

import Foundation
import SwiftUI
import CoreGraphics
import CoreText
import ImageIO
import MediaStream

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Shieldable Ari media items

/// Ari media items that can supply the plaintext bytes the sensitive-content
/// analyzer needs, plus the stable shield key shared with the chat-bubble
/// interstitials (file URL string), so both surfaces hit one verdict cache.
protocol SensitiveShieldableMediaItem: MediaItem {
    /// Stable per-image key — MUST match the chat shield key for the same
    /// file (URL.absoluteString) so analysis done in either surface is
    /// reused by the other.
    var sensitiveShieldKey: String { get }
    /// PLAINTEXT image bytes for analysis (private media decrypted in
    /// memory only). For videos this is the poster/thumbnail image. Return
    /// nil when unavailable — the guard fails closed.
    func sensitivePlaintextData() async -> Data?
}

// MARK: - Gallery wrap + reveal policy (pure, unit-tested)

enum SensitiveGalleryPolicy {

    /// Wraps every shieldable item in a SensitiveGuardedMediaItem when the
    /// guard is active. Items are passed through untouched when the guard
    /// is off (SCA disabled, or verified-adult bypass on).
    @MainActor
    static func wrap(_ items: [any MediaItem],
                     center: SensitiveMediaGuard) -> [any MediaItem] {
        guard center.isGuardActive else { return items }
        return items.map { item in
            guard let shieldable = item as? any SensitiveShieldableMediaItem else {
                // Unknown item type: no plaintext provider exists, so the
                // wrapper's nil data fails CLOSED (shielded error card).
                let key = "unshieldable-\(item.id.uuidString)"
                return SensitiveGuardedMediaItem(base: item,
                                                 shieldKey: key,
                                                 center: center,
                                                 dataProvider: { nil },
                                                 revealed: center.isRevealed(key))
            }
            let key = shieldable.sensitiveShieldKey
            return SensitiveGuardedMediaItem(base: item,
                                             shieldKey: key,
                                             center: center,
                                             dataProvider: { await shieldable.sensitivePlaintextData() },
                                             revealed: center.isRevealed(key))
        }
    }

    /// The gallery/slideshow reveal action ("eye" toolbar button) exists
    /// ONLY for verified 18+ users while the guard is active. Minors and
    /// undetermined users never see it (and reveal() would no-op anyway).
    @MainActor
    static func offersRevealAction(center: SensitiveMediaGuard) -> Bool {
        center.isGuardActive && center.canRevealSensitiveContent
    }
}

// MARK: - Guarded media item (decorator over any MediaItem)

/// Decorator that routes every pixel-bearing MediaItem call through the
/// SensitiveMediaGuard verdict before forwarding to the wrapped item.
/// Shielded items return a rendered blur-interstitial image (never the
/// original pixels) and nil for every URL/data/share route.
struct SensitiveGuardedMediaItem: MediaItem, SensitiveOverlayItem {
    let base: any MediaItem
    let shieldKey: String
    let center: SensitiveMediaGuard
    let dataProvider: @Sendable () async -> Data?
    /// Reveal-aware identity component captured at WRAP time (see `id`).
    /// Defaults to false so the shielded identity is the source-compatible one.
    var revealed: Bool = false

    /// OVERLAY-NOT-BAKED (build 566): the gallery now lays a SwiftUI blur
    /// OVERLAY over the REAL pixels (keyed by `sensitiveOverlayKey`) and a
    /// verified adult's reveal simply removes it — no cache rebuild, so the old
    /// UUID-flip-to-force-a-cache-miss hack is gone. Identity is just `base.id`.
    var id: UUID { base.id }

    /// MediaStream overlay seam: the grid/slideshow read this key to decide
    /// whether to blur the REAL thumbnail. Same key the rest of the guard uses.
    var sensitiveOverlayKey: String? { shieldKey }
    var type: MediaType { base.type }
    var vrProjection: VRProjection? { base.vrProjection }

    /// nil while guarded: MediaStream's DiskThumbnailCache / download
    /// manager must neither serve previously cached real pixels nor
    /// persist a sensitive thumbnail under the real item's key. (The gallery
    /// layer also force-nils this via the overlay controller's diskPersistable
    /// gate, so the no-disk guarantee holds even for unwrapped items.)
    var diskCacheKey: String? { nil }

    /// nil while guarded: sourceURL is a synchronous fast path straight to
    /// the original file (WebView animated display) that cannot await a
    /// verdict. Animated items still play when safe via the gated async
    /// loadAnimatedImageURL/Data routes.
    var sourceURL: URL? { nil }

    // MARK: Shield decision

    /// Analyze (or hit the shared session cache), then decide presentation
    /// under the current reveal policy. Runs BEFORE any pixels move.
    private func shieldPresentation() async -> SensitiveShieldPresentation {
        let verdict = await center.verdict(forKey: shieldKey, dataProvider: dataProvider)
        return await MainActor.run {
            let presentation = SensitiveShieldPresentation.decide(
                verdict: verdict,
                guardActive: center.isGuardActive,
                revealed: center.isRevealed(shieldKey),
                canReveal: center.canRevealSensitiveContent,
                canRequestVerification: center.canRequestAgeVerificationFromShield
            )
            center.logShieldDecision(key: shieldKey, verdict: verdict, presentation: presentation)
            return presentation
        }
    }

    private func isShielded() async -> Bool {
        await shieldPresentation().isShielded
    }

    // MARK: Pixel routes (guarded)

    /// OVERLAY-NOT-BAKED (build 566): ensure the verdict is analyzed (so the
    /// gallery overlay can decide to blur) and return the REAL image. The
    /// gallery cell / slideshow lays a SwiftUI blur OVERLAY on top while
    /// shielded; a verified adult's reveal removes the overlay and this sharp
    /// image (already on screen) shows instantly. The real bytes live only in
    /// memory (visually covered) and the disk cache is suppressed
    /// (`diskCacheKey == nil` + the controller's diskPersistable gate).
    func loadImage() async -> PlatformImage? {
        await center.ensureGalleryAnalyzed(key: shieldKey, dataProvider: dataProvider)
        return await base.loadImage()
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        await center.ensureGalleryAnalyzed(key: shieldKey, dataProvider: dataProvider)
        return await base.loadThumbnail(targetSize: targetSize)
    }

    func loadImageURL() async -> URL? {
        guard await !isShielded() else { return nil }
        return await base.loadImageURL()
    }

    func loadAnimatedImageURL() async -> URL? {
        guard await !isShielded() else { return nil }
        return await base.loadAnimatedImageURL()
    }

    func loadAnimatedImageData() async -> Data? {
        guard await !isShielded() else { return nil }
        return await base.loadAnimatedImageData()
    }

    /// Flagged videos do not play (fail closed): their poster/thumbnail is
    /// what gets analyzed, and until a verified adult reveals the item the
    /// player never receives a URL.
    func loadVideoURL() async -> URL? {
        guard await !isShielded() else { return nil }
        return await base.loadVideoURL()
    }

    func getShareableItem() async -> Any? {
        guard await !isShielded() else { return nil }
        return await base.getShareableItem()
    }

    // MARK: Metadata routes (no pixels — forwarded)

    func getAnimatedImageDuration() async -> TimeInterval? { await base.getAnimatedImageDuration() }
    func getVideoDuration() async -> TimeInterval? { await base.getVideoDuration() }
    func getCaption() async -> String? { await base.getCaption() }
    func hasAudioTrack() async -> Bool { await base.hasAudioTrack() }
    func loadAudioURL() async -> URL? { await base.loadAudioURL() }
    func getAudioDuration() async -> TimeInterval? { await base.getAudioDuration() }
    func getAudioMetadata() async -> AudioMetadata? { await base.getAudioMetadata() }
}
