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
struct SensitiveGuardedMediaItem: MediaItem {
    let base: any MediaItem
    let shieldKey: String
    let center: SensitiveMediaGuard
    let dataProvider: @Sendable () async -> Data?
    /// Reveal-aware identity component captured at WRAP time (see `id`).
    /// Defaults to false so the shielded identity is the source-compatible one.
    var revealed: Bool = false

    /// GALLERY-UNBLUR FIX: the grid caches thumbnails in MediaStream's
    /// in-memory `ThumbnailCache` keyed by this `id` (a UUID). If `id` were
    /// simply `base.id`, the cached BLURRED bitmap would survive a reveal —
    /// the same UUID hits the cache and the gallery keeps showing the blur even
    /// after `reveal()`/`revealAll()`. So the identity is derived from
    /// `base.id` XOR'd with the captured reveal state: a shielded item and its
    /// revealed counterpart get DIFFERENT UUIDs. When `buildMediaItems` re-runs
    /// after a reveal (its container `.id` already flips on
    /// revealedKeys.count / revealedAllInSession), the wrapper is rebuilt with
    /// `revealed == true`, the UUID changes, the cache MISSES, and
    /// `loadThumbnail` re-runs — now returning the real pixels because the
    /// shield decision sees the key as revealed. Stable per (item, reveal-state)
    /// so scrolling within one state doesn't thrash.
    var id: UUID {
        guard revealed else { return base.id }
        var bytes = base.id.uuid
        bytes.0 ^= 0x5E // flip a stable bit so revealed identity != shielded
        return UUID(uuid: bytes)
    }
    var type: MediaType { base.type }
    var vrProjection: VRProjection? { base.vrProjection }

    /// nil while guarded: MediaStream's DiskThumbnailCache / download
    /// manager must neither serve previously cached real pixels nor
    /// persist interstitial placeholders under the real item's key.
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

    func loadImage() async -> PlatformImage? {
        let presentation = await shieldPresentation()
        guard presentation.isShielded else { return await base.loadImage() }
        // SMOOTH gaussian blur of the REAL image (shared MediaStream renderer)
        // — replaces Ari's old 12-pixel pixelate so it matches Enter Space.
        return await blurredInterstitial(for: presentation)
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        let presentation = await shieldPresentation()
        guard presentation.isShielded else { return await base.loadThumbnail(targetSize: targetSize) }
        return await blurredInterstitial(for: presentation)
    }

    /// Render the shared smooth-blur interstitial. CRITICAL: this blurs ONLY
    /// the PLAINTEXT bytes already obtained for analysis (the `dataProvider`),
    /// NEVER the wrapped item's own pixel routes (`base.loadImage` /
    /// `base.loadThumbnail`) — a shielded item must never trigger a real pixel
    /// route. Decodes those bytes at a bounded size and runs them through
    /// `SensitiveBlurRenderer` (CIGaussianBlur + badge); falls back to the
    /// neutral dark card when no decodable bytes exist (fail closed). This
    /// replaces Ari's old 12px pixelate while preserving the no-leak guarantee.
    private func blurredInterstitial(for presentation: SensitiveShieldPresentation) async -> PlatformImage? {
        let isError = presentation.isErrorState
        if let data = await dataProvider(),
           let decoded = platformImage(from: data),
           let cg = SensitiveBlurRenderer.boundedCGImage(from: decoded, maxPixelSize: 1_024),
           let img = platformImage(fromCG: cg) {
            return SensitiveBlurRenderer.blurredImage(from: img, isError: isError)
        }
        return SensitiveBlurRenderer.card(size: CGSize(width: 512, height: 512), isError: isError)
    }

    private func platformImage(from data: Data) -> PlatformImage? {
        #if canImport(UIKit)
        return UIImage(data: data)
        #elseif canImport(AppKit)
        return NSImage(data: data)
        #endif
    }

    private func platformImage(fromCG cg: CGImage) -> PlatformImage? {
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
        #endif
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
