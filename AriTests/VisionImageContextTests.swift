//
//  VisionImageContextTests.swift
//  AriTests
//
//  Tests for the Vision-assisted image-input path used by the Apple
//  Intelligence backend.
//
//  These tests never run real Vision requests. Vision's behaviour on a given
//  image is not something a unit test should assert on anyway (it varies by OS
//  revision and hardware), so everything here exercises the deterministic parts:
//  rendering, budgeting, truncation and prompt composition, via the
//  `VisionImageContextBuilding` mock seam.
//
//  NOTE: AriTests must run on a physical iPhone — the simulator crashes during
//  MLX Metal initialization when the test host launches.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

// MARK: - Mock builder

/// Deterministic stand-in for `VisionImageContextBuilder`. Returns scripted
/// contexts in order, so multi-image composition can be tested exactly.
///
/// An actor rather than a lock-guarded class: `context(for:)` is async, and
/// taking an `NSLock` across an async boundary is unavailable in Swift 6
/// language mode. The actor gives the same serialization for free.
actor MockVisionImageContextBuilder: VisionImageContextBuilding {
    private let scripted: [VisionImageContext?]
    private var index = 0
    private(set) var callCount = 0

    init(scripted: [VisionImageContext?]) {
        self.scripted = scripted
    }

    init(returning context: VisionImageContext?) {
        self.scripted = [context]
    }

    func context(for imageData: Data) async -> VisionImageContext? {
        // Scoped `withLock` rather than lock()/unlock(): the latter are
        // unavailable from async contexts under the Swift 6 language mode,
        // because a suspension while holding the lock would deadlock. There is
        // no await inside the critical section, so the scoped form is exact.
        lock.withLock {
            callCount += 1
            guard index < scripted.count else { return scripted.last ?? nil }
            defer { index += 1 }
            return scripted[index]
        }
    }
}

// MARK: - Fixtures

private extension VisionImageContext {
    static var receipt: VisionImageContext {
        VisionImageContext(
            title: "WHOLE FOODS MARKET",
            transcript: "Bananas 3.49\nOat milk 4.99\nTOTAL 8.48",
            tables: ["Bananas | 3.49\nOat milk | 4.99"],
            lists: [],
            barcodes: ["012345678905"],
            labels: ["receipt", "document"]
        )
    }

    static var photo: VisionImageContext {
        VisionImageContext(labels: ["beach", "sunset", "ocean"])
    }
}

// MARK: - Rendering

final class VisionImageContextRenderingTests: XCTestCase {

    func testRenderedContextIncludesEverySection() {
        let rendered = VisionImageContext.receipt.renderedForPrompt(index: 1, total: 1)

        XCTAssertTrue(rendered.contains("WHOLE FOODS MARKET"), "title missing")
        XCTAssertTrue(rendered.contains("receipt, document"), "labels missing")
        XCTAssertTrue(rendered.contains("012345678905"), "barcode missing")
        XCTAssertTrue(rendered.contains("Bananas | 3.49"), "table missing")
        XCTAssertTrue(rendered.contains("TOTAL 8.48"), "transcript missing")
    }

    func testSingleImageUsesSingularHeading() {
        let rendered = VisionImageContext.photo.renderedForPrompt(index: 1, total: 1)
        XCTAssertTrue(rendered.hasPrefix("### Attached image"))
    }

    func testMultipleImagesAreNumbered() {
        let rendered = VisionImageContext.photo.renderedForPrompt(index: 2, total: 3)
        XCTAssertTrue(rendered.hasPrefix("### Image 2 of 3"))
    }

    /// A context that Vision produced but which carries no signal must still say
    /// so explicitly — an empty block invites the model to invent contents.
    func testEmptyContextRendersExplicitNothingFoundLine() {
        let rendered = VisionImageContext().renderedForPrompt(index: 1, total: 1)
        XCTAssertTrue(rendered.lowercased().contains("no text or recognizable subject matter"))
    }

    func testIsEmptyReflectsContent() {
        XCTAssertTrue(VisionImageContext().isEmpty)
        XCTAssertFalse(VisionImageContext.photo.isEmpty)
        XCTAssertFalse(VisionImageContext(transcript: "hi").isEmpty)
    }

    func testNormalizeCollapsesWhitespaceAndReturnsNilWhenBlank() {
        XCTAssertEqual(
            VisionImageContextBuilder.normalize("a  \t  b"),
            "a b"
        )
        XCTAssertEqual(
            VisionImageContextBuilder.normalize("line\n\n\n\n\nline"),
            "line\n\nline"
        )
        XCTAssertNil(VisionImageContextBuilder.normalize("   \n  "))
        XCTAssertNil(VisionImageContextBuilder.normalize(nil))
    }
}

// MARK: - Budgeting and truncation

final class VisionImagePromptBudgetTests: XCTestCase {

    func testTruncateLeavesShortTextUntouched() {
        XCTAssertEqual(VisionImagePromptAssembler.truncate("short", to: 100), "short")
    }

    func testTruncatePrefersLineBoundary() {
        let text = "line one\nline two\nline three"
        let result = VisionImagePromptAssembler.truncate(text, to: 20)
        XCTAssertTrue(result.hasSuffix("… (truncated)"))
        // Must not cut mid-row: everything before the marker is whole lines.
        let body = result.replacingOccurrences(of: "\n… (truncated)", with: "")
        XCTAssertTrue(text.hasPrefix(body))
        XCTAssertFalse(body.hasSuffix("lin"))
    }

    func testTruncateFallsBackToHardCutWithoutNewline() {
        let result = VisionImagePromptAssembler.truncate(String(repeating: "x", count: 50), to: 10)
        XCTAssertTrue(result.hasSuffix("… (truncated)"))
        XCTAssertTrue(result.hasPrefix("xxxxxxxxxx"))
    }

    /// The whole point of the budget: one text-dense image must not consume the
    /// entire context window.
    func testPreambleRespectsCharacterBudget() {
        let huge = VisionImageContext(transcript: String(repeating: "word ", count: 5_000))
        let preamble = VisionImagePromptAssembler.preamble(for: [huge], characterBudget: 500)
        let body = (preamble ?? "").replacingOccurrences(
            of: VisionImagePromptAssembler.disclosureNote, with: ""
        )
        XCTAssertLessThan(body.count, 800, "budget was not enforced")
    }

    func testBudgetIsSplitAcrossMultipleImages() {
        let a = VisionImageContext(transcript: String(repeating: "a", count: 3_000))
        let b = VisionImageContext(transcript: String(repeating: "b", count: 3_000))
        let preamble = VisionImagePromptAssembler.preamble(for: [a, b], characterBudget: 1_000)
        let body = (preamble ?? "").replacingOccurrences(
            of: VisionImagePromptAssembler.disclosureNote, with: ""
        )
        // Both images present, neither one having eaten the whole allowance.
        XCTAssertTrue(body.contains("Image 1 of 2"))
        XCTAssertTrue(body.contains("Image 2 of 2"))
        XCTAssertLessThan(body.count, 1_600)
    }

    func testPreambleIsNilWhenNothingUsable() {
        XCTAssertNil(VisionImagePromptAssembler.preamble(for: []))
        XCTAssertNil(VisionImagePromptAssembler.preamble(for: [VisionImageContext()]))
    }

    func testPreambleAlwaysCarriesTheDisclosure() {
        let preamble = VisionImagePromptAssembler.preamble(for: [.photo])
        XCTAssertNotNil(preamble)
        XCTAssertTrue(preamble!.contains(VisionImagePromptAssembler.disclosureNote))
    }
}

// MARK: - Prompt composition

final class VisionImagePromptCompositionTests: XCTestCase {

    private let image = Data([0xFF, 0xD8, 0xFF])

    func testComposeReturnsPromptUnchangedWithNoImages() async {
        let builder = MockVisionImageContextBuilder(returning: .receipt)
        let result = await VisionImagePromptAssembler.compose(
            prompt: "hello", images: [], builder: builder
        )
        XCTAssertEqual(result, "hello")
        let calls = await builder.callCount
        XCTAssertEqual(calls, 0, "Vision must not run when there are no attachments")
    }

    func testComposePrependsDescriptionAndPreservesUserPrompt() async {
        let builder = MockVisionImageContextBuilder(returning: .receipt)
        let result = await VisionImagePromptAssembler.compose(
            prompt: "What was the total?", images: [image], builder: builder
        )

        XCTAssertTrue(result.contains("TOTAL 8.48"), "Vision context missing from prompt")
        XCTAssertTrue(result.hasSuffix("What was the total?"), "user prompt must come last")
        XCTAssertTrue(result.contains(VisionImagePromptAssembler.disclosureNote))
    }

    func testComposeRunsVisionOncePerImage() async {
        let builder = MockVisionImageContextBuilder(scripted: [.receipt, .photo, .receipt])
        _ = await VisionImagePromptAssembler.compose(
            prompt: "compare", images: [image, image, image], builder: builder
        )
        let calls = await builder.callCount
        XCTAssertEqual(calls, 3)
    }

    /// The critical honesty case: Vision found nothing, so the model must be
    /// told an image exists and instructed not to guess — never a silent drop.
    func testComposeStillMentionsImageWhenVisionExtractsNothing() async {
        let builder = MockVisionImageContextBuilder(returning: VisionImageContext())
        let result = await VisionImagePromptAssembler.compose(
            prompt: "what is this?", images: [image], builder: builder
        )

        XCTAssertTrue(result.contains("what is this?"))
        XCTAssertTrue(result.lowercased().contains("attached an image"))
        XCTAssertTrue(result.lowercased().contains("rather than guessing"))
    }

    func testComposeHandlesBuilderReturningNil() async {
        let builder = MockVisionImageContextBuilder(returning: nil)
        let result = await VisionImagePromptAssembler.compose(
            prompt: "describe", images: [image], builder: builder
        )
        // Nil means Vision was unavailable entirely; still must not lose the image.
        XCTAssertTrue(result.contains("describe"))
        XCTAssertTrue(result.lowercased().contains("attached an image"))
    }

    func testComposePluralizesMultipleImages() async {
        let builder = MockVisionImageContextBuilder(scripted: [VisionImageContext(), VisionImageContext()])
        let result = await VisionImagePromptAssembler.compose(
            prompt: "compare these", images: [image, image], builder: builder
        )
        XCTAssertTrue(result.contains("2 images"))
    }
}

// MARK: - Capability declaration

final class ChatBackendImageSupportTests: XCTestCase {

    func testAcceptsImages() {
        XCTAssertFalse(ChatBackendImageSupport.unsupported.acceptsImages)
        XCTAssertTrue(ChatBackendImageSupport.native.acceptsImages)
        XCTAssertTrue(ChatBackendImageSupport.visionAssisted.acceptsImages)
    }

    /// Vision-assisted is the only mode that changes what the user should
    /// expect, so it is the only one that carries an explanation.
    func testOnlyVisionAssistedExplainsItself() {
        XCTAssertNil(ChatBackendImageSupport.unsupported.userExplanation)
        XCTAssertNil(ChatBackendImageSupport.native.userExplanation)

        let explanation = ChatBackendImageSupport.visionAssisted.userExplanation
        XCTAssertNotNil(explanation)
        XCTAssertTrue(explanation!.contains("Vision"))
        XCTAssertTrue(
            explanation!.lowercased().contains("leaves your device"),
            "the privacy guarantee is the reason to use this path — it must be stated"
        )
    }

    /// Backends must opt in to image input deliberately.
    func testBackendsDefaultToUnsupported() {
        XCTAssertEqual(MockChatBackend().imageSupport, .unsupported)
    }

    /// A backend that doesn't override the image overload still answers the
    /// text prompt rather than failing.
    func testDefaultImageOverloadFallsBackToTextPath() async throws {
        let backend = MockChatBackend(deltas: ["ok"])
        var assembled = ""
        for try await delta in backend.streamResponse(
            to: "hi", images: [Data([0x01])], history: [], instructions: nil
        ) {
            assembled += delta
        }
        XCTAssertEqual(assembled, "ok")
    }
}

// MARK: - Native (OS 27) attachment path

/// These cover the parts of the native path that are deterministic and safe to
/// assert on. Whether the *model* answers correctly is verified separately by
/// driving the real backend on macOS — see docs/APPLE_INTELLIGENCE_VISION.md,
/// which records the actual prompts and responses.
final class FoundationModelNativeImageTests: XCTestCase {

    /// Build a small in-memory JPEG so decode can be exercised for real.
    private func makeJPEG(width: Int = 32, height: Int = 32) -> Data {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(
            out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        )!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    #if canImport(FoundationModels, _version: 2.0)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    func testDecodeProducesImageFromJPEG() throws {
        let decoded = FoundationModelBackend.decode(makeJPEG(width: 40, height: 24))
        let attachable = try XCTUnwrap(decoded)
        XCTAssertEqual(attachable.image.width, 40)
        XCTAssertEqual(attachable.image.height, 24)
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    func testDecodeRejectsGarbage() {
        XCTAssertNil(FoundationModelBackend.decode(Data()))
        XCTAssertNil(FoundationModelBackend.decode(Data([0x00, 0x01, 0x02, 0x03])))
    }

    /// Attachments are capped by count, not truncated — image cost is bounded
    /// and linear, so a count cap is the correct control.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    func testAttachmentsAreCappedByCount() async {
        let backend = FoundationModelBackend()
        let many = (0..<20).map { _ in makeJPEG() }
        let attachable = await backend.attachableImages(many)
        XCTAssertEqual(attachable.count, FoundationModelBackend.maxNativeAttachments)
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    func testNoImagesYieldsNoAttachments() async {
        let backend = FoundationModelBackend()
        let attachable = await backend.attachableImages([])
        XCTAssertTrue(attachable.isEmpty)
    }
    #endif

    /// The capability must be one of the two on-device paths — never
    /// `.unsupported`, which would dead-end the attach affordance.
    func testBackendAlwaysAcceptsImagesSomehow() throws {
        guard let backend = ChatBackendSelector.foundationModelsBackend() else {
            throw XCTSkip("FoundationModels not available in this build")
        }
        XCTAssertTrue(backend.imageSupport.acceptsImages)
        XCTAssertNotEqual(backend.imageSupport, .unsupported)
    }

    /// Native support must not show a degradation warning; vision-assisted must.
    func testDisclosureFollowsActualPath() throws {
        guard let backend = ChatBackendSelector.foundationModelsBackend() else {
            throw XCTSkip("FoundationModels not available in this build")
        }
        switch backend.imageSupport {
        case .native:
            XCTAssertNil(backend.imageSupport.userExplanation,
                         "native vision should not warn the user about reduced capability")
        case .visionAssisted:
            XCTAssertNotNil(backend.imageSupport.userExplanation,
                            "reduced capability must be disclosed")
        case .unsupported:
            XCTFail("Apple Intelligence backend should always accept images")
        }
    }
}

// MARK: - History carries attachments

final class ChatBackendMessageImageTests: XCTestCase {

    func testMessagesDefaultToNoImages() {
        XCTAssertTrue(ChatBackendMessage(role: .user, content: "hi").images.isEmpty)
    }

    func testMessagesRetainAttachedImages() {
        let data = Data([0xAB])
        let message = ChatBackendMessage(role: .user, content: "look", images: [data])
        XCTAssertEqual(message.images, [data])
    }
}
