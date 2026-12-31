//
//  FortressAndPolicyTests.swift
//  AriTests
//
//  Fortress Mode policy (which providers and Bedrock regions survive, the MDM
//  lock, GovCloud-only), and the App Store rating prompt's thresholds. Every
//  test snapshots and restores the UserDefaults keys it touches.
//

import XCTest
@testable import Ari

/// Saves the listed defaults keys on init and puts them back on restore().
private struct DefaultsSnapshot {
    private let values: [String: Any?]
    init(_ keys: [String]) {
        values = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
    }
    func restore() {
        for (key, value) in values {
            if let value { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }
}

final class FortressModePolicyTests: XCTestCase {

    private var snapshot: DefaultsSnapshot!
    private let fortress = FortressMode.shared
    private let managedKey = "com.apple.configuration.managed"

    override func setUp() {
        super.setUp()
        snapshot = DefaultsSnapshot(["FortressMode_Enabled", "FortressMode_AdminLocked",
                                     "FortressMode_GovCloudOnly", managedKey])
        for key in ["FortressMode_Enabled", "FortressMode_AdminLocked", "FortressMode_GovCloudOnly", managedKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        snapshot.restore()
        super.tearDown()
    }

    private let thirdParty: [ModelProvider] = [.openai, .anthropic, .grok, .gemini, .claudeAgent]
    private let selfHosted: [ModelProvider] = [.local, .appleIntelligence, .ollama, .drawThings, .bedrock]

    // MARK: The client itself refuses

    func testTheClientRefusesEveryCloudProviderWhileOn() {
        fortress.setEnabled(true)
        for p in thirdParty { XCTAssertThrowsError(try CloudModelClient.checkFortress(p), "\(p)") }
        for p in selfHosted { XCTAssertNoThrow(try CloudModelClient.checkFortress(p), "\(p)") }
        fortress.setEnabled(false)
        for p in ModelProvider.allCases { XCTAssertNoThrow(try CloudModelClient.checkFortress(p), "\(p)") }
    }

    /// Film Studio and Photo Studio: no request is made, so the refusal is the only thing that can come back.
    func testPicturesAndFilmsAreRefusedWhileLockedByAnAdministrator() async {
        UserDefaults.standard.set(true, forKey: "FortressMode_AdminLocked")
        let client = CloudModelClient()
        for p in [ModelProvider.openai, .grok, .gemini] {
            let url = await client.generateImage(from: "a tree", apiKey: "not-a-key", provider: p)
            XCTAssertNil(url)
            XCTAssertEqual(client.lastImageGenerationError, fortress.blockedMessage(for: p))
        }
        func refused(_ work: () async throws -> Void) async -> Bool {
            do { try await work(); return false } catch { return "\(error)".contains("Fortress") || error.localizedDescription.contains("Fortress") }
        }
        let grok = await refused { _ = try await client.generateGrokVideoAndWait(prompt: "a tree", apiKey: "not-a-key") }
        let gemini = await refused { _ = try await client.generateGeminiVideoAndWait(prompt: "a tree", model: "veo", apiKey: "not-a-key") }
        let omni = await refused { _ = try await client.generateGeminiVideoAndWait(prompt: "a tree", model: "gemini-omni", apiKey: "not-a-key") }
        XCTAssertTrue(grok); XCTAssertTrue(gemini); XCTAssertTrue(omni)
        for engine in [PhotoInfillEngine.openAI, .grok, .gemini] {
            XCTAssertTrue(PhotoInfillResolver.unavailableReason(for: engine)?.contains("Fortress") == true, "\(engine)")
        }
    }

    func testVoiceStaysOnTheDeviceWhileOn() {
        XCTAssertFalse(VoiceManager.mayListen(onDevice: false, fortress: true))
        XCTAssertTrue(VoiceManager.mayListen(onDevice: true, fortress: true))
        XCTAssertTrue(VoiceManager.mayListen(onDevice: false, fortress: false))
    }

    func testOffAllowsEverything() {
        XCTAssertFalse(fortress.isEnabled)
        for p in ModelProvider.allCases { XCTAssertTrue(fortress.isProviderAllowed(p), "\(p)") }
        XCTAssertEqual(fortress.allowedBedrockRegions(), AWSBedrockRegion.allCases)
    }

    func testOnBlocksEveryThirdPartyCloudAndKeepsSelfHosted() {
        fortress.setEnabled(true)
        XCTAssertTrue(fortress.isEnabled)
        for p in thirdParty { XCTAssertFalse(fortress.isProviderAllowed(p), "\(p) must be blocked") }
        for p in selfHosted { XCTAssertTrue(fortress.isProviderAllowed(p), "\(p) must stay available") }
        XCTAssertTrue(FortressMode.allowedProviders.allSatisfy { !thirdParty.contains($0) })
        XCTAssertTrue(fortress.blockedMessage(for: .openai).contains("OpenAI is blocked"))
        XCTAssertTrue(fortress.blockedMessage(for: .openai).contains("Settings"))
    }

    func testClaudeAgentIsThirdPartyEvenThoughTheCLIIsLocal() {
        XCTAssertFalse(ModelProvider.claudeAgent.isPrivateProvider, "turns still reach Anthropic")
    }

    func testUserCanTurnItOffWhenNotLocked() {
        fortress.setEnabled(true)
        fortress.setEnabled(false)
        XCTAssertFalse(fortress.isEnabled)
    }

    func testMDMManagedLockForcesItOnAndCannotBeDisabled() {
        UserDefaults.standard.set(["FortressMode_AdminLocked": true], forKey: managedKey)
        XCTAssertTrue(fortress.isAdminLocked)
        XCTAssertTrue(fortress.isEnabled, "an admin lock enables Fortress Mode even if the user never did")

        fortress.setEnabled(false)
        XCTAssertTrue(fortress.isEnabled, "the user must not be able to disable an MDM-locked Fortress Mode")
        XCTAssertNotEqual(UserDefaults.standard.object(forKey: "FortressMode_Enabled") as? Bool, false,
                          "a locked setter must not even record the attempt")
        XCTAssertFalse(fortress.isProviderAllowed(.anthropic))
        XCTAssertTrue(fortress.blockedMessage(for: .anthropic).contains("admin-enforced"))
    }

    func testManagedConfigurationWinsOverLocalDefaults() {
        UserDefaults.standard.set(true, forKey: "FortressMode_AdminLocked")
        UserDefaults.standard.set(["FortressMode_AdminLocked": false], forKey: managedKey)
        XCTAssertFalse(fortress.isAdminLocked, "the MDM payload is authoritative when present")
    }

    func testGovCloudOnlyRestrictsBedrockRegionsOnlyWhileFortressIsOn() {
        fortress.setGovCloudOnly(true)
        XCTAssertTrue(fortress.isRegionAllowed(.usEast1), "GovCloud-only means nothing while Fortress is off")

        fortress.setEnabled(true)
        XCTAssertFalse(fortress.isRegionAllowed(.usEast1))
        XCTAssertFalse(fortress.isRegionAllowed(.euCentral1))
        XCTAssertTrue(fortress.isRegionAllowed(.usGovWest1))
        XCTAssertEqual(Set(fortress.allowedBedrockRegions()), [.usGovWest1, .usGovEast1])
    }

    func testMDMGovCloudOnlyCannotBeRelaxedByTheUser() {
        UserDefaults.standard.set(["FortressMode_AdminLocked": true, "FortressMode_GovCloudOnly": true], forKey: managedKey)
        fortress.setGovCloudOnly(false)
        XCTAssertTrue(fortress.isGovCloudOnly)
        XCTAssertFalse(fortress.isRegionAllowed(.usWest2))
    }
}

final class AppStoreRatingPolicyTests: XCTestCase {

    private var snapshot: DefaultsSnapshot!
    private let keys = ["AppStoreRating_FirstLaunchDate", "AppStoreRating_LaunchCount",
                        "AppStoreRating_SignificantActionCount", "AppStoreRating_HasRequestedReview",
                        "AppStoreRating_LastReviewRequestDate"]
    private let manager = AppStoreRatingManager.shared

    override func setUp() {
        super.setUp()
        snapshot = DefaultsSnapshot(keys)
        manager.resetForTesting()
    }

    override func tearDown() {
        snapshot.restore()
        super.tearDown()
    }

    private func set(launches: Int, actions: Int, firstLaunchDaysAgo: Double) {
        UserDefaults.standard.set(launches, forKey: "AppStoreRating_LaunchCount")
        UserDefaults.standard.set(actions, forKey: "AppStoreRating_SignificantActionCount")
        UserDefaults.standard.set(Date().addingTimeInterval(-firstLaunchDaysAgo * 86_400), forKey: "AppStoreRating_FirstLaunchDate")
    }

    func testAsksOnlyOnceEveryThresholdIsMet() {
        set(launches: 10, actions: 3, firstLaunchDaysAgo: 8)
        XCTAssertTrue(manager.shouldRequestReview())
    }

    func testEachThresholdIsRequired() {
        set(launches: 9, actions: 3, firstLaunchDaysAgo: 8)
        XCTAssertFalse(manager.shouldRequestReview(), "launches")
        set(launches: 10, actions: 2, firstLaunchDaysAgo: 8)
        XCTAssertFalse(manager.shouldRequestReview(), "significant actions")
        set(launches: 10, actions: 3, firstLaunchDaysAgo: 6)
        XCTAssertFalse(manager.shouldRequestReview(), "days since first launch")
    }

    func testCooldownIs120DaysNotForever() {
        set(launches: 50, actions: 50, firstLaunchDaysAgo: 400)
        UserDefaults.standard.set(Date().addingTimeInterval(-119 * 86_400), forKey: "AppStoreRating_LastReviewRequestDate")
        XCTAssertFalse(manager.shouldRequestReview())
        UserDefaults.standard.set(Date().addingTimeInterval(-121 * 86_400), forKey: "AppStoreRating_LastReviewRequestDate")
        XCTAssertTrue(manager.shouldRequestReview(), "a prior request must not block the prompt forever")
    }

    func testLegacyAskedFlagSeedsTheCooldownInsteadOfBlockingForever() {
        set(launches: 50, actions: 50, firstLaunchDaysAgo: 400)
        UserDefaults.standard.set(true, forKey: "AppStoreRating_HasRequestedReview")
        XCTAssertFalse(manager.shouldRequestReview())
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "AppStoreRating_LastReviewRequestDate") as? Date,
                        "a dated cooldown starts so the legacy flag eventually expires")
    }

    func testCountersIncrement() {
        manager.incrementLaunchCount()
        manager.incrementLaunchCount()
        manager.incrementSignificantActionCount()
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "AppStoreRating_LaunchCount"), 2)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "AppStoreRating_SignificantActionCount"), 1)
    }
}
