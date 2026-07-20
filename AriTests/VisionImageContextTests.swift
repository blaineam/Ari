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
@testable import Ari

// MARK: - Mock builder

/// Deterministic stand-in for `VisionImageContextBuilder`. Returns scripted
/// contexts in order, so multi-image composition can be tested exactly.
final class MockVisionImageContextBuilder: VisionImageContextBuilding, @unchecked Sendable {
    private let scripted: [VisionImageContext?]
    private let lock = NSLock()
    private var index = 0
    private(set) var callCount = 0

    init(scripted: [VisionImageContext?]) {
        self.scripted = scripted
    }

    convenience init(returning context: VisionImageContext?) {
        self.init(scripted: [context])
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
    /// entire 4,096-token window.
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
        XCTAssertEqual(builder.callCount, 0, "Vision must not run when there are no attachments")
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
        XCTAssertEqual(builder.callCount, 3)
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
