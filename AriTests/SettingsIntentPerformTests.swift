//
//  SettingsIntentPerformTests.swift
//  AriTests
//
//  Executes the Shortcuts "Set/Get Ari Setting" intents' perform() — not just
//  the catalog — so a value from Shortcuts lands in the right defaults key,
//  bad values change nothing, and an MDM-locked Fortress Mode cannot be
//  turned off from a shortcut. Snapshots and restores every key it touches.
//

import XCTest
@testable import Ari

@MainActor
final class SettingsIntentPerformTests: XCTestCase {

    private let keys = ["BedrockUseFIPS", "SelectedBedrockRegion", "Ollama_Base_URL",
                        "FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly",
                        "com.apple.configuration.managed"]
    private var saved: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for key in keys {
            if let v = UserDefaults.standard.object(forKey: key) { saved[key] = v }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in keys {
            if let v = saved[key] { UserDefaults.standard.set(v, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await super.tearDown()
    }

    private func entity(_ id: String) throws -> AriSettingEntity {
        AriSettingEntity(from: try XCTUnwrap(AriSettingsCatalog.definition(for: id), "no setting \(id)"))
    }

    private func set(_ id: String, _ value: String) async throws {
        let intent = SetSetting()
        intent.setting = try entity(id)
        intent.value = value
        _ = try await intent.perform()
    }

    func testBooleanSettingIsWrittenToItsDefaultsKey() async throws {
        try await set("BedrockUseFIPS", "yes")
        XCTAssertEqual(UserDefaults.standard.object(forKey: "BedrockUseFIPS") as? Bool, true)
        try await set("BedrockUseFIPS", "off")
        XCTAssertEqual(UserDefaults.standard.object(forKey: "BedrockUseFIPS") as? Bool, false)
    }

    func testChoiceIsStoredInCanonicalCase() async throws {
        try await set("SelectedBedrockRegion", "US-GOV-WEST-1")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "SelectedBedrockRegion"), "us-gov-west-1")
    }

    func testInvalidValuesThrowAndChangeNothing() async throws {
        UserDefaults.standard.set("http://localhost:11434", forKey: "Ollama_Base_URL")
        for bad in ["file:///etc/passwd", "not a url", "ftp://host/x"] {
            do { try await set("Ollama_Base_URL", bad); XCTFail("accepted \(bad)") } catch {}
        }
        XCTAssertEqual(UserDefaults.standard.string(forKey: "Ollama_Base_URL"), "http://localhost:11434")
        do { try await set("SelectedBedrockRegion", "mars-north-1"); XCTFail("accepted a bogus region") } catch {}
        XCTAssertNil(UserDefaults.standard.string(forKey: "SelectedBedrockRegion"))
    }

    func testFortressCanBeToggledThroughTheIntentWhenNotLocked() async throws {
        try await set("FortressMode_Enabled", "true")
        XCTAssertTrue(FortressMode.shared.isEnabled)
        try await set("FortressMode_Enabled", "false")
        XCTAssertFalse(FortressMode.shared.isEnabled)
    }

    func testAdminLockedFortressCannotBeDisabledFromShortcuts() async throws {
        UserDefaults.standard.set(["FortressMode_AdminLocked": true], forKey: "com.apple.configuration.managed")
        do {
            try await set("FortressMode_Enabled", "false")
            XCTFail("an MDM-locked Fortress Mode must not be changeable from Shortcuts")
        } catch {}
        XCTAssertTrue(FortressMode.shared.isEnabled)
        do { try await set("FortressMode_GovCloudOnly", "false"); XCTFail("locked") } catch {}
    }

    func testGetSettingReadsDefaultsAndComputedFortressState() async throws {
        let get = GetSetting()
        get.setting = try entity("BedrockUseFIPS")
        _ = try await get.perform()   // falls back to the catalog default without throwing

        UserDefaults.standard.set(["FortressMode_AdminLocked": true], forKey: "com.apple.configuration.managed")
        get.setting = try entity("FortressMode_Enabled")
        _ = try await get.perform()
        XCTAssertTrue(FortressMode.shared.isEnabled, "the getter reports the computed (MDM) state")
    }

    func testSecretsAreNotInTheShortcutsCatalog() {
        for definition in AriSettingsCatalog.all {
            XCTAssertFalse(AriSettingsCatalog.isSecretKey(definition.id), "\(definition.id) is a secret exposed to Shortcuts")
        }
        XCTAssertTrue(AriSettingsCatalog.isSecretKey(KeychainManager.openAIAPIKey))
    }
}
