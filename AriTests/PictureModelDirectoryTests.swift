//
//  PictureModelDirectoryTests.swift
//  AriTests
//
//  "Browse Models": the curated directory shipped in the app — that it
//  parses, that only licence-clean and non-adult entries survive, that each
//  device is offered what it can run (and told why not for the rest), and
//  that a download lands where the list will find it.
//

import XCTest
import CheckpointKit
@testable import Ari

final class PictureModelDirectoryTests: XCTestCase {

    private let iPhone8 = PictureModelDirectory.Device(platform: .ios, memoryGB: 7.5, runsMLX: true)
    private let iPhone12 = PictureModelDirectory.Device(platform: .ios, memoryGB: 11.7, runsMLX: true)
    private let mac16 = PictureModelDirectory.Device(platform: .macos, memoryGB: 16, runsMLX: true)
    private let mac8 = PictureModelDirectory.Device(platform: .macos, memoryGB: 8, runsMLX: true)

    func testTheBundledDirectoryParsesAndIsLicenceClean() throws {
        let directory = try PictureModelDirectory.bundled()
        XCTAssertGreaterThanOrEqual(directory.models.count, 8)
        XCTAssertEqual(Set(directory.models.map(\.id)).count, directory.models.count, "ids are unique")
        for entry in directory.models {
            XCTAssertTrue(PictureModelDirectory.allowedLicences.contains(entry.licenceKind), entry.id)
            XCTAssertNotEqual(entry.nsfw, true, entry.id)
            XCTAssertEqual(entry.licenceURL.scheme, "https", entry.id)
            XCTAssertGreaterThan(entry.bytes, 100_000_000, entry.id)
            XCTAssertEqual(Set(entry.summary.keys), ["en", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "zh-Hans"],
                           "\(entry.id) is described in all nine languages")
            switch entry.kind {
            case .coreML:
                XCTAssertTrue(entry.repository.hasPrefix("apple/"), entry.id)
                let resources = try XCTUnwrap(entry.resources, entry.id)
                XCTAssertTrue(resources.contains("vocab.json") && resources.contains("merges.txt"), entry.id)
                XCTAssertNotNil(entry.resourcePath, entry.id)
            case .checkpoint:
                XCTAssertTrue(entry.file?.hasSuffix(".safetensors") == true, entry.id)
                XCTAssertNotNil(entry.downloadURL, entry.id)
            }
        }
    }

    func testARefreshedCatalogCannotSlipInUnsuitableEntries() throws {
        let json = """
        {"version": 2, "models": [
          {"id": "ok", "kind": "coreML", "name": "OK", "summary": {"en": "fine"}, "family": "sd15",
           "repository": "apple/x", "resourcePath": "c", "resources": ["vocab.json", "merges.txt"],
           "bytes": 1, "minimumMemoryGB": 0, "platforms": ["ios"], "nativeSize": 512,
           "licence": "CreativeML OpenRAIL-M", "licenceKind": "openrail-m", "licenceURL": "https://example.com/l"},
          {"id": "nc", "kind": "checkpoint", "name": "NC", "summary": {"en": "x"}, "family": "sdxl",
           "repository": "a/b", "file": "m.safetensors", "bytes": 1, "minimumMemoryGB": 16, "platforms": ["macos"],
           "nativeSize": 1024, "licence": "Non-commercial", "licenceKind": "sai-nc-community", "licenceURL": "https://example.com/l"},
          {"id": "adult", "kind": "checkpoint", "name": "A", "summary": {"en": "x"}, "family": "sdxl",
           "repository": "a/c", "file": "m.safetensors", "bytes": 1, "minimumMemoryGB": 16, "platforms": ["macos"],
           "nativeSize": 1024, "licence": "MIT", "licenceKind": "mit", "licenceURL": "https://example.com/l", "nsfw": true}
        ]}
        """
        let directory = try PictureModelDirectory.parse(Data(json.utf8))
        XCTAssertEqual(directory.models.map(\.id), ["ok"])
    }

    func testEachDeviceIsOfferedWhatItCanRun() throws {
        let directory = try PictureModelDirectory.bundled()
        func available(_ device: PictureModelDirectory.Device) -> Set<String> {
            Set(directory.entries(for: device).filter { $0.availability == .available }.map(\.entry.id))
        }
        XCTAssertEqual(available(iPhone8), ["sd-1-5-palettized", "sd-2-1-base-palettized", "sdxl-base-ios"])
        XCTAssertEqual(available(mac16), ["sd-1-5", "sd-2-1-base", "sdxl-base", "catalog-sdxl-base-1-0", "catalog-sd-1-5"])
        XCTAssertEqual(available(mac8), ["sd-1-5", "sd-2-1-base", "catalog-sd-1-5"], "XL needs 16 GB on a Mac")

        // The rest are listed after, with a reason, never silently dropped.
        let iPhoneList = directory.entries(for: iPhone12)
        XCTAssertEqual(iPhoneList.count, directory.models.count)
        XCTAssertEqual(iPhoneList.first?.availability, .available)
        let mac = try XCTUnwrap(iPhoneList.first { $0.entry.id == "catalog-sdxl-base-1-0" })
        XCTAssertEqual(mac.availability, .otherPlatform(.macos))
        XCTAssertNotNil(PictureModelBrowserView.reason(mac.availability))

        let small = PictureModelDirectory.Device(platform: .ios, memoryGB: 4, runsMLX: true)
        let xl = try XCTUnwrap(directory.models.first { $0.id == "sdxl-base-ios" })
        XCTAssertEqual(PictureModelDirectory.availability(of: xl, on: small), .needsMemory(8, 4))
        let checkpoint = try XCTUnwrap(directory.models.first { $0.id == "catalog-sd-1-5" })
        XCTAssertEqual(PictureModelDirectory.availability(of: checkpoint,
                                                         on: .init(platform: .macos, memoryGB: 64, runsMLX: false)), .needsMLX)
    }

    func testDescriptionsFollowTheLanguage() throws {
        let entry = try XCTUnwrap(try PictureModelDirectory.bundled().models.first { $0.id == "sdxl-base" })
        XCTAssertEqual(entry.localizedSummary(languages: ["de-DE"]), entry.summary["de"])
        XCTAssertEqual(entry.localizedSummary(languages: ["zh-Hans-CN"]), entry.summary["zh-Hans"])
        XCTAssertEqual(entry.localizedSummary(languages: ["pt-PT"]), entry.summary["pt-BR"])
        XCTAssertEqual(entry.localizedSummary(languages: ["sv-SE"]), entry.summary["en"])
    }

    func testCoreMLEntriesBecomeDownloadableModelsWithTheOriginalIDs() throws {
        // Installed models keep working: the ids are the ones 7.1.0 shipped.
        XCTAssertEqual(LocalDiffusionCatalog.sd21.repository, "apple/coreml-stable-diffusion-2-1-base")
        XCTAssertEqual(LocalDiffusionCatalog.sdxl.minimumMemoryGigabytes, 16)
        XCTAssertEqual(LocalDiffusionCatalog.sdxlMobile.resourcePath, "coreml-stable-diffusion-xl-base-ios_split_einsum_compiled")
        XCTAssertTrue(LocalDiffusionCatalog.sd21Mobile.prefersNeuralEngine)
        let sd15 = try XCTUnwrap(LocalDiffusionCatalog.model(id: "sd-1-5-palettized"))
        XCTAssertEqual(sd15.resourcePath, "split_einsum_v2/compiled")
        XCTAssertTrue(sd15.resources.contains("Unet.mlmodelc"))
    }

    func testACheckpointDownloadLandsWhereTheListLooks() throws {
        let entry = try XCTUnwrap(try PictureModelDirectory.bundled().models.first { $0.id == "catalog-sdxl-base-1-0" })
        let folder = URL(fileURLWithPath: "/tmp/models", isDirectory: true)
        let plan = try XCTUnwrap(LocalDiffusion.checkpointDownloadPlan(entry, in: folder))
        XCTAssertEqual(plan.remote.absoluteString,
                       "https://huggingface.co/stabilityai/stable-diffusion-xl-base-1.0/resolve/main/sd_xl_base_1.0.safetensors")
        XCTAssertEqual(plan.file, "sd_xl_base_1.0.safetensors")
        XCTAssertEqual(plan.expectedBytes, entry.bytes)
        XCTAssertEqual(plan.destination.lastPathComponent, entry.id)
        XCTAssertTrue(plan.staging.lastPathComponent.hasPrefix("."), "staging is hidden from the list until it is complete")
        XCTAssertEqual(plan.staging.deletingLastPathComponent(), plan.destination.deletingLastPathComponent(),
                       "staged beside the destination, so installing is one rename")
        let coreML = try XCTUnwrap(try PictureModelDirectory.bundled().models.first { $0.kind == .coreML })
        XCTAssertNil(LocalDiffusion.checkpointDownloadPlan(coreML, in: folder), "Core ML entries use the Hub download")
    }

    @MainActor
    func testADownloadedDirectoryCheckpointIsListedWithItsDescription() throws {
        let entry = try XCTUnwrap(try PictureModelDirectory.bundled().models.first { $0.id == "catalog-sd-1-5" })
        let folder = LocalDiffusion.directory.appendingPathComponent(entry.id, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // What downloadCheckpoint writes after the file arrives.
        let file = entry.file ?? "m.safetensors"
        try LocalDiffusion.syntheticSDXLCheckpoint().write(to: folder.appendingPathComponent(file))
        let manifest = LocalDiffusion.ImportedManifest(
            displayName: entry.name, architecture: .stableDiffusion, importedAt: Date(),
            checkpoint: CheckpointInfo(family: .sd15, prediction: .epsilon, fileName: file, bookmark: nil, fileSize: 1, parameterCount: 1)
        )
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(LocalDiffusion.manifestName))

        let listed = try XCTUnwrap(LocalDiffusion.shared.importedModels().first { $0.id == entry.id })
        XCTAssertEqual(listed.displayName, entry.name)
        XCTAssertEqual(listed.summary, entry.localizedSummary())
        XCTAssertTrue(LocalDiffusion.shared.isInstalled(listed))
    }
}
