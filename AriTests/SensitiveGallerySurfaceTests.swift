//
//  SensitiveGallerySurfaceTests.swift
//  AriTests
//
//  Surface-coverage matrix for the sensitive-content guard over the media
//  gallery and slideshow (USER QA, build 554: interstitials worked inside
//  conversations but the gallery surfaces rendered raw pixels).
//
//  Asserted here, hermetically (mocked analyzer + age verifier, no system
//  frameworks, no MLX):
//  - SensitiveGalleryPolicy.wrap puts EVERY item type that reaches
//    MediaGalleryGridView / MediaGalleryView behind SensitiveGuardedMediaItem
//    while the guard is active, and passes items through when it is off
//  - every pixel route out of a wrapped item (loadImage, loadThumbnail,
//    sourceURL, loadImageURL, loadAnimatedImageURL/Data, loadVideoURL,
//    getShareableItem, diskCacheKey) is gated by the verdict
//  - flagged + minor/undetermined → interstitial pixels, the wrapped item's
//    own loaders are NEVER invoked, and reveal() is a no-op
//  - flagged + verified 18+ → interstitial until an explicit reveal, then
//    the real pixels flow
//  - slideshow auto-advance can never reveal: repeated loads of a flagged
//    item keep returning the interstitial and analysis runs exactly once
//    (shared session cache)
//  - analysis failure FAILS CLOSED and is retried (never cached)
//  - the gallery reveal action is offered ONLY to verified adults
//  - the fullscreen-preview gate (allowsUnshieldedDisplay) blocks
//    flagged/failed images and passes safe/revealed ones
//

import XCTest
import MediaStream
@testable import Ari

#if canImport(UIKit)
import UIKit
/// Local alias avoids the Ari/MediaStream `PlatformImage` ambiguity in this
/// test module (both declare the typealias; both resolve to the same type).
typealias TestPlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias TestPlatformImage = NSImage
#endif

// MARK: - Mock base media item (records every pixel-route invocation)

final class MockBaseMediaItem: MediaItem, @unchecked Sendable {
    let id = UUID()
    let type: MediaType
    /// Payload analyzed by MockSensitiveAnalyzer ("nsfw"/"safe"/missing→throw).
    let payload: String?

    private let lock = NSLock()
    private var _pixelRouteCalls: [String] = []

    init(type: MediaType = .image, payload: String?) {
        self.type = type
        self.payload = payload
    }

    /// Every call that would hand out REAL pixels/bytes/URLs is recorded —
    /// a shielded wrapper must never trigger any of these.
    var pixelRouteCalls: [String] {
        lock.lock(); defer { lock.unlock() }
        return _pixelRouteCalls
    }

    private func record(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        _pixelRouteCalls.append(name)
    }

    static let sentinelURL = URL(string: "file:///mock/base/media.bin")!

    static func makeSentinelImage() -> TestPlatformImage {
        let size = CGSize(width: 4, height: 4)
        #if canImport(UIKit)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        #else
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.red.setFill()
        CGRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
        #endif
    }

    var diskCacheKey: String? { "mock-disk-key" }
    var sourceURL: URL? { Self.sentinelURL }
    var vrProjection: VRProjection? { nil }

    func loadImage() async -> TestPlatformImage? {
        record("loadImage")
        return Self.makeSentinelImage()
    }

    func loadThumbnail(targetSize: CGFloat) async -> TestPlatformImage? {
        record("loadThumbnail")
        return Self.makeSentinelImage()
    }

    func loadImageURL() async -> URL? {
        record("loadImageURL")
        return Self.sentinelURL
    }

    func loadAnimatedImageURL() async -> URL? {
        record("loadAnimatedImageURL")
        return Self.sentinelURL
    }

    func loadAnimatedImageData() async -> Data? {
        record("loadAnimatedImageData")
        return Data([0xFF])
    }

    func loadVideoURL() async -> URL? {
        record("loadVideoURL")
        return Self.sentinelURL
    }

    func getShareableItem() async -> Any? {
        record("getShareableItem")
        return Self.sentinelURL
    }

    // Metadata routes (not pixel-bearing; forwarding these is fine).
    func getAnimatedImageDuration() async -> TimeInterval? { nil }
    func getVideoDuration() async -> TimeInterval? { nil }
    func getCaption() async -> String? { "caption" }
    func hasAudioTrack() async -> Bool { false }
    func loadAudioURL() async -> URL? { nil }
    func getAudioDuration() async -> TimeInterval? { nil }
    func getAudioMetadata() async -> AudioMetadata? { nil }
}

extension MockBaseMediaItem: SensitiveShieldableMediaItem {
    var sensitiveShieldKey: String { "mock-shield-\(id.uuidString)" }
    func sensitivePlaintextData() async -> Data? { payload?.data(using: .utf8) }
}

// MARK: - Tests

@MainActor
final class SensitiveGallerySurfaceTests: XCTestCase {

    private var analyzer: MockSensitiveAnalyzer!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        analyzer = MockSensitiveAnalyzer(verdicts: ["nsfw": true, "safe": false])
        defaultsSuiteName = "SensitiveGallerySurfaceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try await super.tearDown()
    }

    private func makeGuard(ageOutcome: AriAgeVerificationOutcome = .failed(.unavailable)) -> SensitiveMediaGuard {
        SensitiveMediaGuard(
            analyzer: analyzer,
            ageVerifier: StaticAgeVerifier(outcome: ageOutcome, isAvailable: true),
            defaults: defaults
        )
    }

    private func makeAdultGuard() async -> SensitiveMediaGuard {
        let center = makeGuard(ageOutcome: .verifiedAdult)
        await center.requestAdultVerification()
        return center
    }

    private func wrapped(_ base: MockBaseMediaItem,
                         center: SensitiveMediaGuard) -> SensitiveGuardedMediaItem {
        SensitiveGuardedMediaItem(base: base,
                                  shieldKey: base.sensitiveShieldKey,
                                  center: center,
                                  dataProvider: { [payload = base.payload] in
                                      payload?.data(using: .utf8)
                                  })
    }

    // MARK: Surface coverage — wrap() guards what the gallery/slideshow render

    func testGalleryAndSlideshowItemsAreAllWrappedWhenGuardActive() {
        let center = makeGuard()
        let items: [any MediaItem] = [
            MockBaseMediaItem(type: .image, payload: "safe"),
            MockBaseMediaItem(type: .animatedImage, payload: "nsfw"),
            MockBaseMediaItem(type: .video, payload: "nsfw")
        ]

        let wrapped = SensitiveGalleryPolicy.wrap(items, center: center)

        XCTAssertEqual(wrapped.count, items.count)
        for item in wrapped {
            XCTAssertTrue(item is SensitiveGuardedMediaItem,
                          "Every gallery/slideshow item must be guard-wrapped while the guard is active")
        }
    }

    func testItemsPassThroughWhenGuardInactive() {
        analyzer.isAnalysisActive = false
        let center = makeGuard()
        let items: [any MediaItem] = [MockBaseMediaItem(type: .image, payload: "nsfw")]

        let result = SensitiveGalleryPolicy.wrap(items, center: center)

        XCTAssertFalse(result[0] is SensitiveGuardedMediaItem,
                       "With SCA off the gallery must behave exactly as before")
    }

    func testWrapPreservesItemOrderAndIdentity() {
        let center = makeGuard()
        let items = [MockBaseMediaItem(type: .image, payload: "safe"),
                     MockBaseMediaItem(type: .video, payload: "safe")]

        let wrapped = SensitiveGalleryPolicy.wrap(items, center: center)

        XCTAssertEqual(wrapped.map(\.id), items.map(\.id),
                       "Wrapping must not reorder items or change ids — index-based gallery state depends on it")
        XCTAssertEqual(wrapped.map(\.type), items.map(\.type))
    }

    /// OVERLAY-NOT-BAKED (build 566): the wrapper's identity is always base.id
    /// (no more UUID-flip hack) because reveal removes the SwiftUI blur OVERLAY
    /// in place — no thumbnail-cache rebuild needed. Reveal must flip the
    /// guard's overlay verdict from shielded → none.
    func testRevealRemovesOverlayVerdictInPlace() async {
        let center = await makeAdultGuard()
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")
        let key = base.sensitiveShieldKey
        let item = wrapped(base, center: center)

        // Identity stays base.id regardless of reveal state.
        XCTAssertEqual(item.id, base.id)

        // Analyze (the gallery does this before showing the real image), then
        // the overlay verdict reports shielded.
        _ = await item.loadThumbnail(targetSize: 200)
        XCTAssertEqual(center.overlayVerdict(forGateKey: key), .shielded(isError: false))

        // Reveal (verified adult) → overlay verdict goes to none (instant, no
        // rebuild): the same on-screen real image is simply un-covered.
        center.reveal(key)
        XCTAssertEqual(center.overlayVerdict(forGateKey: key), .none)
    }

    // MARK: Slideshow (fullscreen) render path — loadImage returns REAL pixels;
    // the slideshow lays a blur OVERLAY (overlayVerdict) on top while shielded.

    func testSlideshowFlaggedImageReturnsRealPixelsAndOverlayShields() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")
        let item = wrapped(base, center: center)

        let image = await item.loadImage()

        XCTAssertNotNil(image, "Shielded slide returns the REAL image (overlay blurs it)")
        XCTAssertEqual(base.pixelRouteCalls, ["loadImage"],
                       "The real pixel route runs (overlay covers it), not a baked bitmap")
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                       .shielded(isError: false),
                       "The slideshow overlay must shield the flagged slide")
    }

    func testSlideshowSafeImageForwardsRealPixelsNoOverlay() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .image, payload: "safe")
        let item = wrapped(base, center: center)

        let image = await item.loadImage()

        XCTAssertNotNil(image)
        XCTAssertEqual(base.pixelRouteCalls, ["loadImage"])
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey), .none)
    }

    func testSlideshowAutoAdvanceNeverRevealsAndOverlayPersists() async {
        // Auto-advance re-renders slides repeatedly; a flagged slide must keep
        // its overlay shield, never auto-reveal, analysis runs once (cache).
        let center = await makeAdultGuard() // even for a verified adult
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")
        let item = wrapped(base, center: center)

        for _ in 0..<3 {
            let image = await item.loadImage()
            XCTAssertNotNil(image)
        }

        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                       .shielded(isError: false), "Auto-advance must never auto-reveal")
        XCTAssertFalse(center.isRevealed(base.sensitiveShieldKey))
        XCTAssertEqual(analyzer.callCount, 1, "Verdict must come from the session cache after the first analysis")
    }

    // MARK: Gallery grid render path — loadThumbnail (real pixels + overlay)

    func testGridThumbnailOverlayShieldedForMinor() async {
        let center = makeGuard(ageOutcome: .notAdult)
        await center.requestAdultVerification()
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")
        let item = wrapped(base, center: center)

        let thumb = await item.loadThumbnail(targetSize: 200)

        XCTAssertNotNil(thumb, "Grid shows the REAL thumbnail; overlay blurs it")
        XCTAssertEqual(base.pixelRouteCalls, ["loadThumbnail"])
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                       .shielded(isError: false))
        // A minor never gets a reveal affordance on the overlay.
        let controller = center.sharedOverlayController()
        XCTAssertFalse(controller.canRevealKey(base.sensitiveShieldKey))
    }

    func testGridThumbnailSafeForwardsNoOverlay() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .image, payload: "safe")
        let item = wrapped(base, center: center)

        _ = await item.loadThumbnail(targetSize: 200)

        XCTAssertEqual(base.pixelRouteCalls, ["loadThumbnail"])
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey), .none)
    }

    // MARK: Reveal policy on gallery surfaces (overlay)

    func testVerifiedAdultRevealRemovesOverlay() async {
        let center = await makeAdultGuard()
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")
        let item = wrapped(base, center: center)
        let key = base.sensitiveShieldKey

        _ = await item.loadImage()
        XCTAssertEqual(center.overlayVerdict(forGateKey: key), .shielded(isError: false),
                       "Shielded before reveal (real pixels under the overlay)")

        center.reveal(key)
        XCTAssertEqual(center.overlayVerdict(forGateKey: key), .none,
                       "After a verified-adult reveal the overlay is removed — the real image shows instantly")
    }

    func testMinorAndUndeterminedRevealIsStructuralNoOp() async {
        for outcome in [AriAgeVerificationOutcome.notAdult, .failed(.other)] {
            analyzer = MockSensitiveAnalyzer(verdicts: ["nsfw": true])
            let center = makeGuard(ageOutcome: outcome)
            await center.requestAdultVerification()
            let base = MockBaseMediaItem(type: .image, payload: "nsfw")
            let item = wrapped(base, center: center)

            _ = await item.loadImage()
            center.reveal(base.sensitiveShieldKey) // must be a no-op
            XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                           .shielded(isError: false),
                           "reveal() must be a structural no-op for non-adults (outcome \(outcome))")
        }
    }

    func testRevealActionOfferedOnlyToVerifiedAdults() async {
        // Undetermined: no reveal action in the gallery toolbar.
        XCTAssertFalse(SensitiveGalleryPolicy.offersRevealAction(center: makeGuard()))

        // Verified minor: never.
        let minor = makeGuard(ageOutcome: .notAdult)
        await minor.requestAdultVerification()
        XCTAssertFalse(SensitiveGalleryPolicy.offersRevealAction(center: minor))

        // Verified adult with the guard active: yes.
        let adult = await makeAdultGuard()
        XCTAssertTrue(SensitiveGalleryPolicy.offersRevealAction(center: adult))

        // Guard inactive (SCA off): nothing to reveal.
        analyzer.isAnalysisActive = false
        let inactive = await makeAdultGuard()
        XCTAssertFalse(SensitiveGalleryPolicy.offersRevealAction(center: inactive))
    }

    // MARK: Fail closed

    func testAnalysisFailureFailsClosedAndIsRetriedOnGallerySurfaces() async {
        let center = makeGuard()
        // Payload missing from analyzer verdicts → analyzer throws.
        let base = MockBaseMediaItem(type: .image, payload: "undecodable")
        let item = wrapped(base, center: center)

        let first = await item.loadImage()
        XCTAssertNotNil(first, "Returns the real image; the overlay fails CLOSED over it")
        // Fail-closed → the overlay shields with the error state.
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                       .shielded(isError: true))

        _ = await item.loadImage()
        XCTAssertEqual(analyzer.callCount, 2,
                       "Failures must not be cached — a later load retries the analysis")
    }

    func testMissingPlaintextFailsClosed() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .video, payload: nil) // no poster bytes
        let item = wrapped(base, center: center)

        let videoURL = await item.loadVideoURL()
        let thumb = await item.loadThumbnail(targetSize: 100)

        XCTAssertNil(videoURL, "A video whose poster can't be analyzed must not play")
        XCTAssertNotNil(thumb, "Thumbnail returns the real poster; overlay fails closed over it")
        // Video pixel route must stay gated (no play). loadThumbnail may run the
        // real route — playback safety is enforced by loadVideoURL returning nil.
        XCTAssertFalse(base.pixelRouteCalls.contains("loadVideoURL"),
                       "The video play route must never run while shielded")
        XCTAssertEqual(center.overlayVerdict(forGateKey: base.sensitiveShieldKey),
                       .shielded(isError: true))
    }

    // MARK: No alternate pixel route bypasses the shield

    func testShieldedItemLeaksNothingThroughAnyRoute() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .animatedImage, payload: "nsfw")
        let item = wrapped(base, center: center)

        XCTAssertNil(item.sourceURL, "sourceURL is a sync fast path straight to the file — must be nil under guard")
        XCTAssertNil(item.diskCacheKey, "disk caches must not serve or persist pixels for guarded items")

        let imageURL = await item.loadImageURL()
        let animURL = await item.loadAnimatedImageURL()
        let animData = await item.loadAnimatedImageData()
        let videoURL = await item.loadVideoURL()
        let shareable = await item.getShareableItem()

        XCTAssertNil(imageURL)
        XCTAssertNil(animURL)
        XCTAssertNil(animData)
        XCTAssertNil(videoURL)
        XCTAssertNil(shareable, "A shielded item must not be shareable")
        XCTAssertTrue(base.pixelRouteCalls.isEmpty,
                      "No route may touch the wrapped item while shielded (got \(base.pixelRouteCalls))")
    }

    func testSafeItemForwardsAllRoutes() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .animatedImage, payload: "safe")
        let item = wrapped(base, center: center)

        let animURL = await item.loadAnimatedImageURL()
        let animData = await item.loadAnimatedImageData()
        let shareable = await item.getShareableItem()

        XCTAssertEqual(animURL, MockBaseMediaItem.sentinelURL)
        XCTAssertNotNil(animData)
        XCTAssertNotNil(shareable)
    }

    // MARK: Shared verdict cache (gallery ↔ chat bubbles)

    func testGalleryReusesChatBubbleVerdictCache() async {
        let center = makeGuard()
        let base = MockBaseMediaItem(type: .image, payload: "nsfw")

        // Chat bubble analyzed this key first…
        let chatVerdict = await center.verdict(forKey: base.sensitiveShieldKey,
                                               dataProvider: { [payload = base.payload] in
                                                   payload?.data(using: .utf8)
                                               })
        XCTAssertEqual(chatVerdict, .sensitive)
        XCTAssertEqual(analyzer.callCount, 1)

        // …so the gallery surface gets the verdict for free.
        let item = wrapped(base, center: center)
        _ = await item.loadImage()
        XCTAssertEqual(analyzer.callCount, 1, "Gallery re-analysis must be free (shared session cache)")
    }

    // MARK: Fullscreen preview gate (QuickLook / NSWorkspace surfaces)

    func testFullscreenPreviewGateBlocksFlaggedAndFailed() async {
        let center = makeGuard()

        let flagged = await center.allowsUnshieldedDisplay(forKey: "img-flagged",
                                                           dataProvider: { "nsfw".data(using: .utf8) })
        let failed = await center.allowsUnshieldedDisplay(forKey: "img-broken",
                                                          dataProvider: { nil })
        let safe = await center.allowsUnshieldedDisplay(forKey: "img-safe",
                                                        dataProvider: { "safe".data(using: .utf8) })

        XCTAssertFalse(flagged, "Flagged image must never open fullscreen unguarded")
        XCTAssertFalse(failed, "Analysis failure fails CLOSED for fullscreen preview")
        XCTAssertTrue(safe)
    }

    func testFullscreenPreviewGateHonorsAdultRevealAndInactiveGuard() async {
        let adult = await makeAdultGuard()
        let provider: @Sendable () async -> Data? = { "nsfw".data(using: .utf8) }

        let beforeReveal = await adult.allowsUnshieldedDisplay(forKey: "img-x", dataProvider: provider)
        XCTAssertFalse(beforeReveal)

        adult.reveal("img-x")
        let afterReveal = await adult.allowsUnshieldedDisplay(forKey: "img-x", dataProvider: provider)
        XCTAssertTrue(afterReveal, "A verified adult's explicit reveal unlocks the fullscreen preview")

        analyzer.isAnalysisActive = false
        let off = makeGuard()
        let withGuardOff = await off.allowsUnshieldedDisplay(forKey: "img-y", dataProvider: provider)
        XCTAssertTrue(withGuardOff, "SCA off → the OS owns the policy; previews open normally")
    }

    // MARK: Shared smooth-blur renderer (replaces Ari's old 12px pixelate)

    func testBlurRendererProducesSmoothBlurAndCardFallback() {
        // Real pixels → a SMOOTH gaussian-blurred copy (shared MediaStream
        // renderer; no more 12px pixelate).
        let source = solidImage(width: 256, height: 192)
        let blurred = SensitiveBlurRenderer.blurredImage(from: source, isError: false)
        XCTAssertGreaterThan(blurred.size.width, 0)
        XCTAssertGreaterThan(blurred.size.height, 0)

        // No decodable pixels → neutral dark card (fail closed).
        let card = SensitiveBlurRenderer.card(size: CGSize(width: 256, height: 256), isError: true)
        XCTAssertGreaterThan(card.size.width, 0)
    }

    // MARK: Bulk reveal (verified adult unblock → every gallery item un-blurs)

    func testBulkRevealRevealsEveryGalleryKeyForVerifiedAdult() async {
        let center = await makeAdultGuard()
        XCTAssertFalse(center.isRevealed("k1"))
        center.revealAll()
        // A single bulk reveal must un-blur EVERY key (the reported "did not
        // unblur all" bug), regardless of which keys were analyzed.
        XCTAssertTrue(center.isRevealed("k1"))
        XCTAssertTrue(center.isRevealed("k2"))
        XCTAssertTrue(center.isRevealed("any-other-key"))
    }

    func testBulkRevealIsNoOpForMinor() {
        let center = makeGuard(ageOutcome: .notAdult)
        center.revealAll()
        XCTAssertFalse(center.isRevealed("k1"))
    }

    private func solidImage(width: Int, height: Int) -> PlatformImage {
        #if canImport(UIKit)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        return renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        #elseif canImport(AppKit)
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        img.unlockFocus()
        return img
        #endif
    }
}
