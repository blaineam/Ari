//
//  ShellSettingsHostingTests.swift
//  AriTests
//
//  Settings, documentation and voice-picking screens hosted in a window, so
//  every category page, every documentation section and every endpoint card
//  builds its body from real stores (the keychain is in-memory under XCTest).
//

import XCTest
import SwiftUI
@testable import Ari

@MainActor
final class ShellSettingsHostingTests: XCTestCase {

    private static let defaultsKeys: [String] = [
        CustomEndpointRegistry.endpointsKey, CustomEndpointSettings.baseURLKey,
        CustomEndpointSettings.selectedModelKey, CustomEndpointSettings.labelKey,
        CustomEndpointSettings.nativeToolsKey, CustomEndpointSettings.cachedModelsKey,
        "HasMigratedSingleEndpoint", "FortressMode_Enabled", "Ollama_Base_URL",
    ]
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        savedDefaults = [:]
        for key in Self.defaultsKeys {
            if let value = UserDefaults.standard.object(forKey: key) { savedDefaults[key] = value }
        }
    }

    override func tearDown() async throws {
        for key in Self.defaultsKeys {
            if let value = savedDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        try await super.tearDown()
    }

    private func render<V: View>(_ view: V, dark: Bool = false) async throws -> ShellHostedView {
        let hosted = try ShellViewHost.host(view, dark: dark)
        await hosted.settle()
        return hosted
    }

    // MARK: - Documentation

    func testEveryDocumentationSectionRendersItsContent() async throws {
        for section in DocumentationView.DocSection.allCases {
            let hosted = try await render(NavigationView { SectionDetailView(section: section) })
            XCTAssertGreaterThan(hosted.contentExtent, 300, "\(section.rawValue) rendered almost nothing")
            hosted.tearDown()
        }
    }

    func testDocumentationIndexHasARowForEachSectionThePlatformOffers() async throws {
        let hosted = try await render(DocumentationView())
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 44 * CGFloat(DocumentationView.DocSection.availableSections.count) * 0.9,
                             "one row per section")
        #if os(iOS)
        XCTAssertFalse(DocumentationView.DocSection.availableSections.contains(.codeSession))
        XCTAssertFalse(DocumentationView.DocSection.availableSections.contains(.dragAndDrop))
        XCTAssertEqual(DocumentationView.DocSection.availableSections.count,
                       DocumentationView.DocSection.allCases.count - 2, "Mac-only sections are not listed on iOS")
        #endif
    }

    func testDocumentationBuildingBlocksRender() async throws {
        let blocks = VStack(alignment: .leading, spacing: 8) {
            FeatureRow(icon: "star", title: "Feature title", description: "Feature detail")
            CodeBlock(code: "ari://look")
            PermutationExample(text: "a red cat")
            NumberedStep(number: 3, text: "Third step")
            BulletPoint(text: "A bullet")
            InfoBox(text: "Heads up")
            UseCaseExample(title: "Use case", description: "Use case detail")
            ProviderSection(name: "Acme", models: ["m1", "m2"], description: "Provider detail")
        }
        let hosted = try await render(blocks)
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 50)
    }

    // MARK: - Settings hub and category pages

    func testSettingsHubHasARowForEveryCategory() async throws {
        let hosted = try await render(APISettingsViewiOS())
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 44 * CGFloat(SettingsCategory.allCases.count) * 0.9)
    }

    func testSettingsCategoryMetadataIsCompleteAndDistinct() {
        let cases = SettingsCategory.allCases
        XCTAssertEqual(Set(cases.map(\.id)).count, cases.count)
        XCTAssertEqual(Set(cases.map(\.icon)).count, cases.count, "each category gets its own icon")
        for category in cases {
            XCTAssertFalse(category.title.isEmpty)
            XCTAssertFalse(category.subtitle.isEmpty)
        }
    }

    func testEveryCategoryPageRendersInLightAndDark() async throws {
        for category in SettingsCategory.allCases {
            for dark in [false, true] {
                let hosted = try await render(APISettingsViewiOS(initialCategory: category), dark: dark)
                XCTAssertGreaterThan(hosted.contentExtent, 100, "\(category.title) (dark: \(dark)) is empty")
                hosted.tearDown()
            }
        }
    }

    func testCloudProvidersPageIsLongerThanTheDevicesPage() async throws {
        let cloud = try await render(APISettingsViewiOS(initialCategory: .cloudProviders))
        defer { cloud.tearDown() }
        let devices = try await render(APISettingsViewiOS(initialCategory: .devices))
        defer { devices.tearDown() }
        XCTAssertGreaterThan(cloud.contentExtent, devices.contentExtent,
                             "six providers each get a section; the device page has one")
    }

    func testSavedKeysAreLoadedAndOfferedForValidation() async throws {
        let keys = [KeychainManager.openAIAPIKey, KeychainManager.grokAPIKey, KeychainManager.anthropicAPIKey,
                    KeychainManager.geminiAPIKey, KeychainManager.bedrockAccessKeyID,
                    KeychainManager.bedrockSecretAccessKey, KeychainManager.bedrockSessionToken,
                    KeychainManager.bedrockAPIKey, KeychainManager.openAICompatibleAPIKey]
        let previous = keys.map { KeychainManager.shared.getString(forKey: $0) }
        defer {
            for (key, old) in zip(keys, previous) {
                if let old { KeychainManager.shared.setString(old, forKey: key) } else { KeychainManager.shared.delete(forKey: key) }
            }
            CustomEndpointSettings.invalidateAPIKeyCache()
        }
        for key in keys { KeychainManager.shared.delete(forKey: key) }
        let without = try await render(APISettingsViewiOS(initialCategory: .cloudProviders))
        let withoutExtent = without.contentExtent
        without.tearDown()

        for key in keys { KeychainManager.shared.setString("  sk-shell-\(key.count)  ", forKey: key) }
        let withKeys = try await render(APISettingsViewiOS(initialCategory: .cloudProviders))
        defer { withKeys.tearDown() }
        XCTAssertGreaterThan(withKeys.contentExtent, withoutExtent,
                             "a saved key adds its 'tap to validate' status row")
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey),
                       "sk-shell-\(KeychainManager.openAIAPIKey.count)",
                       "opening settings re-saves keys trimmed of surrounding whitespace")
    }

    func testPrivacyPageRendersWithFortressModeOnAndOff() async throws {
        for enabled in [true, false] {
            UserDefaults.standard.set(enabled, forKey: "FortressMode_Enabled")
            let hosted = try await render(APISettingsViewiOS(initialCategory: .privacy))
            XCTAssertGreaterThan(hosted.contentExtent, 100, "fortress \(enabled)")
            hosted.tearDown()
        }
    }

    func testSettingsStatusRowsRender() async throws {
        let hosted = try await render(VStack {
            AppleIntelligenceStatusRow()
            AppleIntelligenceSettingsSection()
            LocalInferenceAPISettingsSection()
        })
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 40)
    }

    // MARK: - Custom endpoints

    func testCustomEndpointsViewGrowsWithEachSavedEndpoint() async throws {
        CustomEndpointRegistry.endpoints = []
        UserDefaults.standard.removeObject(forKey: CustomEndpointSettings.baseURLKey)
        let empty = try await render(CustomEndpointsSettingsView())
        let emptyExtent = empty.contentExtent
        empty.tearDown()

        CustomEndpointRegistry.endpoints = [
            CustomEndpoint(id: "shell-lan", label: "Mac Studio", baseURL: "http://192.168.1.42:1234/v1",
                           cachedModels: ["qwen", "llama"]),
            CustomEndpoint(id: "shell-cloud", label: "", baseURL: "https://api.example.com/v1"),
            CustomEndpoint(id: "shell-empty", label: "", baseURL: ""),
        ]
        defer {
            for id in ["shell-lan", "shell-cloud", "shell-empty"] {
                CustomEndpointRegistry.invalidateAPIKeyCache(for: id)
            }
        }
        let three = try await render(CustomEndpointsSettingsView())
        defer { three.tearDown() }
        XCTAssertGreaterThan(three.contentExtent, emptyExtent + 300, "each endpoint is a card of fields")
        XCTAssertEqual(CustomEndpointRegistry.endpoints.map(\.id), ["shell-lan", "shell-cloud", "shell-empty"],
                       "viewing does not alter the saved list")
    }

    func testCustomEndpointsViewMigratesTheOldSingleEndpoint() async throws {
        CustomEndpointRegistry.endpoints = []
        UserDefaults.standard.set("http://localhost:1234/v1", forKey: CustomEndpointSettings.baseURLKey)
        UserDefaults.standard.set("Legacy", forKey: CustomEndpointSettings.labelKey)
        let hosted = try await render(CustomEndpointsSettingsView())
        defer { hosted.tearDown() }
        let migrated = CustomEndpointRegistry.endpoints
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated.first?.label, "Legacy")
        XCTAssertEqual(migrated.first?.baseURL, "http://localhost:1234/v1")
        CustomEndpointRegistry.endpoints.forEach { CustomEndpointRegistry.invalidateAPIKeyCache(for: $0.id) }
    }

    // MARK: - First-launch offer

    func testGemmaOnboardingOffersDownloadAndSkipWithoutSideEffects() async throws {
        var downloads = 0, skips = 0
        for appleIntelligence in [true, false] {
            let view = GemmaOnboardingView(
                recommended: (name: "gemma-4-e2b-it-4bit", repoID: "mlx-community/gemma-4-e2b-it-4bit", estimatedMB: 3500),
                appleIntelligenceAvailable: appleIntelligence,
                onDownload: { downloads += 1 }, onSkip: { skips += 1 })
            let hosted = try await render(view)
            XCTAssertGreaterThan(hosted.contentExtent, 100, "apple intelligence: \(appleIntelligence)")
            hosted.tearDown()
        }
        XCTAssertEqual(downloads + skips, 0, "showing the offer starts nothing")
    }

    // MARK: - Voice

    func testVoicePickerAndRelatedControlsRender() async throws {
        let picker = try await render(NavigationView { VoicePickerView() })
        XCTAssertGreaterThan(picker.contentExtent, 100)
        picker.tearDown()
        let row = try await render(MiSpeaksRow())
        XCTAssertGreaterThan(row.contentExtent, 5)
        row.tearDown()
        let control = try await render(NarrationVoiceControl())
        XCTAssertGreaterThan(control.contentExtent, 5)
        control.tearDown()
    }

    // MARK: - Passphrase management

    func testPassphraseManagementViewRenders() async throws {
        TestEncryptionKey.ensure()
        let hosted = try await render(PassphraseManagementView(authenticate: { true }))
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 100)
    }

    func testPassphraseManagementStaysLockedUntilTheDeviceAnswers() async throws {
        TestEncryptionKey.ensure()
        let locked = try await render(PassphraseManagementView(authenticate: { false }))
        defer { locked.tearDown() }
        let open = try await render(PassphraseManagementView(authenticate: { true }))
        defer { open.tearDown() }
        XCTAssertLessThan(locked.contentExtent, open.contentExtent, "a refused unlock shows none of the passphrases")
    }
}
