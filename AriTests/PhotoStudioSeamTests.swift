//
//  PhotoStudioSeamTests.swift
//  AriTests
//
//  The hand-off of a picture to the macOS studio window, and the one-call
//  model override the generative repaint applies and then undoes.
//

import XCTest
import CoreGraphics
@testable import Ari

@MainActor
final class PhotoStudioCoordinatorTests: XCTestCase {

    private func picture() throws -> CGImage {
        try XCTUnwrap(FrameBytes.image(fromRGBA: [UInt8](repeating: 128, count: 4 * 4 * 4), width: 4, height: 4))
    }

    func testOpeningHoldsThePictureUntilTheStudioCloses() throws {
        let coordinator = PhotoStudioCoordinator.shared
        coordinator.clear()
        XCTAssertNil(coordinator.pending)

        var saved: [CGImage] = []
        let image = try picture()
        coordinator.open(image, returningTo: "Luma Editor") { saved.append($0) }
        let pending = try XCTUnwrap(coordinator.pending)
        XCTAssertTrue(pending.image === image)
        XCTAssertEqual(pending.returnsTo, "Luma Editor")
        pending.onSave(image)
        XCTAssertEqual(saved.count, 1)

        coordinator.clear()
        XCTAssertNil(coordinator.pending, "the picture is not held for the life of the process")
    }

    func testEachOpenReplacesTheLastAndSavesInPlaceByDefault() throws {
        let coordinator = PhotoStudioCoordinator.shared
        defer { coordinator.clear() }
        coordinator.open(try picture()) { _ in }
        let first = try XCTUnwrap(coordinator.pending)
        XCTAssertNil(first.returnsTo)
        coordinator.open(try picture()) { _ in }
        XCTAssertNotEqual(coordinator.pending?.id, first.id)
    }
}

final class PhotoInfillOverrideTests: XCTestCase {

    func testEnginesWithoutAGlobalSelectionHaveNothingToUndo() {
        let before = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("Selected") }.count
        PhotoInfillInstaller.overrideSelection(for: .drawThings)()
        PhotoInfillInstaller.overrideSelection(for: .followsChat)()
        let after = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("Selected") }.count
        XCTAssertEqual(before, after)
    }

    func testTheStudiosModelIsAppliedForOneCallAndThenPutBack() {
        let saved = SavedDefaults(["SelectedOpenAIModel", "SelectedGrokModel", "SelectedGeminiModel"])
        defer { saved.restore() }
        let cases: [(PhotoInfillEngine, String)] = [(.openAI, "SelectedOpenAIModel"), (.grok, "SelectedGrokModel"), (.gemini, "SelectedGeminiModel")]
        for (engine, key) in cases {
            UserDefaults.standard.set("the-apps-choice", forKey: key)
            let wanted = PhotoModelCatalog.selected(for: engine)
            let undo = PhotoInfillInstaller.overrideSelection(for: engine)
            XCTAssertEqual(UserDefaults.standard.string(forKey: key), wanted ?? "the-apps-choice", "\(engine)")
            undo()
            XCTAssertEqual(UserDefaults.standard.string(forKey: key), "the-apps-choice", "\(engine) is restored")

            UserDefaults.standard.removeObject(forKey: key)
            let undoFromNothing = PhotoInfillInstaller.overrideSelection(for: engine)
            undoFromNothing()
            XCTAssertNil(UserDefaults.standard.string(forKey: key), "\(engine): an unset selection is unset again")
        }
    }
}

#if targetEnvironment(simulator)
@MainActor
final class PhotoCanvasSimulatorTests: XCTestCase {

    func testUpscalingHereSaysWhyAndLeavesThePictureAlone() async throws {
        let image = try XCTUnwrap(FrameBytes.image(fromRGBA: [UInt8](repeating: 7, count: 8 * 8 * 4), width: 8, height: 8))
        let canvas = PhotoCanvas(image: image)
        await canvas.apply(.upscale)
        XCTAssertEqual(canvas.note, MediaEnhancementLimits.simulatorExplanation)
        XCTAssertEqual(canvas.history.count, 1, "nothing was committed")
        XCTAssertNil(canvas.busy)
        XCTAssertTrue(canvas.image === image)
    }
}
#endif
