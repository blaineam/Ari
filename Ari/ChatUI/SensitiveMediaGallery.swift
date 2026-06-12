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
                return SensitiveGuardedMediaItem(base: item,
                                                 shieldKey: "unshieldable-\(item.id.uuidString)",
                                                 center: center,
                                                 dataProvider: { nil })
            }
            return SensitiveGuardedMediaItem(base: item,
                                             shieldKey: shieldable.sensitiveShieldKey,
                                             center: center,
                                             dataProvider: { await shieldable.sensitivePlaintextData() })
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

    var id: UUID { base.id }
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
            SensitiveShieldPresentation.decide(
                verdict: verdict,
                guardActive: center.isGuardActive,
                revealed: center.isRevealed(shieldKey),
                canReveal: center.canRevealSensitiveContent
            )
        }
    }

    private func isShielded() async -> Bool {
        await shieldPresentation().isShielded
    }

    // MARK: Pixel routes (guarded)

    func loadImage() async -> PlatformImage? {
        let presentation = await shieldPresentation()
        guard presentation.isShielded else { return await base.loadImage() }
        return SensitiveInterstitialRenderer.image(for: presentation,
                                                   obscuring: await dataProvider(),
                                                   maxPixelSize: 1_024)
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        let presentation = await shieldPresentation()
        guard presentation.isShielded else { return await base.loadThumbnail(targetSize: targetSize) }
        return SensitiveInterstitialRenderer.image(for: presentation,
                                                   obscuring: await dataProvider(),
                                                   maxPixelSize: max(64, targetSize))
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

// MARK: - Interstitial renderer (blur placeholder pixels)

/// Renders the blurred "Sensitive Content" interstitial as an IMAGE, for
/// surfaces (MediaStream gallery) that can only display pixels obtained
/// from a MediaItem and cannot host the SwiftUI shield overlay.
///
/// The "blur" is an extreme decode: the original is read at ≤12 px and
/// scaled up smoothly, then covered with a dark scrim — visually a heavy
/// gaussian, structurally irreversible. When no bytes are available (or
/// analysis failed) a plain dark card is rendered instead.
enum SensitiveInterstitialRenderer {

    /// Pixel budget of the obscured base layer. 12 px across the long edge
    /// leaves nothing recognizable while still giving the interstitial the
    /// familiar blurred-color-wash look.
    static let obscuredDecodeMaxPixels = 12

    static func image(for presentation: SensitiveShieldPresentation,
                      obscuring data: Data?,
                      maxPixelSize: CGFloat) -> PlatformImage? {
        let isError = presentation == .errorWithReveal || presentation == .errorNoReveal
        let tiny = data.flatMap { tinyDecode($0) }

        // Aspect from the tiny decode when we have one, else 4:3.
        let aspect: CGFloat
        if let tiny, tiny.height > 0 {
            aspect = CGFloat(tiny.width) / CGFloat(tiny.height)
        } else {
            aspect = 4.0 / 3.0
        }
        let bounded = max(64, maxPixelSize)
        let size = aspect >= 1
            ? CGSize(width: bounded, height: max(64, (bounded / aspect).rounded()))
            : CGSize(width: max(64, (bounded * aspect).rounded()), height: bounded)

        guard let context = CGContext(data: nil,
                                      width: Int(size.width),
                                      height: Int(size.height),
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        let rect = CGRect(origin: .zero, size: size)

        // 1. Obscured base: the ≤12 px decode stretched smoothly, or a flat
        //    dark gray when no bytes were available.
        context.setFillColor(CGColor(gray: 0.18, alpha: 1))
        context.fill(rect)
        if let tiny {
            context.interpolationQuality = .high
            context.draw(tiny, in: rect)
        }

        // 2. Dark scrim so the label is always legible and the wash is
        //    further obscured.
        context.setFillColor(CGColor(gray: 0, alpha: 0.55))
        context.fill(rect)

        // 3. Symbol + label.
        let title = isError ? "Couldn't Check Image" : "Sensitive Content"
        let symbolName = isError ? "exclamationmark.triangle.fill" : "eye.slash.fill"
        let symbolSide = min(size.width, size.height) * 0.18
        if let symbol = symbolCGImage(named: symbolName, pointSize: symbolSide) {
            let symbolAspect = CGFloat(symbol.width) / CGFloat(max(1, symbol.height))
            let symbolRect = CGRect(x: (size.width - symbolSide * symbolAspect) / 2,
                                    y: size.height / 2 - symbolSide * 0.1,
                                    width: symbolSide * symbolAspect,
                                    height: symbolSide)
            context.saveGState()
            #if canImport(UIKit)
            // UIKit-rendered CGImages are top-down; flip within the symbol
            // rect so the glyph isn't mirrored in the CG (bottom-up) context.
            context.translateBy(x: 0, y: symbolRect.minY + symbolRect.maxY)
            context.scaleBy(x: 1, y: -1)
            #endif
            context.clip(to: symbolRect, mask: symbol)
            context.setFillColor(CGColor(gray: 1, alpha: 0.85))
            context.fill(symbolRect)
            context.restoreGState()
        }
        drawCenteredLabel(title,
                          fontSize: max(11, min(size.width, size.height) * 0.07),
                          centerY: size.height / 2 - symbolSide * 0.55,
                          in: context,
                          size: size)

        guard let cgImage = context.makeImage() else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cgImage, size: size)
        #endif
    }

    /// Decode the source at ≤12 px on the long edge (the irreversible
    /// "blur" base). Returns nil for undecodable bytes.
    private static func tinyDecode(_ data: Data) -> CGImage? {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: obscuredDecodeMaxPixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    }

    /// SF Symbol rendered to a CGImage mask (thread-safe: no lockFocus —
    /// the MediaStream NSImage.lockFocus lesson).
    private static func symbolCGImage(named name: String, pointSize: CGFloat) -> CGImage? {
        #if canImport(UIKit)
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        guard let symbol = UIImage(systemName: name, withConfiguration: config) else { return nil }
        if let cg = symbol.cgImage { return cg }
        // Symbol images are vector-backed and may have no CGImage — render
        // one (UIGraphicsImageRenderer is documented thread-safe).
        let rendered = UIGraphicsImageRenderer(size: symbol.size).image { _ in
            symbol.draw(at: .zero)
        }
        return rendered.cgImage
        #elseif canImport(AppKit)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold)) else { return nil }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #endif
    }

    private static func drawCenteredLabel(_ text: String,
                                          fontSize: CGFloat,
                                          centerY: CGFloat,
                                          in context: CGContext,
                                          size: CGSize) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(gray: 1, alpha: 0.85)
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes)
        )
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.saveGState()
        context.textPosition = CGPoint(x: (size.width - bounds.width) / 2,
                                       y: centerY - bounds.height / 2)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
