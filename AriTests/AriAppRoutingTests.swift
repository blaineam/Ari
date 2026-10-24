//
//  AriAppRoutingTests.swift
//  AriTests
//
//  The parts of app launch and deep-linking that are decisions rather than UI:
//  which ari:// URLs mean what, which stored model names get rewritten at
//  launch, when the one-time Apple Intelligence default applies, and the
//  tracker that lets the Mac app stop inference before it quits.
//

import XCTest
@testable import Ari

final class AriURLRouteTests: XCTestCase {

    private func route(_ string: String) -> AriURLRoute? { AriURLRoute(URL(string: string)!) }

    func testLookAndCameraBothOpenTheCamera() {
        XCTAssertEqual(route("ari://look"), .lookAtSomething)
        XCTAssertEqual(route("ari://camera"), .lookAtSomething)
    }

    func testPhotoStudioHandoffRoute() {
        XCTAssertEqual(route("ari://photo-studio?handoff=abc"), .photoStudioHandoff)
    }

    func testOtherSchemesAndDestinationsAreIgnored() {
        XCTAssertNil(route("https://look"))
        XCTAssertNil(route("mispeaks://look"))
        XCTAssertNil(route("ari://settings"))
        XCTAssertNil(route("ari://"))
    }

    func testPathStyleURLWithoutHostStillRoutes() {
        // ari:/look has no host; the destination is read from the path.
        XCTAssertEqual(route("ari:/look"), .lookAtSomething)
        XCTAssertEqual(route("ari:///photo-studio"), .photoStudioHandoff)
    }

    func testCodeSessionFolderRoute() {
        XCTAssertEqual(route("ari://code-session?folder=/Volumes/Enter%20Space/NAS/site"), .codeSessionFolder)
        XCTAssertEqual(route("ari:///code-session"), .codeSessionFolder)
    }

    func testFolderURLAcceptsFileURLsAndAbsolutePaths() {
        // What Enter Space sends: a percent-encoded file URL.
        let encoded = "file:///Volumes/Enter%20Space/NAS/my%20site/"
        XCTAssertEqual(AriURLRoute.folderURL(in: URL(string: "ari://code-session?folder=\(encoded)")!)?.path,
                       "/Volumes/Enter Space/NAS/my site")
        // A bare absolute path, as typed into a shell.
        XCTAssertEqual(AriURLRoute.folderURL(in: URL(string: "ari://code-session?folder=/Users/me/project")!)?.path,
                       "/Users/me/project")
        // Percent-encoded path.
        XCTAssertEqual(AriURLRoute.folderURL(in: URL(string: "ari://code-session?folder=/Users/me/a%20b")!)?.path,
                       "/Users/me/a b")
        // The result is always a directory file URL.
        let url = AriURLRoute.folderURL(in: URL(string: "ari://code-session?folder=/Users/me/project")!)
        XCTAssertEqual(url?.isFileURL, true)
        XCTAssertEqual(url?.hasDirectoryPath, true)
    }

    func testFolderURLRejectsEverythingThatIsNotALocalFolder() {
        func folder(_ s: String) -> URL? { AriURLRoute.folderURL(in: URL(string: s)!) }
        XCTAssertNil(folder("ari://code-session"), "no folder item")
        XCTAssertNil(folder("ari://code-session?folder="), "empty")
        XCTAssertNil(folder("ari://code-session?folder=relative/path"), "relative")
        XCTAssertNil(folder("ari://code-session?folder=https://example.com/x"), "not a file URL")
        XCTAssertNil(folder("ari://code-session?folder=ftp://host/x"), "not a file URL")
        XCTAssertNil(folder("ari://code-session?other=/x"), "wrong item name")
    }

    func testHandoffIDIsReadFromTheQuery() {
        XCTAssertEqual(AriURLRoute.handoffID(in: URL(string: "ari://photo-studio?handoff=ID-123&x=1")!), "ID-123")
        XCTAssertNil(AriURLRoute.handoffID(in: URL(string: "ari://photo-studio")!))
        XCTAssertNil(AriURLRoute.handoffID(in: URL(string: "ari://photo-studio?other=1")!))
    }
}

final class AriLaunchMigrationTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "test.launch.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testRetiredGemmaNamesAreRewrittenInBothSlots() {
        defaults.set("gemma-3-4b-it-qat-4bit", forKey: "SelectedLocalModel")
        defaults.set("gemma-3-4b-it-4bit", forKey: "AppIntentsModel")
        AriLaunchMigrations.renameLegacyModels(in: defaults)
        XCTAssertEqual(defaults.string(forKey: "SelectedLocalModel"), "gemma-4-e2b-it-4bit")
        XCTAssertEqual(defaults.string(forKey: "AppIntentsModel"), "gemma-4-e2b-it-4bit")
    }

    func testCurrentAndUnrelatedModelsAreLeftAlone() {
        defaults.set("some-other-model", forKey: "SelectedLocalModel")
        AriLaunchMigrations.renameLegacyModels(in: defaults)
        XCTAssertEqual(defaults.string(forKey: "SelectedLocalModel"), "some-other-model")
        XCTAssertNil(defaults.string(forKey: "AppIntentsModel"), "an unset slot must stay unset, not be filled in")
    }

    func testAppleIntelligenceDefaultAppliesOnlyToUndecidedOrModelessLocalUsers() {
        let f = AriLaunchMigrations.shouldDefaultToAppleIntelligence
        XCTAssertTrue(f(false, false, false), "fresh install that never chose")
        XCTAssertTrue(f(false, true, true), "never chose, whatever else")
        XCTAssertTrue(f(true, true, false), "on the local backend with nothing downloaded")
        XCTAssertFalse(f(true, true, true), "has a local model on disk")
        XCTAssertFalse(f(true, false, false), "deliberately chose a cloud provider")
        XCTAssertFalse(f(true, false, true))
    }
}

@MainActor
final class ActiveBotTrackerTests: XCTestCase {

    private func makeBot() -> Bot { Bot(nil, false, nil, false) }

    func testActiveBotIsTheMostRecentlyCreatedLiveOne() {
        let first = makeBot()
        let second = makeBot()
        XCTAssertTrue(ActiveBotTracker.shared.activeBot === second)
        _ = first
    }

    func testSettingActiveBotRegistersIt() {
        let bot = makeBot()
        let other = makeBot()
        XCTAssertTrue(ActiveBotTracker.shared.activeBot === other)
        ActiveBotTracker.shared.activeBot = bot
        XCTAssertTrue(ActiveBotTracker.shared.activeBot === bot)
        ActiveBotTracker.shared.activeBot = nil     // nil is ignored, not a reset
        XCTAssertTrue(ActiveBotTracker.shared.activeBot === bot)
    }

    func testWorkingBotIsReportedAsInference() {
        let bot = makeBot()
        bot.working = true
        XCTAssertTrue(ActiveBotTracker.shared.isAnyBotWorking)
        bot.working = false
        XCTAssertFalse(ActiveBotTracker.shared.isAnyBotWorking)
    }

    func testLocalModelFlagIsSticky() {
        ActiveBotTracker.shared.markLocalModelLoaded()
        XCTAssertTrue(ActiveBotTracker.shared.hasEverLoadedLocalModel)
        ActiveBotTracker.shared.stopAndCleanupAll()
        XCTAssertTrue(ActiveBotTracker.shared.hasEverLoadedLocalModel,
                      "termination checks this AFTER cleanup has released the models")
    }

    func testStopAndCleanupAllStopsAndClearsEveryBot() {
        let a = makeBot(), b = makeBot()
        a.history = [Ari.Chat(role: .user, content: "hello")]
        b.history = [Ari.Chat(role: .user, content: "world")]
        ActiveBotTracker.shared.stopAndCleanupAll()
        XCTAssertTrue(a.history.isEmpty)
        XCTAssertTrue(b.history.isEmpty)
    }

    func testRemoteSignalServicesAreSkippedInATestHostAndStaySkipped() async {
        // Touching CloudKit from a test host traps the process; reaching the line after
        // these awaits is the assertion.
        await AriApp.startRemoteSignalServices()
        await AriApp.startRemoteSignalServices()
    }
}
