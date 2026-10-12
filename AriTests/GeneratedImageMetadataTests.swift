//
//  GeneratedImageMetadataTests.swift
//  AriTests
//
//  A generated image carries its prompt and the model that made it inside the
//  file, so the gallery can show both long after the conversation is gone.
//  Generated images are PNGs, which keep Software/Description in their own text
//  chunks rather than in a TIFF dictionary.
//

import XCTest
import UIKit
@testable import Ari

final class GeneratedImageMetadataTests: XCTestCase {

    private var written: [URL] = []

    override func tearDown() {
        for url in written { try? FileManager.default.removeItem(at: url) }
        written = []
        super.tearDown()
    }

    private func png() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemIndigo.setFill(); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func save(modelName: String?, prompt: String = "a fox in snow") throws -> URL {
        let name = try ImageEncryptionHelper.shared.saveGeneratedImage(data: try png(), isPrivate: false,
                                                                       userPrompt: prompt, modelName: modelName)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("GeneratedImages").appendingPathComponent(name)
        written.append(url)
        return url
    }

    func testAGeneratedImageRoundTripsItsPromptAndModelName() throws {
        let url = try save(modelName: "Flux Dev")

        XCTAssertEqual(ImageEncryptionHelper.shared.readUserPromptFromEXIF(imageURL: url), "a fox in snow")
        XCTAssertEqual(ImageEncryptionHelper.shared.readModelNameFromEXIF(imageURL: url), "Flux Dev")
    }

    func testAnImageSavedWithoutAModelNameReportsNoModel() throws {
        let url = try save(modelName: nil)
        XCTAssertEqual(ImageEncryptionHelper.shared.readUserPromptFromEXIF(imageURL: url), "a fox in snow")
        XCTAssertNil(ImageEncryptionHelper.shared.readModelNameFromEXIF(imageURL: url),
                     "the bare \"Ari\" software tag carries no model")
    }
}
