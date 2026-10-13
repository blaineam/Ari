//
//  MessageMediaURLAndDemoDataTests.swift
//  AriTests
//
//  Where a message's pictures and video stills live (public and private
//  folders, one picture or several, the bundled demo-asset scheme), and the
//  canned conversations the screenshot rig seeds.
//

import XCTest
import UIKit
@testable import Ari

@MainActor
final class MessageMediaURLAndDemoDataTests: XCTestCase {

    private var root: URL!
    private var savedScene: Any?

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MessageMedia-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        iCloudManager.shared.documentsDirectoryOverride = root
        savedScene = UserDefaults.standard.object(forKey: "AriScreenshotScene")
    }

    override func tearDown() async throws {
        if let savedScene { UserDefaults.standard.set(savedScene, forKey: "AriScreenshotScene") }
        else { UserDefaults.standard.removeObject(forKey: "AriScreenshotScene") }
        iCloudManager.shared.documentsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: Message URLs

    func testAUserPictureLivesInTheUserFolderForItsPrivacy() throws {
        var message = Message(content: "look", isCurrentUser: true)
        message.userImageFilename = "one.png"
        XCTAssertEqual(try XCTUnwrap(message.getUserImageURLs(isPrivate: false)).map(\.path),
                       [root.appendingPathComponent("UserImages/one.png").path])
        XCTAssertEqual(try XCTUnwrap(message.getUserImageURLs(isPrivate: true)).map(\.path),
                       [root.appendingPathComponent("PrivateUserImages/one.png").path])
        XCTAssertEqual(message.getUserImageURL(isPrivate: true)?.path,
                       root.appendingPathComponent("PrivateUserImages/one.png").path)
    }

    func testSeveralPicturesComeBackInOrderAndBeatTheSingleFilename() throws {
        var message = Message(content: "these", isCurrentUser: true)
        message.userImageFilename = "legacy.png"
        message.userImageFilenames = ["a.png", "b.png", "c.png"]
        XCTAssertEqual(try XCTUnwrap(message.getUserImageURLs(isPrivate: false)).map(\.lastPathComponent), ["a.png", "b.png", "c.png"])
        XCTAssertEqual(try XCTUnwrap(message.userImageURLs).map(\.lastPathComponent), ["a.png", "b.png", "c.png"])

        message.userImageFilenames = nil
        XCTAssertEqual(try XCTUnwrap(message.userImageURLs).map(\.lastPathComponent), ["legacy.png"],
                       "an old message with one filename still resolves")
        XCTAssertNil(Message(content: "none", isCurrentUser: true).getUserImageURLs(isPrivate: false))
        XCTAssertNil(Message(content: "none", isCurrentUser: true).userImageURLs)
    }

    func testTheDemoAssetSchemeBypassesTheDocumentsFolder() throws {
        var user = Message(content: "x", isCurrentUser: true)
        user.userImageFilename = "\(ariScreenshotAssetScheme)://demo-barn-owl"
        XCTAssertEqual(user.getUserImageURLs(isPrivate: false)?.first?.scheme, ariScreenshotAssetScheme)
        XCTAssertEqual(user.getUserImageURL(isPrivate: false)?.host, "demo-barn-owl")

        var bot = Message(content: "x", isCurrentUser: false)
        bot.imageFilename = "\(ariScreenshotAssetScheme)://demo-owl-wizard"
        XCTAssertEqual(bot.getImageURL(isPrivate: false)?.host, "demo-owl-wizard")
    }

    func testAGeneratedPictureFallsBackToItsRemoteURLWhenThereIsNoFile() {
        var message = Message(content: "x", isCurrentUser: false)
        message.remoteImageURL = URL(string: "https://example.invalid/a.png")
        XCTAssertEqual(message.getImageURL(isPrivate: false), message.remoteImageURL)
        message.imageFilename = "local.png"
        XCTAssertEqual(message.getImageURL(isPrivate: true)?.path, root.appendingPathComponent("PrivateGeneratedImages/local.png").path)
        XCTAssertEqual(message.getImageURL(isPrivate: false)?.path, root.appendingPathComponent("GeneratedImages/local.png").path)
    }

    func testVideoStillsLiveBesideTheirVideos() throws {
        var message = Message(content: "", isCurrentUser: false)
        XCTAssertNil(message.videoURL)
        XCTAssertNil(message.videoThumbnailURL)
        XCTAssertNil(message.getVideoThumbnailURL(isPrivate: false))
        XCTAssertNil(message.getVideoURL(isPrivate: false))

        message.videoFilename = "clip.mp4"
        message.videoThumbnailFilename = "clip.jpg"
        XCTAssertEqual(message.videoURL?.path, root.appendingPathComponent("GeneratedVideos/clip.mp4").path)
        XCTAssertEqual(message.videoThumbnailURL?.path, root.appendingPathComponent("GeneratedVideos/clip.jpg").path)
        XCTAssertEqual(message.getVideoThumbnailURL(isPrivate: false)?.path, root.appendingPathComponent("GeneratedVideos/clip.jpg").path)
        XCTAssertEqual(message.getVideoThumbnailURL(isPrivate: true)?.path, root.appendingPathComponent("PrivateGeneratedVideos/clip.jpg").path)
        XCTAssertEqual(message.getVideoURL(isPrivate: true)?.path, root.appendingPathComponent("PrivateGeneratedVideos/clip.mp4").path)
    }

    func testAttachedDocumentsResolveUnderTheirOwnFolder() {
        var message = Message(content: "see attached", isCurrentUser: true)
        XCTAssertNil(message.attachedDocumentURLs)
        message.attachedDocumentFilenames = ["a.pdf", "b.txt"]
        XCTAssertEqual(message.attachedDocumentURLs?.map(\.path),
                       ["AttachedDocuments/a.pdf", "AttachedDocuments/b.txt"].map { root.appendingPathComponent($0).path })
    }

    // MARK: Demo data

    func testEveryDemoSceneClaimsAppleIntelligenceNotTheOwnersModel() {
        for scene in ["chat", "image", "vision", "gallery", "unknown-scene"] {
            let convo = AriDemoData.conversation(for: scene)
            XCTAssertEqual(convo.selectedProvider, .appleIntelligence, scene)
            XCTAssertEqual(convo.selectedModel, "Apple Intelligence", scene)
            XCTAssertFalse(convo.messages.isEmpty, scene)
        }
    }

    func testTheDefaultSceneIsAFreshGreeting() {
        let convo = AriDemoData.conversation(for: "chat")
        XCTAssertEqual(convo.title, "New Chat")
        XCTAssertEqual(convo.messages.map(\.content), ["How can I help?"])
        XCTAssertEqual(AriDemoData.conversation(for: "something-else").title, "New Chat")
    }

    func testTheImageSceneHasAGeneratedPictureFromTheBundledAsset() throws {
        let convo = AriDemoData.conversation(for: "image")
        XCTAssertEqual(convo.messages.count, 3)
        let picture = try XCTUnwrap(convo.messages.last)
        XCTAssertFalse(picture.isCurrentUser)
        XCTAssertEqual(picture.imageFilename, "\(ariScreenshotAssetScheme)://demo-owl-wizard")
        XCTAssertNil(picture.userImageFilename)
    }

    func testTheVisionSceneHasTheUsersPictureThenAnAnswer() throws {
        let convo = AriDemoData.conversation(for: "vision")
        XCTAssertEqual(convo.messages.count, 3)
        let attached = convo.messages[1]
        XCTAssertTrue(attached.isCurrentUser)
        XCTAssertEqual(attached.userImageFilename, "\(ariScreenshotAssetScheme)://demo-barn-owl")
        XCTAssertNil(attached.imageFilename)
        XCTAssertFalse(convo.messages[2].isCurrentUser)
    }

    func testTheGallerySceneWritesRealNumberedPicturesOnceAndReferencesThemByName() throws {
        let convo = AriDemoData.conversation(for: "gallery")
        let names = convo.messages.compactMap(\.imageFilename)
        XCTAssertEqual(names, (1...6).map { "sca-0\($0).jpg" })
        let dir = root.appendingPathComponent("GeneratedImages")
        for name in names {
            let url = dir.appendingPathComponent(name)
            XCTAssertNotNil(UIImage(contentsOfFile: url.path), "\(name) is a real, decodable picture")
        }
        let first = dir.appendingPathComponent(names[0])
        let stamp = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date)
        _ = AriDemoData.conversation(for: "gallery")
        let again = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date)
        XCTAssertEqual(stamp, again, "pictures already on disk are not rewritten")
    }

    func testTheScreenshotSceneComesFromTheDefaultsAndFallsBackToChat() {
        UserDefaults.standard.removeObject(forKey: "AriScreenshotScene")
        XCTAssertEqual(AriScreenshotMode.scene, "chat")
        UserDefaults.standard.set("vision", forKey: "AriScreenshotScene")
        XCTAssertEqual(AriScreenshotMode.scene, "vision")
        XCTAssertTrue(AriScreenshotMode.skipsLaunchServices, "an XCTest host never starts CloudKit")
        XCTAssertTrue(AriScreenshotMode.isRunningTests)
    }
}
