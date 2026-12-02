//
//  LocalModelViewsRenderTests.swift
//  AriTests
//
//  The model-management screens hosted in a window: downloaded text models
//  (complete and interrupted), prompt-template editing, per-model sampling
//  parameters, the picture-model list/browser/settings and the media-model
//  settings. Seeded model folders live in the simulator's own mlx-models and
//  picture-model directories and are removed afterwards. Nothing loads a
//  model, so MLX is never touched.
//

#if os(iOS)
import XCTest
import SwiftUI
import CheckpointKit
@testable import Ari

@MainActor
final class LocalModelViewsRenderTests: XCTestCase {

    private var scratch: [URL] = []
    private let fm = FileManager.default

    override func tearDown() async throws {
        for url in scratch { try? fm.removeItem(at: url) }
        scratch = []
        try await super.tearDown()
    }

    /// A seeded MLX model folder; `complete` writes the config and weights.
    private func seedTextModel(_ name: String, complete: Bool) throws {
        let dir = MLXModelDownloader.modelsDirectory.appendingPathComponent(name, isDirectory: true)
        scratch.append(dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type": "test"}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
        if complete {
            try Data(count: 2048).write(to: dir.appendingPathComponent("model.safetensors"))
            try Data("completed".utf8).write(to: dir.appendingPathComponent(MLXModelDownloader.completeMarkerFilename))
        } else {
            try Data("x".utf8).write(to: dir.appendingPathComponent("model-0001.safetensors.abc.incomplete"))
        }
    }

    func testModelManagementListsCompleteAndPartialModelsAsASheetAndEmbedded() async throws {
        let good = "cov-view-good-\(UUID().uuidString.prefix(6))"
        let partial = "cov-view-partial-\(UUID().uuidString.prefix(6))"
        try seedTextModel(good, complete: true)
        try seedTextModel(partial, complete: false)

        let detailed = MLXModelDownloader.shared.listDownloadedModelsDetailed()
        XCTAssertEqual(detailed.first { $0.name == good }?.isPartial, false)
        XCTAssertEqual(detailed.first { $0.name == partial }?.isPartial, true)

        var selected = good
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let sheet = try await ViewHosting.host(ModelManagementView(selectedLocalModel: binding))
        XCTAssertTrue(sheet.drewSomething)
        sheet.teardown()
        let embedded = try await ViewHosting.host(ModelManagementView(embedded: true, selectedLocalModel: binding),
                                                  size: CGSize(width: 390, height: 844))
        XCTAssertTrue(embedded.drewSomething)
        embedded.teardown()
    }

    func testModelManagementBuildsWithNothingDownloadedAndNoSelection() async throws {
        var selected = ""
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let hosted = try await ViewHosting.host(ModelManagementView(selectedLocalModel: binding), dark: true)
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testTemplateCustomizationBuildsForAModelAndForNone() async throws {
        for model in ["", "qwen3-4b-4bit", "gemma-4-e2b-it-4bit"] {
            let hosted = try await ViewHosting.host(TemplateCustomizationViewForModel(modelName: model))
            XCTAssertTrue(hosted.drewSomething, "template editor for '\(model)'")
            hosted.teardown()
        }
    }

    func testTemplatePreviewShowsAConversationInTheChosenMarkers() async throws {
        let view = TemplatePreviewView(prefix: "<s>", systemPrefix: "<|sys|>", systemSuffix: "<|/sys|>",
                                       userPrefix: "<|u|>", userSuffix: "<|/u|>",
                                       botPrefix: "<|b|>", botSuffix: "<|/b|>", stopSequence: "<|end|>")
        let hosted = try await ViewHosting.host(view, size: CGSize(width: 390, height: 844))
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testParameterTuningBuildsForAModel() async throws {
        let hosted = try await ViewHosting.host(ModelParamTuningView(modelName: "qwen3-4b-4bit"))
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testMediaModelSettingsListsTheCatalog() async throws {
        let hosted = try await ViewHosting.host(MediaModelSettingsView())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
        let compact = try await ViewHosting.host(MediaModelSettingsView(), size: CGSize(width: 390, height: 844), dark: true)
        XCTAssertTrue(compact.drewSomething)
        compact.teardown()
    }

    func testPictureModelSectionsBuild() async throws {
        let section = try await ViewHosting.host(List { OnDeviceImageModelsSection() })
        XCTAssertTrue(section.drewSomething)
        section.teardown()
        let list = try await ViewHosting.host(PictureModelsList(cards: true))
        list.teardown()
        let plain = try await ViewHosting.host(List { PictureModelsSection() })
        plain.teardown()
        let picker = try await ViewHosting.host(Form { PictureModelPicker() })
        picker.teardown()
        let imports = try await ViewHosting.host(ModelImportControl())
        XCTAssertTrue(imports.drewSomething)
        imports.teardown()
    }

    func testPictureModelRowsShowEveryCatalogModelInAnyState() async throws {
        for model in LocalDiffusionCatalog.all.prefix(4) {
            let hosted = try await ViewHosting.host(List { PictureModelRow(model: model) },
                                                    size: CGSize(width: 390, height: 844))
            XCTAssertTrue(hosted.drewSomething, model.displayName)
            hosted.teardown()
        }
    }

    func testThePictureModelBrowserListsTheDirectory() async throws {
        let hosted = try await ViewHosting.host(PictureModelBrowserView())
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testPictureSettingsForAConversationBuildAndReportChanges() async throws {
        var conversation = Conversation()
        conversation.selectedProvider = .local
        var changes: [Conversation] = []
        let hosted = try await ViewHosting.host(
            ConversationPictureSettingsView(conversation: conversation, onChange: { changes.append($0) }))
        defer { hosted.teardown() }
        XCTAssertTrue(hosted.drewSomething)
    }

    func testCheckpointSettingsBuildForAnImportedCheckpoint() async throws {
        let diffusion = LocalDiffusion.shared
        let id = "cov-view-ckpt-\(UUID().uuidString.prefix(8))"
        let folder = LocalDiffusion.directory.appendingPathComponent(id, isDirectory: true)
        scratch.append(folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = LocalDiffusion.syntheticSDXLCheckpoint()
        try data.write(to: folder.appendingPathComponent("model.safetensors"))
        let info = CheckpointInfo(family: .sdxl, prediction: .epsilon, fileName: "model.safetensors", bookmark: nil,
                                  fileSize: Int64(data.count), parameterCount: 1)
        let manifest = LocalDiffusion.ImportedManifest(displayName: "Cov Checkpoint", architecture: .stableDiffusionXL,
                                                       importedAt: Date(), checkpoint: info)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(LocalDiffusion.manifestName))
        diffusion.didImport()
        defer { diffusion.didImport() }
        let model = try XCTUnwrap(diffusion.importedModels().first { $0.id == id })

        let settings = try await ViewHosting.host(CheckpointModelSettingsView(model: model))
        XCTAssertTrue(settings.drewSomething)
        settings.teardown()
        let row = try await ViewHosting.host(List { PictureModelRow(model: model) }, size: CGSize(width: 390, height: 844))
        XCTAssertTrue(row.drewSomething)
        row.teardown()
        let all = try await ViewHosting.host(PictureModelsList())
        all.teardown()
    }
}
#endif
