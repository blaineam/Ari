//
//  LumaRecipeBridgeTests.swift
//  AriTests
//
//  Ari's half of "describe a look, Luma applies it": the model's answer is
//  read out of whatever it wrapped it in, checked against Luma's ranges
//  with Luma's own wording, and sent as the URL Luma documents. No model is
//  called here — `write(look:model:)` is the one thing that needs a network
//  and is exercised end to end by hand.
//

import XCTest
@testable import Ari

final class LumaRecipeBridgeTests: XCTestCase {

    private let moody = #"{"name":"Moody Film","exposure":-0.1,"contrast":0.25,"grain":0.3,"splitToning":{"shadowHue":210,"shadowStrength":0.25},"curves":{"master":[0.04,0.25,0.5,0.75,0.97]},"colorMixer":{"blue":{"saturation":-0.3}}}"#

    func testExtractJSON_tolerantOfFencesAndProse() {
        XCTAssertEqual(LumaRecipeBridge.extractJSON(from: "Here you go:\n```json\n{\"exposure\": 0.1}\n```\nEnjoy."), "{\"exposure\": 0.1}")
        XCTAssertEqual(LumaRecipeBridge.extractJSON(from: moody), moody)
        XCTAssertNil(LumaRecipeBridge.extractJSON(from: "I can't help with that."))
        XCTAssertNil(LumaRecipeBridge.extractJSON(from: "} {"))
    }

    func testValidate_acceptsTheDocumentedShape_andCompacts() throws {
        let recipe = try LumaRecipeBridge.validate(moody)
        XCTAssertEqual(recipe.name, "Moody Film")
        XCTAssertEqual(recipe.fieldCount, 6, "exposure, contrast, grain, split toning, master curve, blue band")
        XCTAssertFalse(recipe.json.contains("\n"))
        XCTAssertTrue(recipe.json.hasPrefix("{\"colorMixer\""), "keys sorted, so the URL is stable")
        _ = try LumaRecipeBridge.validate(#"{"base": {"warmth": 0.2}, "geometry": {}}"#)
        _ = try LumaRecipeBridge.validate(#"{"blackAndWhite": true, "colorMixer": {"bands": [{"hue":0,"saturation":0.2,"luminance":0},{},{},{},{},{},{},{}]}}"#)
    }

    func testValidate_refusalsReadLikeLumas() {
        func refusal(_ json: String) -> LumaRecipeBridge.RecipeError? {
            do { _ = try LumaRecipeBridge.validate(json); return nil } catch { return error as? LumaRecipeBridge.RecipeError }
        }
        XCTAssertEqual(refusal(#"{"contrast": 1.4}"#), .outOfRange(field: "contrast", value: 1.4, range: "-1…1"))
        XCTAssertEqual(refusal(#"{"contrast": 1.4}"#)?.errorDescription, "contrast is 1.4, outside its range of -1…1.")
        XCTAssertEqual(refusal(#"{"grain": -0.2}"#), .outOfRange(field: "grain", value: -0.2, range: "0…1"))
        XCTAssertEqual(refusal(#"{"splitToning": {"shadowHue": 400, "shadowStrength": 0.2}}"#),
                       .outOfRange(field: "splitToning.shadowHue", value: 400, range: "0…360"))
        XCTAssertEqual(refusal(#"{"curves": {"master": [0, 0.25, 0.5, 0.75, 1.5]}}"#),
                       .outOfRange(field: "curves.master", value: 1.5, range: "0…1"))
        XCTAssertEqual(refusal(#"{"curves": {"master": [0, 1]}}"#), .wrongCount(field: "curves.master", expected: 5, actual: 2))
        XCTAssertEqual(refusal(#"{"temperature": 0.3, "exposure": 0.1}"#), .unknownKeys(["temperature"]))
        XCTAssertEqual(refusal(#"{"colorMixer": {"teal": {"hue": 0.1}}}"#), .unknownKeys(["colorMixer.teal"]))
        XCTAssertEqual(refusal(#"{"exposure": "bright"}"#), .wrongType(field: "exposure", expected: "a number"))
        XCTAssertEqual(refusal(#"{"blackAndWhite": 1}"#), .wrongType(field: "blackAndWhite", expected: "true or false"))
        XCTAssertEqual(refusal(#"{"intensity": 140, "contrast": 0.1}"#), .outOfRange(field: "intensity", value: 140, range: "0…100"))
        XCTAssertEqual(refusal("{}"), .nothingToApply)
        XCTAssertEqual(refusal(#"{"exposure": 0, "name": "Nothing"}"#), .nothingToApply)
        XCTAssertEqual(refusal("not json"), .notJSON)
        XCTAssertEqual(refusal("[1]"), .notAnObject)
    }

    func testURL_isLumasDoor() throws {
        let recipe = try LumaRecipeBridge.validate(#"{"name": "Golden Hour", "warmth": 0.3}"#)
        let url = try XCTUnwrap(LumaRecipeBridge.url(for: recipe, intensity: 80))
        XCTAssertEqual(url.scheme, "luma")
        XCTAssertEqual(url.host(), "apply-recipe")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first(where: { $0.name == "recipe" })?.value, recipe.json)
        XCTAssertEqual(items.first(where: { $0.name == "intensity" })?.value, "80")
        XCTAssertEqual(items.first(where: { $0.name == "name" })?.value, "Golden Hour")
        XCTAssertEqual(items.first(where: { $0.name == "source" })?.value, "Ari")

        let renamed = try XCTUnwrap(LumaRecipeBridge.url(for: recipe, name: "Mine"))
        XCTAssertTrue(renamed.absoluteString.contains("name=Mine"))
        XCTAssertFalse(renamed.absoluteString.contains("intensity="))
        XCTAssertFalse(renamed.absoluteString.contains("preset="))
        let kept = try XCTUnwrap(LumaRecipeBridge.url(for: recipe, keepAsPreset: true))
        XCTAssertTrue(kept.absoluteString.hasSuffix("&preset=1"))
    }

    func testPrompt_carriesTheSchemaAndTheRefusal() {
        let first = LumaRecipeBridge.prompt(for: "  moody film  ")
        XCTAssertTrue(first.hasPrefix(LumaRecipeBridge.schemaPrompt))
        XCTAssertTrue(first.hasSuffix("The look: moody film"))
        XCTAssertTrue(first.contains("You do not see the photo"))
        let retry = LumaRecipeBridge.prompt(for: "moody film", refusal: "contrast is 1.4, outside its range of -1…1.")
        XCTAssertTrue(retry.contains("refused: contrast is 1.4"))
    }

    func testLumaLookRoute() {
        XCTAssertEqual(AriURLRoute(URL(string: "ari://luma-look?look=moody%20film")!), .lumaLook)
        let parsed = AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=moody%20film&name=Moody&intensity=70&preset=1")!)
        XCTAssertEqual(parsed?.look, "moody film")
        XCTAssertEqual(parsed?.name, "Moody")
        XCTAssertEqual(parsed?.intensity, 70)
        XCTAssertEqual(parsed?.keepAsPreset, true)
        XCTAssertEqual(AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=x")!)?.keepAsPreset, false)
        XCTAssertNil(AriURLRoute.lumaLook(in: URL(string: "ari://luma-look?look=%20")!))
        XCTAssertNil(AriURLRoute.lumaLook(in: URL(string: "ari://luma-look")!))
    }
}
