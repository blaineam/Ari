//
//  DrawThingsRequestBuildingTests.swift
//  AriTests
//
//  How the app's Draw Things settings become a generation request: a model the
//  server reported is driven by its published profile (so a video model never
//  inherits a still model's sampler and resolution), the Advanced switch hands
//  control back to the pickers, and image input defaults to a strength that
//  doesn't throw the attached picture away. Settings live in UserDefaults and
//  the catalog cache; both are saved and restored.
//

import XCTest
@testable import Ari

final class DrawThingsRequestBuildingTests: XCTestCase {

    private static let keys = [
        "SelectedDrawThingsModel", "DrawThings_Catalog", "DrawThings_AdvancedSettings", "DrawThings_NegativePrompt",
        "DrawThings_Aspect", "DrawThings_Seed", "DrawThings_LoRAs", "DrawThings_NumFrames", "DrawThings_FPS",
        "DrawThings_Steps", "DrawThings_GuidanceScale", "DrawThings_Width", "DrawThings_Height",
        "DrawThings_Sampler", "DrawThings_ClipSkip", "DrawThings_Strength", "DrawThings_Shift",
    ]
    private var saved: [String: Any] = [:]
    private let defaults = UserDefaults.standard

    override func setUp() {
        super.setUp()
        for key in Self.keys {
            if let value = defaults.object(forKey: key) { saved[key] = value }
            defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in Self.keys {
            if let value = saved[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    private func install(_ models: [DrawThingsModel]) throws {
        var catalog = DrawThingsCatalog()
        catalog.models = models
        defaults.set(try JSONEncoder().encode(catalog), forKey: "DrawThings_Catalog")
    }

    private let sdxl = DrawThingsModel(file: "juggernaut_xl_q8p.ckpt", name: "Juggernaut XL", version: "sdxl_base_v0.9",
                                       defaultScale: 16, modifier: nil)
    private let wan5b = DrawThingsModel(file: "wan_v2.2_5b_ti2v_q8p.ckpt", name: "Wan 5B", version: "wan_v2.2_5b",
                                        defaultScale: nil, modifier: nil)
    private let wanHigh = DrawThingsModel(file: "wan_v2.2_a14b_hne_t2v_q8p.ckpt", name: "Wan A14B high", version: "wan_v2.2_a14b",
                                          defaultScale: nil, modifier: nil)
    private let wanLow = DrawThingsModel(file: "wan_v2.2_a14b_lne_t2v_q8p.ckpt", name: "Wan A14B low", version: "wan_v2.2_a14b",
                                         defaultScale: nil, modifier: nil)

    private let picture = Data([0x89, 0x50, 0x4E, 0x47])

    // MARK: - Pickers in charge (no recognised profile, or Advanced on)

    func testWithNoCatalogTheSelectionIsSentAsTheModelFileAndPickersFillTheRest() {
        defaults.set("some_model.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set("blurry", forKey: "DrawThings_NegativePrompt")
        defaults.set(30, forKey: "DrawThings_Steps")
        defaults.set(5.5, forKey: "DrawThings_GuidanceScale")
        defaults.set(768, forKey: "DrawThings_Width")
        defaults.set(512, forKey: "DrawThings_Height")
        defaults.set(2, forKey: "DrawThings_ClipSkip")
        defaults.set(42, forKey: "DrawThings_Seed")

        let request = CloudModelClient.drawThingsRequest(prompt: "an owl")

        XCTAssertEqual(request.prompt, "an owl")
        XCTAssertEqual(request.modelFile, "some_model.ckpt")
        XCTAssertEqual(request.negativePrompt, "blurry")
        XCTAssertEqual(request.steps, 30)
        XCTAssertEqual(request.guidanceScale, 5.5)
        XCTAssertEqual(request.width, 768)
        XCTAssertEqual(request.height, 512)
        XCTAssertEqual(request.seed, 42)
        XCTAssertNil(request.inputImage)
        XCTAssertEqual(request.strength, 1.0, "no input image: the dial is irrelevant and left at the server default")
    }

    func testASeedOfMinusOneMeansRandomAndSendsNone() {
        defaults.set(-1, forKey: "DrawThings_Seed")
        XCTAssertNil(CloudModelClient.drawThingsRequest(prompt: "p").seed)
    }

    func testAnExplicitModelArgumentWinsOverTheStoredSelection() {
        defaults.set("stored.ckpt", forKey: "SelectedDrawThingsModel")
        XCTAssertEqual(CloudModelClient.drawThingsRequest(prompt: "p", model: "explicit.ckpt").modelFile, "explicit.ckpt")
    }

    func testAKnownModelUsesItsNativeResolutionAndTheServersFileName() throws {
        try install([sdxl])
        defaults.set(true, forKey: "DrawThings_AdvancedSettings")
        defaults.set("Juggernaut XL", forKey: "SelectedDrawThingsModel")   // an older build stored the display name

        let request = CloudModelClient.drawThingsRequest(prompt: "p")

        XCTAssertEqual(request.modelFile, "juggernaut_xl_q8p.ckpt", "the server always receives a file name")
        XCTAssertEqual(request.width, 1024)
        XCTAssertEqual(request.height, 1024)
    }

    func testAnAttachedPictureDefaultsToAStrengthThatKeepsIt() {
        let request = CloudModelClient.drawThingsRequest(prompt: "p", inputImage: picture)
        XCTAssertEqual(request.strength, 0.7, "1.0 would discard the attached image entirely")
        XCTAssertEqual(request.inputImage, picture)

        defaults.set(0.45, forKey: "DrawThings_Strength")
        XCTAssertEqual(CloudModelClient.drawThingsRequest(prompt: "p", inputImage: picture).strength, 0.45)
    }

    func testSamplerAndLoRAsFromTheSettingsAreCarriedThrough() throws {
        defaults.set(Int(SamplerType.eulera.rawValue), forKey: "DrawThings_Sampler")
        let loras = [DrawThingsLoRASelection(file: "detail_lora.ckpt", weight: 0.6)]
        defaults.set(try JSONEncoder().encode(loras), forKey: "DrawThings_LoRAs")

        let request = CloudModelClient.drawThingsRequest(prompt: "p")

        XCTAssertEqual(request.sampler, .eulera)
        XCTAssertEqual(request.loras.map(\.file), ["detail_lora.ckpt"])
    }

    func testAVideoModelUnderAdvancedSettingsStillGetsFlowMatchingDefaults() throws {
        try install([wan5b])
        defaults.set(true, forKey: "DrawThings_AdvancedSettings")
        defaults.set("wan_v2.2_5b_ti2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set(33, forKey: "DrawThings_NumFrames")
        defaults.set(Int(SamplerType.dpmpp2mkarras.rawValue), forKey: "DrawThings_Sampler")   // an image-side pick

        let request = CloudModelClient.drawThingsRequest(prompt: "a clip")

        XCTAssertEqual(request.numFrames, 33)
        XCTAssertEqual(request.framesPerSecond, 16)
        XCTAssertEqual(request.sampler, .euleratrailing, "a Karras sampler turns a clip into noise")
        XCTAssertEqual(request.shift, DrawThingsGenerationRequest.videoShift)
        XCTAssertEqual(request.resolutionDependentShift, false)

        defaults.set(7.0, forKey: "DrawThings_Shift")
        XCTAssertEqual(CloudModelClient.drawThingsRequest(prompt: "a clip").shift, 7)
    }

    func testAStillModelIgnoresTheFrameCount() throws {
        try install([sdxl])
        defaults.set(true, forKey: "DrawThings_AdvancedSettings")
        defaults.set("juggernaut_xl_q8p.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set(33, forKey: "DrawThings_NumFrames")
        XCTAssertNil(CloudModelClient.drawThingsRequest(prompt: "p").numFrames)
    }

    // MARK: - The model's own profile in charge

    func testARecognisedModelIsDrivenByItsProfileNotByWhateverThePickersHold() throws {
        try install([wan5b])
        defaults.set("wan_v2.2_5b_ti2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set(Int(SamplerType.dpmpp2mkarras.rawValue), forKey: "DrawThings_Sampler")
        defaults.set(8, forKey: "DrawThings_Steps")
        defaults.set(256, forKey: "DrawThings_Width")

        let request = CloudModelClient.drawThingsRequest(prompt: "a clip")

        XCTAssertEqual(request.sampler, .euleratrailing)
        XCTAssertEqual(request.steps, 20)
        XCTAssertEqual(request.width, 1280)
        XCTAssertEqual(request.height, 704)
        XCTAssertEqual(request.numFrames, 49, "the profile's default clip length")
        XCTAssertEqual(request.framesPerSecond, 24)
        XCTAssertEqual(request.modelFile, "wan_v2.2_5b_ti2v_q8p.ckpt")
    }

    func testAspectAndFrameCountAreSnappedToWhatTheModelAccepts() throws {
        try install([wan5b])
        defaults.set("wan_v2.2_5b_ti2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set("portrait", forKey: "DrawThings_Aspect")
        defaults.set(40, forKey: "DrawThings_NumFrames")
        defaults.set(12, forKey: "DrawThings_FPS")

        let request = CloudModelClient.drawThingsRequest(prompt: "p")

        XCTAssertEqual(request.width, 704)
        XCTAssertEqual(request.height, 1280)
        XCTAssertEqual(request.numFrames, 33, "40 is not 4n+1; the nearest valid length is used")
        XCTAssertEqual(request.framesPerSecond, 12)
    }

    func testImageToVideoUsesTheProfilesStrengthUnlessTheUserSetOne() throws {
        try install([wan5b])
        defaults.set("wan_v2.2_5b_ti2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")

        XCTAssertEqual(CloudModelClient.drawThingsRequest(prompt: "p", inputImage: picture).strength, 0.8)
        defaults.set(0.55, forKey: "DrawThings_Strength")
        XCTAssertEqual(CloudModelClient.drawThingsRequest(prompt: "p", inputImage: picture).strength, 0.55)
    }

    func testATwoExpertModelCarriesBothHalvesWhenTheServerHasThem() throws {
        try install([wanHigh, wanLow])
        defaults.set("wan_v2.2_a14b_hne_t2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")

        let both = CloudModelClient.drawThingsRequest(prompt: "p")
        XCTAssertEqual(both.refinerModelFile, "wan_v2.2_a14b_lne_t2v_q8p.ckpt")
        XCTAssertEqual(both.refinerStart, 0.5)
        XCTAssertEqual(both.stage2Steps, 10)

        try install([wanHigh])   // the low-noise half is missing
        XCTAssertNil(CloudModelClient.drawThingsRequest(prompt: "p").refinerModelFile,
                     "no pairing is invented for a file the server does not have")
    }

    func testStartFrameModelsGetTheirStartFrameGuidanceWhenAPictureIsAttached() throws {
        try install([wanHigh, wanLow])
        defaults.set("wan_v2.2_a14b_hne_t2v_q8p.ckpt", forKey: "SelectedDrawThingsModel")

        let request = CloudModelClient.drawThingsRequest(prompt: "p", inputImage: picture)

        XCTAssertEqual(request.startFrameGuidance, 1.0)
        XCTAssertEqual(request.strength, 1.0)
        XCTAssertEqual(request.inputImage, picture)
    }

    func testAnExplicitSeedAndLoRAsStillApplyUnderAProfile() throws {
        try install([sdxl])
        defaults.set("juggernaut_xl_q8p.ckpt", forKey: "SelectedDrawThingsModel")
        defaults.set(7, forKey: "DrawThings_Seed")
        defaults.set(try JSONEncoder().encode([DrawThingsLoRASelection(file: "a.ckpt", weight: 1)]), forKey: "DrawThings_LoRAs")

        let request = CloudModelClient.drawThingsRequest(prompt: "p")

        XCTAssertEqual(request.seed, 7)
        XCTAssertEqual(request.loras.count, 1)
        XCTAssertNil(request.numFrames, "a still model never gets frames")
    }
}
