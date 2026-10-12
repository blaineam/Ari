//
//  MessageDemoDataTests.swift
//  AriTests
//
//  Message content sanitising on load (null bytes and control characters from a
//  corrupted file must not reach the UI, and a message must never come back
//  blank), media URL resolution for screenshot assets and video thumbnails, and
//  the canned demo conversations the App Store screenshot rig shows.
//

import XCTest
@testable import Ari

@MainActor
final class MessageDemoDataTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("msg-demo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
    }

    override func tearDownWithError() throws {
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Content sanitising on decode

    private func decode(_ content: Any?) throws -> Message {
        var json: [String: Any] = ["id": UUID().uuidString, "isCurrentUser": false]
        if let content { json["content"] = content }
        return try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testNullBytesAreRemovedAndControlCharactersAtTheEdgesAreTrimmed() throws {
        XCTAssertEqual(try decode("hel\u{0}lo wor\u{0}ld").content, "hello world")
        XCTAssertEqual(try decode("\u{7}\u{1}padded\u{7}").content, "padded")
    }

    func testWhitespaceAndNewlinesInsideContentSurvive() throws {
        XCTAssertEqual(try decode("line one\nline two\ttabbed").content, "line one\nline two\ttabbed")
    }

    func testContentThatSanitisesToNothingBecomesAVisiblePlaceholder() throws {
        XCTAssertEqual(try decode("\u{0}\u{0}").content, "[Content unavailable]")
        XCTAssertEqual(try decode("").content, "[Content unavailable]")
    }

    func testContentOfTheWrongTypeBecomesAPlaceholderInsteadOfFailingTheWholeConversation() throws {
        XCTAssertEqual(try decode(12345).content, "[Content could not be loaded]")
        XCTAssertEqual(try decode(nil).content, "[Content could not be loaded]")
    }

    // MARK: - Media URL resolution

    func testScreenshotAssetsResolveToTheirSchemeURLNotADocumentsPath() throws {
        var single = Message(content: "", isCurrentUser: true)
        single.userImageFilename = "\(ariScreenshotAssetScheme)://demo-barn-owl"
        XCTAssertEqual(single.getUserImageURLs(isPrivate: false)?.map(\.absoluteString), ["screenshot-asset://demo-barn-owl"])
        XCTAssertEqual(single.getUserImageURL(isPrivate: true)?.absoluteString, "screenshot-asset://demo-barn-owl",
                       "even a private flag cannot redirect a bundled demo asset to a private path")
    }

    func testUserImageURLsPickTheRightDirectoryForPrivacy() {
        var message = Message(content: "", isCurrentUser: true)
        message.userImageFilenames = ["a.jpg", "b.jpg"]
        XCTAssertEqual(message.getUserImageURLs(isPrivate: false)?.map { $0.deletingLastPathComponent().lastPathComponent },
                       ["UserImages", "UserImages"])
        XCTAssertEqual(message.getUserImageURLs(isPrivate: true)?.map(\.lastPathComponent), ["a.jpg", "b.jpg"])
        XCTAssertEqual(message.getUserImageURLs(isPrivate: true)?.first?.deletingLastPathComponent().lastPathComponent,
                       "PrivateUserImages")
        XCTAssertNil(Message(content: "", isCurrentUser: true).getUserImageURLs(isPrivate: false))
    }

    func testVideoThumbnailsLiveBesideVideosInTheMatchingPrivacyDirectory() {
        var message = Message(content: "", isCurrentUser: false)
        XCTAssertNil(message.getVideoThumbnailURL(isPrivate: false))
        message.videoThumbnailFilename = "thumb_1.webp"
        XCTAssertEqual(message.getVideoThumbnailURL(isPrivate: false)?.deletingLastPathComponent().lastPathComponent, "GeneratedVideos")
        XCTAssertEqual(message.getVideoThumbnailURL(isPrivate: true)?.deletingLastPathComponent().lastPathComponent, "PrivateGeneratedVideos")
        XCTAssertEqual(message.videoThumbnailURL?.lastPathComponent, "thumb_1.webp")
    }

    // MARK: - Screenshot automation

    func testTheSceneDefaultsToTheChatHome() {
        let configured = UserDefaults.standard.string(forKey: "AriScreenshotScene")
        let args = ProcessInfo.processInfo.arguments
        guard !args.contains("-AriScreenshotScene") else { return }
        XCTAssertEqual(AriScreenshotMode.scene, configured ?? "chat")
    }

    func testEveryDemoSceneClaimsAppleIntelligenceNeverTheOwnersRealModel() {
        for scene in ["chat", "image", "vision", "gallery", "something-else"] {
            let convo = AriDemoData.conversation(for: scene)
            XCTAssertEqual(convo.selectedProvider, .appleIntelligence, scene)
            XCTAssertEqual(convo.selectedModel, "Apple Intelligence", scene)
        }
    }

    func testTheImageSceneShowsAGeneratedBundledAsset() throws {
        let convo = AriDemoData.conversation(for: "image")
        XCTAssertEqual(convo.messages.count, 3)
        XCTAssertEqual(convo.messages.last?.imageFilename, "screenshot-asset://demo-owl-wizard")
        XCTAssertFalse(try XCTUnwrap(convo.messages.last).isCurrentUser)
    }

    func testTheVisionSceneHasTheUsersAttachedPictureThenAnAnswer() throws {
        let convo = AriDemoData.conversation(for: "vision")
        XCTAssertEqual(convo.messages.count, 3)
        XCTAssertEqual(convo.messages[1].userImageFilename, "screenshot-asset://demo-barn-owl")
        XCTAssertTrue(convo.messages[1].isCurrentUser)
        XCTAssertFalse(convo.messages[2].content.isEmpty)
    }

    func testAnUnknownSceneFallsBackToAFreshHomeState() {
        let convo = AriDemoData.conversation(for: "no-such-scene")
        XCTAssertEqual(convo.title, "New Chat")
        XCTAssertEqual(convo.messages.map(\.content), ["How can I help?"])
    }

    func testTheGallerySceneWritesRealNumberedImagesIntoTheGeneratedImagesFolder() throws {
        let convo = AriDemoData.conversation(for: "gallery")

        let files = convo.messages.compactMap(\.imageFilename)
        XCTAssertEqual(files, ["sca-01.jpg", "sca-02.jpg", "sca-03.jpg", "sca-04.jpg", "sca-05.jpg", "sca-06.jpg"])
        let folder = root.appendingPathComponent("GeneratedImages")
        for file in files {
            let data = try Data(contentsOf: folder.appendingPathComponent(file))
            XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "\(file) is a real JPEG")
        }
        let again = AriDemoData.conversation(for: "gallery")
        XCTAssertEqual(again.messages.compactMap(\.imageFilename), files, "existing files are reused")
    }
}
