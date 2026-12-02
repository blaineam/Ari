//
//  FilmComfyUIEngineTests.swift
//  AriTests
//
//  Film Studio renders shots with a ComfyUI video workflow: the engine is
//  offered, follows the app's selection only when that selection makes clips,
//  lists only video workflows, and fails a shot in words rather than silently
//  when there is nothing to render with.
//

import XCTest
@testable import Ari

@MainActor
final class FilmComfyUIEngineTests: XCTestCase {

    private var library: URL!
    private let store = StoryboardStore.shared
    private let defaults = UserDefaults.standard
    private var saved: [String: Any?] = [:]
    private let keys = [
        "UseSelectedModel", "SelectedCloudProvider", ComfyUISettings.selectedModelKey,
        ComfyUISettings.workflowsKey, ComfyUISettings.serverURLKey,
    ]

    private func videoWorkflow(_ name: String) -> ComfyUIWorkflow {
        ComfyUIWorkflow(name: name, json: #"{"1":{"class_type":"SaveVideo","inputs":{}}}"#)
    }

    private let pictureWorkflow = ComfyUIWorkflow(
        name: "Pictures", json: #"{"1":{"class_type":"SaveImage","inputs":{}}}"#)

    override func setUp() async throws {
        try await super.setUp()
        for key in keys { saved[key] = defaults.object(forKey: key) }
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmComfyUIEngineTests-\(UUID().uuidString)", isDirectory: true)
        store.directoryOverride = library
        store.load()
    }

    override func tearDown() async throws {
        for (key, value) in saved { defaults.set(value, forKey: key) }
        store.directoryOverride = nil
        store.clearError()
        store.load()
        try? FileManager.default.removeItem(at: library)
        try await super.tearDown()
    }

    func testTheEngineIsOfferedAndSurvivesSaving() throws {
        XCTAssertTrue(FilmEngine.allCases.contains(.comfyUI))
        XCTAssertEqual(FilmEngine.comfyUI.label, "ComfyUI")
        let data = try JSONEncoder().encode([FilmEngine.comfyUI])
        XCTAssertEqual(try JSONDecoder().decode([FilmEngine].self, from: data), [.comfyUI])
    }

    func testTheSelectionDecidesWhetherFilmsFollowComfyUI() {
        let clip = videoWorkflow("Clips")
        ComfyUISettings.workflows = [clip, pictureWorkflow]
        defaults.set(true, forKey: "UseSelectedModel")
        defaults.set(ModelProvider.comfyUI.rawValue, forKey: "SelectedCloudProvider")

        ComfyUISettings.selectedModel = ComfyUISettings.workflowPrefix + clip.id
        XCTAssertEqual(FilmEngineResolver.fromSelection(), .comfyUI)
        XCTAssertEqual(FilmEngineResolver.modelIdentifier(for: .comfyUI),
                       ComfyUISettings.workflowPrefix + clip.id)

        ComfyUISettings.selectedModel = ComfyUISettings.workflowPrefix + pictureWorkflow.id
        XCTAssertEqual(FilmEngineResolver.fromSelection(), .drawThings, "a picture workflow cannot render a shot")
        ComfyUISettings.selectedModel = ComfyUISettings.checkpointPrefix + "sdxl.safetensors"
        XCTAssertEqual(FilmEngineResolver.fromSelection(), .drawThings)
    }

    func testOnlyVideoWorkflowsAreOffered() {
        let clip = videoWorkflow("Clips")
        ComfyUISettings.workflows = [pictureWorkflow, clip]
        XCTAssertEqual(FilmModelCatalog.choices(for: .comfyUI).map(\.name), ["Clips"])
        XCTAssertEqual(FilmModelCatalog.choices(for: .comfyUI).map(\.id),
                       [ComfyUISettings.workflowPrefix + clip.id])
    }

    func testAShotWithNoVideoWorkflowFailsInWords() async throws {
        ComfyUISettings.workflows = [pictureWorkflow]
        ComfyUISettings.selectedModel = ""
        var film = store.create(title: "Comfy")
        film.engine = .comfyUI
        film.segments = [StoryboardSegment(description: "A kite over the sea")]
        store.update(film)
        await store.generate(film)

        let done = try XCTUnwrap(store.storyboards.first { $0.id == film.id })
        XCTAssertEqual(done.segments[0].state, .failed)
        XCTAssertTrue(done.segments[0].failureReason?.contains("video workflow") ?? false,
                      done.segments[0].failureReason ?? "")
        XCTAssertTrue(done.segments[0].takes.isEmpty)
    }
}
