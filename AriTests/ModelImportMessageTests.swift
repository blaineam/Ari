//
//  ModelImportMessageTests.swift
//  AriTests
//
//  Every way an import can be refused says why, in words that name the
//  problem: the sentence is the only thing between someone and a seven
//  gigabyte copy that was never going to work.
//

import XCTest
import CheckpointKit
@testable import Ari

final class ModelImportMessageTests: XCTestCase {

    private func text(_ error: ModelImportError) -> String { error.errorDescription ?? "" }

    func testEachRefusalNamesItsProblem() {
        XCTAssertTrue(text(.gguf).contains("GGUF"))
        XCTAssertTrue(text(.loneWeights("pt")).contains(".pt file"))
        XCTAssertTrue(text(.loneWeights("pt")).contains(".safetensors"))
        XCTAssertTrue(text(.diffusersCheckpoint).contains("PyTorch"))
        XCTAssertTrue(text(.uncompiledCoreML).contains(".mlpackage"))
        XCTAssertTrue(text(.archive).contains("Unzip"))
        XCTAssertTrue(text(.incompleteLanguageModel(["tokenizer.json", "config.json"])).contains("tokenizer.json, config.json"))
        XCTAssertTrue(text(.incompleteImageModel(["Unet"])).contains("Missing: Unet"))
        XCTAssertTrue(text(.unreadableConfig).contains("config.json"))
        XCTAssertTrue(text(.notAModel).contains("isn't a model"))
        XCTAssertTrue(text(.alreadyInstalled("Dreamy")).contains("\"Dreamy\""))
        XCTAssertTrue(text(.unreadable("a.bin: denied")).contains("a.bin: denied"))
        XCTAssertEqual(text(.cancelled), "Import cancelled.")
        XCTAssertEqual(text(.checkpointUnsupported("Needs 12 GB")), "Needs 12 GB")
        XCTAssertTrue(text(.bookmarkFailed("stale")).contains("stale"))
    }

    func testNotEnoughSpaceSaysHowMuchIsNeededAndFree() {
        let message = text(.notEnoughSpace(needed: 5_000_000_000, available: 1_000_000_000))
        XCTAssertTrue(message.contains("Not enough space"))
        XCTAssertTrue(message.contains(ByteCountFormatter.string(fromByteCount: 5_000_000_000, countStyle: .file)))
        XCTAssertTrue(message.contains(ByteCountFormatter.string(fromByteCount: 1_000_000_000, countStyle: .file)))
    }

    func testEachCheckpointRejectionExplainsWhatTheFileIs() {
        let expectations: [(CheckpointRejection, String)] = [
            (.notSafetensors, "isn't a readable .safetensors"),
            (.truncated(expected: 100, actual: 10), "incomplete"),
            (.lora, "LoRA"),
            (.inpainting, "inpainting"),
            (.instructPix2Pix, "InstructPix2Pix"),
            (.sdxlRefiner, "refiner"),
            (.diffusersComponent, "one part of a diffusers model"),
            (.vaeOnly, "VAE on its own"),
            (.textEncoderOnly, "text encoder on its own"),
            (.missingComponents(["VAE", "CLIP-L"]), "VAE, CLIP-L"),
        ]
        for (rejection, fragment) in expectations {
            let message = text(.checkpoint(rejection))
            XCTAssertTrue(message.contains(fragment), "\(rejection): \(message)")
        }
    }

    func testRejectionsOfNewerModelFamiliesListWhatDoesWork() {
        for rejection in [CheckpointRejection.flux, .sd3, .unrecognised] {
            let message = text(.checkpoint(rejection))
            XCTAssertTrue(message.contains("Stable Diffusion 1.5, 2.x and SDXL"), "\(rejection): \(message)")
        }
        XCTAssertTrue(text(.checkpoint(.flux)).contains("Flux"))
        XCTAssertTrue(text(.checkpoint(.sd3)).contains("Stable Diffusion 3"))
        XCTAssertEqual(ModelImportError.describe(.lora), text(.checkpoint(.lora)))
    }

    func testErrorsCompareByValue() {
        XCTAssertEqual(ModelImportError.alreadyInstalled("a"), .alreadyInstalled("a"))
        XCTAssertNotEqual(ModelImportError.alreadyInstalled("a"), .alreadyInstalled("b"))
        XCTAssertNotEqual(ModelImportError.gguf, .archive)
    }

    func testAvailableCapacityIsReadForARealFolderAndNotForAMissingOne() {
        let temp = FileManager.default.temporaryDirectory
        XCTAssertGreaterThan(ModelImporter.availableCapacity(at: temp) ?? 0, 0)
        XCTAssertNil(ModelImporter.availableCapacity(at: temp.appendingPathComponent("nowhere-\(UUID().uuidString)")))
    }
}
