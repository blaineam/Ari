//
//  PictureSettingsPrecedenceTests.swift
//  AriTests
//
//  Picture settings resolve conversation › model › the model type's
//  defaults, each field on its own, and the conversation's part travels
//  with the conversation.
//

import XCTest
import CheckpointKit
@testable import Ari

final class PictureSettingsPrecedenceTests: XCTestCase {

    private let defaults = CheckpointGenerationSettings(
        steps: 25, guidance: 6, size: 1024, sampler: .dpmPlusPlus2MKarras, negativePrompt: "", eightBitUNet: nil
    )

    func testDefaultsWhenNothingIsSet() {
        let result = PictureSettingsResolution.resolve(defaults: defaults, model: defaults, conversation: nil)
        XCTAssertEqual(result.settings, defaults)
        XCTAssertTrue(PictureSettingField.allCases.allSatisfy { result.sources[$0] == .defaults })
    }

    func testTheModelOverridesTheDefaultsFieldByField() {
        var model = defaults
        model.steps = 30
        model.negativePrompt = "blurry"
        let result = PictureSettingsResolution.resolve(defaults: defaults, model: model, conversation: nil)
        XCTAssertEqual(result.settings.steps, 30)
        XCTAssertEqual(result.sources[.steps], .model)
        XCTAssertEqual(result.sources[.negativePrompt], .model)
        XCTAssertEqual(result.sources[.size], .defaults, "a field the model didn't change still reads as the default")
    }

    func testTheConversationOverridesTheModel() {
        var model = defaults
        model.steps = 30
        model.guidance = 7
        model.seed = 42
        var conversation = PictureOverrides()
        conversation.steps = 12
        conversation.size = 768
        conversation.sampler = .euler
        conversation.negativePrompt = ""
        conversation.eightBitUNet = true
        let result = PictureSettingsResolution.resolve(defaults: defaults, model: model, conversation: conversation)
        XCTAssertEqual(result.settings.steps, 12)
        XCTAssertEqual(result.sources[.steps], .conversation)
        XCTAssertEqual(result.settings.guidance, 7, "unset in the conversation, so the model's")
        XCTAssertEqual(result.sources[.guidance], .model)
        XCTAssertEqual(result.settings.size, 768)
        XCTAssertEqual(result.settings.sampler, .euler)
        XCTAssertEqual(result.settings.negativePrompt, "", "an empty negative prompt is a choice, not 'unset'")
        XCTAssertEqual(result.sources[.negativePrompt], .conversation)
        XCTAssertEqual(result.settings.eightBitUNet, true)
        XCTAssertEqual(result.settings.seed, 42, "the model's fixed seed stands unless the conversation says otherwise")
    }

    func testSeedChoices() {
        var model = defaults
        model.seed = 42
        var random = PictureOverrides()
        random.randomSeed = true
        XCTAssertNil(PictureSettingsResolution.resolve(defaults: defaults, model: model, conversation: random).settings.seed,
                     "the conversation can ask for random over a model's fixed seed")
        var fixed = PictureOverrides()
        fixed.seed = 7
        XCTAssertEqual(PictureSettingsResolution.resolve(defaults: defaults, model: defaults, conversation: fixed).settings.seed, 7)
    }

    func testOutOfRangeConversationValuesAreIgnored() {
        var conversation = PictureOverrides()
        conversation.steps = 500
        conversation.size = 333
        conversation.guidance = 99
        let result = PictureSettingsResolution.resolve(defaults: defaults, model: defaults, conversation: conversation)
        XCTAssertEqual(result.settings.steps, 25)
        XCTAssertEqual(result.settings.size, 1024)
        XCTAssertEqual(result.settings.guidance, 6)
        XCTAssertEqual(result.sources[.steps], .defaults)
    }

    func testCoreMLModelsOnlyTakeWhatTheyCanUse() {
        let model = LocalDiffusionCatalog.sd21
        var conversation = PictureOverrides()
        conversation.size = 1024
        conversation.steps = 30
        conversation.sampler = .euler
        let result = PictureSettingsResolution.effective(for: model, conversation: conversation)
        XCTAssertEqual(result.settings.size, model.nativeSize, "a Core ML conversion has a fixed size")
        XCTAssertEqual(result.settings.steps, 30)
        XCTAssertEqual(PictureSettingsResolution.fields(for: model), [.steps, .guidance, .negativePrompt, .seed])
    }

    func testTheConversationsPictureChoicesTravelWithIt() throws {
        var conversation = Conversation()
        conversation.pictureModelID = "imported-ym"
        var overrides = PictureOverrides()
        overrides.steps = 18
        overrides.sampler = .euler
        conversation.pictureOverrides = overrides
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(conversation))
        XCTAssertEqual(decoded.pictureModelID, "imported-ym")
        XCTAssertEqual(decoded.pictureOverrides, overrides)

        // An older conversation without the fields still decodes.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Conversation())) as? [String: Any])
        json.removeValue(forKey: "pictureModelID")
        json.removeValue(forKey: "pictureOverrides")
        let old = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.pictureModelID)
        XCTAssertNil(old.pictureOverrides)

        // A change made on another device is not dropped as "nothing new".
        var edited = decoded
        edited.pictureOverrides?.steps = 40
        XCTAssertEqual(ConversationMerge.significance(from: decoded, to: edited), .structural)
    }

    @MainActor
    func testAConversationsOwnPictureModelWins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Conv Model \(UUID().uuidString.prefix(5)).safetensors")
        try LocalDiffusion.syntheticSDXLCheckpoint().write(to: source)
        let result = try await ModelImporter.importModel(from: source, checkpointGate: { _ in nil }) { _ in }
        defer { try? FileManager.default.removeItem(at: result.location) }
        let id = result.location.lastPathComponent

        var conversation = Conversation()
        conversation.pictureModelID = id
        let diffusion = LocalDiffusion.shared
        #if os(macOS)
        XCTAssertEqual(diffusion.pictureModel(for: conversation)?.id, id)
        #endif
        // A tag naming this device counts as local; another device's isn't run here.
        XCTAssertEqual(diffusion.pictureModel(forID: "remote:\(DeviceIdentification.deviceID)\n\(id)")?.id,
                       diffusion.pictureModel(forID: id)?.id)
        conversation.pictureModelID = "remote:some-other-mac\n\(id)"
        XCTAssertNil(diffusion.pictureModel(for: conversation))
    }
}
