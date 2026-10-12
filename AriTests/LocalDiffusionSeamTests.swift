//
//  LocalDiffusionSeamTests.swift
//  AriTests
//
//  On-device pictures at the edges that need no pipeline: what a directory
//  entry becomes, why a device can't run a model, what install and the PNG
//  path refuse before any weights are touched, and the UI-test stand-in
//  picture. Nothing here loads Core ML or MLX.
//

import XCTest
import CoreGraphics
@testable import Ari

@MainActor
final class LocalDiffusionSeamTests: XCTestCase {

    private var savedPreferred: String?

    override func setUp() async throws {
        try await super.setUp()
        savedPreferred = UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey)
        UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey)
        LocalDiffusion.shared.generationContext = nil
    }

    override func tearDown() async throws {
        if let savedPreferred { UserDefaults.standard.set(savedPreferred, forKey: LocalDiffusion.preferredModelKey) }
        else { UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey) }
        LocalDiffusion.shared.generationContext = nil
        try await super.tearDown()
    }

    private func model(id: String = "cov-seam", repository: String? = "owner/repo", minimumGB: Double = 0) -> LocalDiffusionModel {
        LocalDiffusionModel(
            id: id, displayName: "Seam Model", summary: "s", architecture: .stableDiffusion, repository: repository,
            resourcePath: "compiled", resources: ["Unet.mlmodelc"], prefersNeuralEngine: true,
            approximateGigabytes: 2.5, nativeSize: 512, licence: "MIT", minimumMemoryGigabytes: minimumGB
        )
    }

    func testTheSourcePageIsTheRepositoryOnHuggingFace() {
        XCTAssertEqual(model().sourcePage, URL(string: "https://huggingface.co/owner/repo"))
        XCTAssertNil(model(repository: nil).sourcePage, "an imported model has no page")
    }

    func testADeviceWithTooLittleMemoryIsToldHowMuchItNeeds() throws {
        let hungry = model(minimumGB: 12)
        XCTAssertNil(LocalDiffusionCatalog.unsupportedReason(hungry, memoryGigabytes: 12))
        XCTAssertNil(LocalDiffusionCatalog.unsupportedReason(hungry, memoryGigabytes: 11.8), "a quarter-gigabyte of slack")
        let reason = try XCTUnwrap(LocalDiffusionCatalog.unsupportedReason(hungry, memoryGigabytes: 8))
        XCTAssertTrue(reason.contains("12"), reason)
        XCTAssertTrue(reason.contains("8"), reason)
        XCTAssertNil(LocalDiffusionCatalog.unsupportedReason(model(minimumGB: 0), memoryGigabytes: 1))
    }

    func testInstallingRefusesBeforeFetchingAnything() async {
        let diffusion = LocalDiffusion.shared
        let unrunnable = model(id: "cov-seam-hungry", minimumGB: 9_999)
        do {
            try await diffusion.install(unrunnable)
            XCTFail("expected a throw")
        } catch LocalDiffusionError.unsupportedDevice(let reason) {
            XCTAssertTrue(reason.contains("GB"), reason)
        } catch { XCTFail("\(error)") }
        XCTAssertNil(diffusion.downloadProgress["cov-seam-hungry"])

        let imported = model(id: "cov-seam-imported", repository: nil)
        do {
            try await diffusion.install(imported)
            XCTFail("expected a throw")
        } catch LocalDiffusionError.notInstalled(let name) {
            XCTAssertEqual(name, "Seam Model")
        } catch { XCTFail("\(error)") }
    }

    func testAskingForAPictureWithNoModelInstalledSaysSo() async throws {
        let diffusion = LocalDiffusion.shared
        try XCTSkipIf(diffusion.preferredInstalledModel != nil, "this test host has an on-device model installed")
        do {
            _ = try await diffusion.generatePNGFile(prompt: "a cat")
            XCTFail("expected a throw")
        } catch LocalDiffusionError.notInstalled(let name) {
            XCTAssertEqual(name, "An on-device image model")
        }
    }

    func testNoRemoteModelIsPreferredUntilOneIsChosenAndOnline() {
        XCTAssertNil(LocalDiffusion.shared.preferredRemotePictureModel)
        UserDefaults.standard.set("not-a-remote-tag", forKey: LocalDiffusion.preferredModelKey)
        XCTAssertNil(LocalDiffusion.shared.preferredRemotePictureModel)
        XCTAssertNil(LocalDiffusion.shared.remotePictureModel(for: nil))
    }

    func testEveryErrorHasASentence() {
        XCTAssertEqual(LocalDiffusionError.unsupportedDevice("why").errorDescription, "why")
        XCTAssertTrue(LocalDiffusionError.notInstalled("X").errorDescription?.contains("X") == true)
        XCTAssertTrue(LocalDiffusionError.pipelineFailed("boom").errorDescription?.contains("boom") == true)
        XCTAssertNotNil(LocalDiffusionError.noImage.errorDescription)
        XCTAssertNotNil(LocalDiffusionError.cancelled.errorDescription)
        XCTAssertTrue(LocalDiffusionError.leftTheScreen.errorDescription?.contains("left the screen") == true)
    }

    func testThePNGWriterRoundTripsAPicture() throws {
        let stub = try UITestPictureStub.solid(size: 8)
        XCTAssertEqual(stub.width, 8)
        XCTAssertEqual(stub.height, 8)
        let data = try XCTUnwrap(LocalDiffusion.pngData(stub))
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "a PNG signature")
        let back = try XCTUnwrap(PhotoLoader.image(from: data))
        XCTAssertEqual(back.width, 8)
        let pixels = try XCTUnwrap(FrameBytes.rgba(from: back))
        XCTAssertEqual(Array(pixels.prefix(3)), [220, 120, 160], "the stand-in is a flat colour")
    }
}
