//
//  PhotoInfillRepaintTests.swift
//  AriTests
//
//  Photo Studio's hosted repaint end to end, with the provider stubbed: the
//  marked region is cropped and sent, what comes back is composited into the
//  picture only where the mask says, the studio's own model choice is used
//  for the call and the app's selection is put back afterwards, and each way
//  a provider can fail ends in a sentence rather than a crash.
//

import XCTest
import CoreGraphics
@testable import Ari

@MainActor
final class PhotoInfillRepaintTests: XCTestCase {

    private var defaults: SavedDefaults!
    private var savedKey: String?
    private var savedRepaint: PhotoGenerativeInfill.Repaint?

    override func setUp() async throws {
        try await super.setUp()
        ProviderStub.install()
        defaults = SavedDefaults(["SelectedOpenAIModel", "PhotoStudio_Model_openAI"])
        savedKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey)
        _ = KeychainManager.shared.setString("sk-test", forKey: KeychainManager.openAIAPIKey)
        savedRepaint = PhotoGenerativeInfill.repaint
        PhotoInfillInstaller.install()
    }

    override func tearDown() async throws {
        PhotoGenerativeInfill.repaint = savedRepaint
        if let savedKey { _ = KeychainManager.shared.setString(savedKey, forKey: KeychainManager.openAIAPIKey) }
        else { _ = KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey) }
        defaults.restore()
        ProviderStub.uninstall()
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func solid(_ r: UInt8, _ g: UInt8, _ b: UInt8, size: Int) -> CGImage {
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        for pixel in 0..<(size * size) { rgba[pixel * 4] = r; rgba[pixel * 4 + 1] = g; rgba[pixel * 4 + 2] = b }
        return FrameBytes.image(fromRGBA: rgba, width: size, height: size)!
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        var data = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (data[0], data[1], data[2])
    }

    private func rectMask(_ rect: CGRect, size: Int) -> PhotoMask {
        var mask = PhotoMask(width: size, height: size)
        mask.fill(rect: rect)
        return mask
    }

    private func repaint(area: CGRect, mask: PhotoMask, source: CGImage, engine: PhotoInfillEngine = .openAI) async throws -> CGImage {
        let repaint = try XCTUnwrap(PhotoGenerativeInfill.repaint)
        return try await repaint("a red door", source, area, mask, engine)
    }

    // MARK: Tests

    func testTheReturnedPictureLandsOnlyInsideTheMaskedRegion() async throws {
        let red = PhotoCompositor.png(solid(220, 20, 20, size: 16))!
        ProviderStub.enqueue(.json(["data": [["b64_json": red.base64EncodedString()]]]))
        let source = solid(20, 20, 220, size: 32)
        let area = CGRect(x: 8, y: 8, width: 16, height: 16)

        let merged = try await repaint(area: area, mask: rectMask(area, size: 32), source: source)

        XCTAssertEqual(merged.width, 32)
        XCTAssertEqual(merged.height, 32)
        let inside = pixel(merged, 16, 16)
        XCTAssertGreaterThan(inside.0, 180, "the middle of the region is the generated red")
        XCTAssertLessThan(inside.2, 80)
        let outside = pixel(merged, 2, 2)
        XCTAssertEqual(outside.0, 20, "pixels outside the mask are untouched")
        XCTAssertEqual(outside.2, 220)

        let sent = try XCTUnwrap(ProviderStub.last)
        XCTAssertEqual(sent.url, "https://api.openai.com/v1/images/edits", "a region plus a prompt is an edit")
        XCTAssertEqual(sent.header("Authorization"), "Bearer sk-test")
        XCTAssertTrue(sent.text.contains("a red door"))
    }

    func testTheStudiosModelIsUsedForTheCallAndTheAppsSelectionComesBack() async throws {
        UserDefaults.standard.set("gpt-image-2.5-flare", forKey: "PhotoStudio_Model_openAI")
        UserDefaults.standard.set("gpt-5.5", forKey: "SelectedOpenAIModel")
        let red = PhotoCompositor.png(solid(220, 20, 20, size: 16))!
        ProviderStub.enqueue(.json(["data": [["b64_json": red.base64EncodedString()]]]))
        let area = CGRect(x: 0, y: 0, width: 16, height: 16)

        _ = try await repaint(area: area, mask: rectMask(area, size: 32), source: solid(0, 0, 0, size: 32))

        let sent = try XCTUnwrap(ProviderStub.last)
        XCTAssertTrue(sent.text.contains("gpt-image-2.5-flare"), "the studio's choice reached the provider")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedOpenAIModel"), "gpt-5.5",
                       "the chat's own selection is put back")
    }

    func testAProviderErrorIsReportedInItsOwnWords() async throws {
        ProviderStub.enqueue(.json(["error": ["message": "Your request was rejected by the safety system."]], status: 400))
        let area = CGRect(x: 0, y: 0, width: 16, height: 16)
        do {
            _ = try await repaint(area: area, mask: rectMask(area, size: 32), source: solid(0, 0, 0, size: 32))
            XCTFail("a rejected request is an error")
        } catch MediaEnhancementError.processingFailed(let detail) {
            XCTAssertEqual(detail, "Your request was rejected by the safety system.")
        }
    }

    func testSomethingThatIsNotAPictureIsReportedNotDrawn() async throws {
        ProviderStub.enqueue(.json(["data": [["b64_json": Data("not an image at all".utf8).base64EncodedString()]]]))
        let area = CGRect(x: 0, y: 0, width: 16, height: 16)
        do {
            _ = try await repaint(area: area, mask: rectMask(area, size: 32), source: solid(0, 0, 0, size: 32))
            XCTFail("undecodable bytes are an error")
        } catch MediaEnhancementError.processingFailed(let detail) {
            XCTAssertEqual(detail, "couldn't read what the generator returned")
        }
    }

    func testNoKeyMeansNoRequest() async throws {
        _ = KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        let area = CGRect(x: 0, y: 0, width: 16, height: 16)
        do {
            _ = try await repaint(area: area, mask: rectMask(area, size: 32), source: solid(0, 0, 0, size: 32))
            XCTFail("no key, no request")
        } catch MediaEnhancementError.unsupported(let reason) {
            XCTAssertTrue(reason.contains("OpenAI"), reason)
        }
        XCTAssertTrue(ProviderStub.recorded.isEmpty)
    }

    func testDrawThingsIsSentTheCropAndTheMaskAndNeedsNoKey() async throws {
        let saved = SavedDefaults(["DrawThings_Server_URL"])
        defer { saved.restore() }
        _ = KeychainManager.shared.delete(forKey: KeychainManager.openAIAPIKey)
        ProviderStub.chunkSize = 1 << 16
        ProviderStub.enqueue(try DrawThingsStubStream.reply(frames: 1, size: 64, red: 0.9, green: 0.1, blue: 0.1))
        let source = solid(20, 20, 220, size: 512)
        let area = CGRect(x: 100, y: 100, width: 200, height: 200)
        var mask = PhotoMask(width: 512, height: 512)
        mask.fill(rect: area)

        let merged = try await repaint(area: area, mask: mask, source: source, engine: .drawThings)

        let inside = pixel(merged, 200, 200)
        XCTAssertGreaterThan(inside.0, 180, "the middle of the region is the generated red")
        XCTAssertLessThan(inside.2, 90)
        let outside = pixel(merged, 10, 10)
        XCTAssertEqual(outside.2, 220, "outside the mask is untouched")

        let sent = try DrawThingsStubStream.request(of: try XCTUnwrap(ProviderStub.last))
        XCTAssertEqual(sent.prompt, "a red door")
        XCTAssertTrue(sent.hasImage, "the crop is the starting picture")
        XCTAssertTrue(sent.hasMask, "the mask says where to repaint")
    }

    func testDrawThingsReturningNothingIsReported() async throws {
        ProviderStub.enqueue(try DrawThingsStubStream.reply(frames: 0))
        let area = CGRect(x: 0, y: 0, width: 16, height: 16)
        do {
            _ = try await repaint(area: area, mask: rectMask(area, size: 32), source: solid(0, 0, 0, size: 32), engine: .drawThings)
            XCTFail("an empty generation is an error")
        } catch let error as DrawThingsError {
            guard case .noImageReturned = error else { return XCTFail("\(error)") }
        } catch MediaEnhancementError.processingFailed(let detail) {
            XCTAssertEqual(detail, "the generator returned nothing usable")
        }
    }
}
