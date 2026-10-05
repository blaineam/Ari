//
//  IntentImageNormalizerTests.swift
//  AriTests
//
//  Hermetic tests for the EditImage HTTP-400 fix (build 556 USER QA):
//  - IntentImageNormalizer: real HEIC fixture bytes (encoded in-test via
//    ImageIO, no bundle resource, no network) must come out as PNG/JPEG,
//    EXIF orientation baked, dimensions capped.
//  - The image-model catalog: imageEntities / supportsImageEditing /
//    defaultImageEntity over the mocked data source (no Keychain, no MLX).
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Ari

// MARK: - Fixture helpers (pure ImageIO — no UIKit, no network)

private func makeFixtureCGImage(width: Int, height: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    // Two blocks of color so lossy encoders keep real content.
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
    return context.makeImage()
}

private func encodeFixture(
    width: Int,
    height: Int,
    type: UTType,
    properties: [CFString: Any]? = nil
) -> Data? {
    guard let image = makeFixtureCGImage(width: width, height: height) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        output, type.identifier as CFString, 1, nil
    ) else { return nil }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
    guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
    return output as Data
}

private func pixelDimensions(of data: Data) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (width, height)
}

private func exifOrientation(of data: Data) -> UInt32 {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let orientation = properties[kCGImagePropertyOrientation] as? UInt32 else { return 1 }
    return orientation
}

// MARK: - Normalizer

final class IntentImageNormalizerTests: XCTestCase {

    /// Real HEIC bytes, like a Photos pick / "Latest Photos" shortcut input
    /// hands the intent. Skips only if this device can't encode HEIC.
    private func fixtureHEIC(width: Int = 2600, height: Int = 1500) throws -> Data {
        guard let data = encodeFixture(width: width, height: height, type: .heic) else {
            throw XCTSkip("HEIC encoding unavailable on this test device")
        }
        // Sanity: this really is an ISO-BMFF/HEIC container ("ftyp" box),
        // i.e. exactly the bytes that used to be uploaded raw and 400.
        XCTAssertEqual(Data(data[4..<8]), Data("ftyp".utf8), "fixture must be real HEIC")
        XCTAssertFalse(IntentImageNormalizer.isPNG(data))
        XCTAssertFalse(IntentImageNormalizer.isJPEG(data))
        return data
    }

    func testHEICBecomesPNGForOpenAIUploads() throws {
        let heic = try fixtureHEIC()
        let normalized = try IntentImageNormalizer.normalizeForUpload(heic, format: .png)

        XCTAssertTrue(IntentImageNormalizer.isPNG(normalized), "OpenAI edit uploads must be PNG bytes")
        let dims = try XCTUnwrap(pixelDimensions(of: normalized))
        XCTAssertEqual(max(dims.width, dims.height), 2048, "longest side capped to the provider limit")
        // Aspect ratio preserved (within rounding).
        let originalRatio = 2600.0 / 1500.0
        let normalizedRatio = Double(dims.width) / Double(dims.height)
        XCTAssertEqual(normalizedRatio, originalRatio, accuracy: 0.02)
    }

    func testHEICBecomesJPEGForGrokAndGeminiUploads() throws {
        let heic = try fixtureHEIC(width: 1200, height: 900)
        let normalized = try IntentImageNormalizer.normalizeForUpload(heic, format: .jpeg)

        XCTAssertTrue(IntentImageNormalizer.isJPEG(normalized), "Grok/Gemini inline images must be JPEG bytes")
        let dims = try XCTUnwrap(pixelDimensions(of: normalized))
        XCTAssertEqual(dims.width, 1200)
        XCTAssertEqual(dims.height, 900)
    }

    func testUprightInLimitPNGPassesThroughUntouched() throws {
        let png = try XCTUnwrap(encodeFixture(width: 400, height: 300, type: .png))
        let normalized = try IntentImageNormalizer.normalizeForUpload(png, format: .png)
        XCTAssertEqual(normalized, png, "no needless re-encode for already-valid uploads")
    }

    func testUprightInLimitJPEGPassesThroughUntouched() throws {
        let jpeg = try XCTUnwrap(encodeFixture(width: 400, height: 300, type: .jpeg))
        let normalized = try IntentImageNormalizer.normalizeForUpload(jpeg, format: .jpeg)
        XCTAssertEqual(normalized, jpeg)
    }

    func testPNGIsTranscodedForJPEGProviders() throws {
        // A Files-picked PNG sent to Grok used to go up labeled
        // data:image/jpeg — now the bytes really are JPEG.
        let png = try XCTUnwrap(encodeFixture(width: 320, height: 240, type: .png))
        let normalized = try IntentImageNormalizer.normalizeForUpload(png, format: .jpeg)
        XCTAssertTrue(IntentImageNormalizer.isJPEG(normalized))
    }

    func testOversizedJPEGIsDownscaledEvenThoughContainerMatches() throws {
        let jpeg = try XCTUnwrap(encodeFixture(width: 3000, height: 1000, type: .jpeg))
        let normalized = try IntentImageNormalizer.normalizeForUpload(jpeg, format: .jpeg)
        XCTAssertTrue(IntentImageNormalizer.isJPEG(normalized))
        let dims = try XCTUnwrap(pixelDimensions(of: normalized))
        XCTAssertEqual(max(dims.width, dims.height), 2048)
    }

    func testEXIFRotationIsBakedIn() throws {
        // Orientation 6 = 90° CW — typical camera portrait. The provider
        // must receive upright pixels, not an EXIF flag it may ignore.
        let rotated = try XCTUnwrap(encodeFixture(
            width: 800, height: 400, type: .jpeg,
            properties: [kCGImagePropertyOrientation: 6]
        ))
        XCTAssertEqual(exifOrientation(of: rotated), 6, "fixture must carry the rotation flag")

        let normalized = try IntentImageNormalizer.normalizeForUpload(rotated, format: .jpeg)
        let dims = try XCTUnwrap(pixelDimensions(of: normalized))
        XCTAssertEqual(dims.width, 400, "rotation baked into the pixels")
        XCTAssertEqual(dims.height, 800)
        XCTAssertEqual(exifOrientation(of: normalized), 1)
    }

    func testNonImageDataThrowsFriendlyError() {
        let garbage = Data("definitely not an image".utf8)
        XCTAssertThrowsError(try IntentImageNormalizer.normalizeForUpload(garbage, format: .png)) { error in
            XCTAssertTrue(error is AriIntentError)
        }
        XCTAssertThrowsError(try IntentImageNormalizer.normalizeForUpload(Data(), format: .jpeg))
    }
}

// MARK: - Image-model catalog

final class ImageModelCatalogTests: XCTestCase {

    private func fullyConfiguredSource() -> MockModelCatalogDataSource {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.openai, .anthropic, .grok, .gemini]
        source.drawThingsServerConfigured = true
        return source
    }

    func testSupportsImageEditingClassification() {
        XCTAssertTrue(ModelCatalog.supportsImageEditing(provider: .openai, modelID: "gpt-image-1.5"))
        XCTAssertTrue(ModelCatalog.supportsImageEditing(provider: .grok, modelID: "grok-imagine-image-quality"))
        XCTAssertTrue(ModelCatalog.supportsImageEditing(provider: .gemini, modelID: "gemini-3-pro-image-preview"))
        // Draw Things generates but can't edit in Ari.
        XCTAssertFalse(ModelCatalog.supportsImageEditing(provider: .drawThings, modelID: "flux-dev"))
        XCTAssertFalse(ModelCatalog.supportsImageEditing(provider: .openai, modelID: "gpt-5.5"))
        XCTAssertFalse(ModelCatalog.supportsImageEditing(provider: .anthropic, modelID: "claude-sonnet-4-6"))
    }

    func testGenerationCatalogListsOnlyImageCapableModels() {
        let entities = ModelCatalog.imageEntities(from: fullyConfiguredSource(), editing: false)
        let ids = Set(entities.map(\.modelID))

        XCTAssertTrue(ids.contains("gpt-image-2"))
        XCTAssertTrue(ids.contains("grok-imagine-image"))
        XCTAssertTrue(ids.contains("gemini-3-pro-image"))
        XCTAssertTrue(ids.contains("gemini-3.1-flash-image"))
        XCTAssertTrue(entities.contains { $0.provider == .drawThings })

        // No chat / video / local models leak into the image picker.
        XCTAssertFalse(ids.contains("gpt-5.5"))
        XCTAssertFalse(ids.contains("grok-4.3"))
        XCTAssertFalse(ids.contains("grok-imagine-video"))
        XCTAssertFalse(ids.contains("veo-3.1-generate-preview"))
        XCTAssertFalse(entities.contains { $0.provider == .anthropic })
        XCTAssertFalse(entities.contains { $0.provider == .local })
        XCTAssertFalse(entities.contains { $0.provider == .ollama })
    }

    func testEditingCatalogExcludesDrawThings() {
        let entities = ModelCatalog.imageEntities(from: fullyConfiguredSource(), editing: true)
        XCTAssertFalse(entities.contains { $0.provider == .drawThings })
        XCTAssertTrue(entities.contains { $0.provider == .openai })
        XCTAssertTrue(entities.contains { $0.provider == .grok })
        XCTAssertTrue(entities.contains { $0.provider == .gemini })
    }

    func testUnconfiguredProvidersNeverAppear() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.grok]
        let entities = ModelCatalog.imageEntities(from: source, editing: false)
        XCTAssertEqual(Set(entities.map(\.provider)), [.grok])
    }

    func testFortressModeLeavesOnlyDrawThings() {
        var source = fullyConfiguredSource()
        source.fortressModeEnabled = true
        let generation = ModelCatalog.imageEntities(from: source, editing: false)
        XCTAssertEqual(Set(generation.map(\.provider)), [.drawThings])
        XCTAssertTrue(ModelCatalog.imageEntities(from: source, editing: true).isEmpty)
    }

    func testDefaultIsCurrentSelectionWhenImageCapable() {
        var source = fullyConfiguredSource()
        source.useSelectedModel = true
        source.selectedProvider = .openai
        source.selectedModels[.openai] = "gpt-image-2"

        let def = ModelCatalog.defaultImageEntity(from: source, editing: false)
        XCTAssertEqual(def?.provider, .openai)
        XCTAssertEqual(def?.modelID, "gpt-image-2")

        let editDefault = ModelCatalog.defaultImageEntity(from: source, editing: true)
        XCTAssertEqual(editDefault?.modelID, "gpt-image-2")
    }

    func testDefaultFallsBackInPipelineOrderWhenSelectionIsChatModel() {
        var source = fullyConfiguredSource()
        source.useSelectedModel = true
        source.selectedProvider = .openai
        source.selectedModels[.openai] = "gpt-5.5" // chat model — not image-capable

        // Generation fallback order starts at Draw Things…
        XCTAssertEqual(ModelCatalog.defaultImageEntity(from: source, editing: false)?.provider, .drawThings)
        // …editing skips Draw Things and lands on Grok.
        let editDefault = ModelCatalog.defaultImageEntity(from: source, editing: true)
        XCTAssertEqual(editDefault?.provider, .grok)
        // The catalog lists the newest Grok image model first (174e62d).
        XCTAssertEqual(editDefault?.modelID, "grok-imagine-image-2.0")
    }

    func testDefaultIsNilWhenNothingImageCapableIsConfigured() {
        var source = MockModelCatalogDataSource()
        source.apiKeys = [.anthropic] // chat-only provider
        XCTAssertNil(ModelCatalog.defaultImageEntity(from: source, editing: false))
        XCTAssertNil(ModelCatalog.defaultImageEntity(from: source, editing: true))
    }
}
