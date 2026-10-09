//
//  PictureConversationTests.swift
//  AriTests
//
//  7.1.0 build 732 (macOS): choosing the imported checkpoint "yih" in the cog
//  menu's Select Model left the composer reading "Local: yih", and sending
//  produced "Local Model is not available. The model files are not
//  downloaded." — a picture model had become the conversation's TEXT model
//  and was handed to the LLM loader.
//
//  Now: a picture model chosen under Select Model makes the conversation a
//  picture conversation (`picturesOnlyModelID`), every send in it makes a
//  picture, the text-model slot is never written with a picture id, and the
//  LLM resolver refuses one with a plain message.
//

import XCTest
import SwiftUI
import AVKit
@testable import Ari

@MainActor
final class PictureConversationTests: XCTestCase {

    private var chatModel: ChatModel { ChatModel.shared }
    private var added: [Conversation] = []

    override func tearDown() async throws {
        for conversation in added { chatModel.remove(conversation) }
        added = []
        try await super.tearDown()
    }

    private func makeConversation() -> Conversation {
        var conversation = Conversation()
        conversation.title = "Picture conversation \(UUID().uuidString.prefix(6))"
        conversation.selectedProvider = .local
        conversation.selectedModel = "gemma-4-e2b-it-4bit"
        chatModel.conversations.insert(conversation, at: 0)
        added.append(conversation)
        return conversation
    }

    private func stored(_ id: UUID) -> Conversation? {
        chatModel.conversations.first { $0.id == id } ?? chatModel.privateConversations.first { $0.id == id }
    }

    // MARK: Selection → conversation state

    func testChoosingAPictureModelMakesAPictureConversationAndLeavesTheTextModelAlone() throws {
        let conversation = makeConversation()
        chatModel.select(conversation)

        chatModel.setPicturesOnlyModel("imported-yih", for: conversation.id)

        let chosen = try XCTUnwrap(stored(conversation.id))
        XCTAssertTrue(chosen.makesPictures)
        XCTAssertEqual(chosen.picturesOnlyModelID, "imported-yih")
        XCTAssertEqual(chosen.effectivePictureModelID, "imported-yih")
        XCTAssertEqual(chosen.selectedProvider, .local, "the text model slot is a different slot")
        XCTAssertEqual(chosen.selectedModel, "gemma-4-e2b-it-4bit", "a picture id is never written as the text model")
        XCTAssertNil(chosen.pictureModelID, "the drawing model is a separate choice")
        XCTAssertEqual(chatModel.current?.picturesOnlyModelID, "imported-yih", "the pill and menu read `current`")

        // Choosing a text model again: a text conversation.
        chatModel.setPicturesOnlyModel(nil, for: conversation.id)
        XCTAssertFalse(try XCTUnwrap(stored(conversation.id)).makesPictures)
    }

    func testTheDrawingModelStillWorksForATextConversation() throws {
        let conversation = makeConversation()
        chatModel.setPictureModel("imported-ym", for: conversation.id)
        let stored = try XCTUnwrap(stored(conversation.id))
        XCTAssertFalse(stored.makesPictures, "choosing what a text conversation draws with doesn't make it a picture conversation")
        XCTAssertEqual(stored.effectivePictureModelID, "imported-ym")

        // In a picture conversation its own model wins.
        chatModel.setPicturesOnlyModel("imported-yih", for: conversation.id)
        XCTAssertEqual(self.stored(conversation.id)?.effectivePictureModelID, "imported-yih")
        XCTAssertEqual(self.stored(conversation.id)?.pictureModelID, "imported-ym", "and the drawing choice is kept for later")
    }

    func testAPictureConversationSurvivesSaveAndOldFiles() throws {
        var conversation = Conversation()
        conversation.picturesOnlyModelID = "remote:mac-1\nimported-yih"
        conversation.pictureChoiceModified = Date()
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(conversation))
        XCTAssertEqual(decoded.picturesOnlyModelID, "remote:mac-1\nimported-yih")

        // A file from before 7.1.0 build 733 has no such key: a text conversation.
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Old","selectedProvider":"Local","selectedModel":"gemma-4-e2b-it-4bit"}"#
        let oldDecoded = try JSONDecoder().decode(Conversation.self, from: Data(old.utf8))
        XCTAssertFalse(oldDecoded.makesPictures)
    }

    /// Another device's copy — a dispatch sync file, the LAN payload — carries
    /// the picture-conversation choice, newest wins, and an older copy can't undo it.
    func testThePictureConversationChoiceTravelsAndNewestWins() throws {
        var local = Conversation()
        local.messages.append(Message(content: "a lighthouse", isCurrentUser: true))
        var incoming = local
        incoming.picturesOnlyModelID = "imported-yih"
        incoming.pictureChoiceModified = Date()

        let merged = try XCTUnwrap(ConversationMerge.merged(incoming: incoming, into: local))
        XCTAssertEqual(merged.picturesOnlyModelID, "imported-yih")

        var stale = merged
        stale.picturesOnlyModelID = nil
        stale.pictureChoiceModified = Date(timeIntervalSinceNow: -3600)
        stale.messages.append(Message(content: "done", isCurrentUser: false))
        let afterStale = try XCTUnwrap(ConversationMerge.merged(incoming: stale, into: merged))
        XCTAssertEqual(afterStale.picturesOnlyModelID, "imported-yih", "an older copy must not turn it back into a text conversation")
    }

    // MARK: Send routing

    private func route(_ conversation: Conversation, attachments: Bool = false,
                       here: Set<String> = ["imported-yih"],
                       online: [RemotePictureModel] = []) -> PictureSendRoute {
        PictureConversationRouter.route(
            for: conversation, hasAttachments: attachments, currentDeviceID: "this-iphone",
            isAvailableHere: { here.contains($0) }, onlineRemote: online
        )
    }

    func testATextConversationTakesTheTextPath() {
        var conversation = Conversation()
        conversation.pictureModelID = "imported-yih"   // only what it draws with
        XCTAssertEqual(route(conversation), .text)
    }

    func testAPictureConversationMakesPicturesHere() {
        var conversation = Conversation()
        conversation.picturesOnlyModelID = "imported-yih"
        XCTAssertEqual(route(conversation), .onDevice(modelID: "imported-yih"))
    }

    func testAPictureConversationOnAnotherDeviceGoesThroughDispatch() {
        let mac = RemotePictureModel(deviceID: "mac-1", deviceName: "Studio", modelID: "imported-yih", name: "yih")
        var conversation = Conversation()
        conversation.picturesOnlyModelID = mac.id
        XCTAssertEqual(route(conversation, online: [mac]), .remote(deviceID: "mac-1", modelID: "imported-yih"))
        XCTAssertEqual(route(conversation, online: []), .unavailable(modelID: mac.id), "offline: say so, never fall back")
    }

    func testARemoteTagNamingThisDeviceIsLocal() {
        var conversation = Conversation()
        conversation.picturesOnlyModelID = "remote:this-iphone\nimported-yih"
        XCTAssertEqual(route(conversation), .onDevice(modelID: "imported-yih"))
    }

    func testARemovedModelOrAnAttachmentIsExplainedNotRerouted() {
        var conversation = Conversation()
        conversation.picturesOnlyModelID = "imported-gone"
        XCTAssertEqual(route(conversation), .unavailable(modelID: "imported-gone"))
        conversation.picturesOnlyModelID = "imported-yih"
        XCTAssertEqual(route(conversation, attachments: true), .cannotEdit)
    }

    // MARK: The LLM resolver guard

    private let catalog = PictureModelGuard.Catalog(ids: ["imported-yih", "sdxl-base"], names: ["yih", "Stable Diffusion XL"])

    func testPictureModelsAreRecognisedByIdNameAndRemoteTag() {
        XCTAssertTrue(PictureModelGuard.isPictureModel("imported-yih", catalog: catalog, resolvesAsTextModel: false))
        XCTAssertTrue(PictureModelGuard.isPictureModel("yih", catalog: catalog, resolvesAsTextModel: false),
                      "the display name build 732 put in the text slot")
        XCTAssertTrue(PictureModelGuard.isPictureModel("remote:mac-1\nimported-yih", catalog: .empty, resolvesAsTextModel: false))
        XCTAssertFalse(PictureModelGuard.isPictureModel("gemma-4-e2b-it-4bit", catalog: catalog, resolvesAsTextModel: true))
        XCTAssertFalse(PictureModelGuard.isPictureModel("", catalog: catalog, resolvesAsTextModel: false))
        XCTAssertFalse(PictureModelGuard.isPictureModel("yih", catalog: catalog, resolvesAsTextModel: true),
                       "a real language model that shares a picture model's name still loads")
    }

    func testTheLLMResolverRejectsPictureModels() {
        let isPicture: (String) -> Bool = {
            PictureModelGuard.isPictureModel($0, catalog: self.catalog, resolvesAsTextModel: false)
        }
        let gemma = URL(fileURLWithPath: "/models/gemma-4-e2b-it-4bit")
        let directory: (String) -> URL? = { $0 == "gemma-4-e2b-it-4bit" ? gemma : nil }

        XCTAssertEqual(LocalTextModelResolver.resolve("yih", isPictureModel: isPicture, directory: directory), .pictureModel("yih"))
        XCTAssertEqual(LocalTextModelResolver.resolve("imported-yih", isPictureModel: isPicture, directory: directory), .pictureModel("imported-yih"))
        XCTAssertEqual(LocalTextModelResolver.resolve("gemma-4-e2b-it-4bit", isPictureModel: isPicture, directory: directory), .found(gemma))
        XCTAssertEqual(LocalTextModelResolver.resolve("qwen3-4b", isPictureModel: isPicture, directory: directory), .notDownloaded("qwen3-4b"))

        let message = LocalTextModelResolver.pictureModelMessage("yih")
        XCTAssertTrue(message.contains("yih"))
        XCTAssertFalse(message.contains("not downloaded"), "not the misleading download error")
    }

    func testTheLiveResolverNeverResolvesARemotePictureTag() {
        XCTAssertEqual(LocalTextModelResolver.resolve("remote:mac-1\nimported-yih"), .pictureModel("remote:mac-1\nimported-yih"))
    }

    func testAPictureModelLeftInTheTextSlotIsHealedAtLaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PictureConversationTests-\(UUID().uuidString)"))
        let isPicture: (String) -> Bool = {
            PictureModelGuard.isPictureModel($0, catalog: self.catalog, resolvesAsTextModel: false)
        }
        defaults.set("yih", forKey: "SelectedLocalModel")
        XCTAssertTrue(LocalTextModelResolver.healStoredTextModel(
            defaults: defaults, fallback: "gemma-4-e2b-it-4bit", isPictureModel: isPicture, directory: { _ in nil }))
        XCTAssertEqual(defaults.string(forKey: "SelectedLocalModel"), "gemma-4-e2b-it-4bit")

        // A real text model is left exactly as it is.
        defaults.set("qwen3-4b", forKey: "SelectedLocalModel")
        XCTAssertFalse(LocalTextModelResolver.healStoredTextModel(
            defaults: defaults, fallback: "gemma-4-e2b-it-4bit", isPictureModel: isPicture, directory: { _ in nil }))
        XCTAssertEqual(defaults.string(forKey: "SelectedLocalModel"), "qwen3-4b")
    }

    // MARK: Video player (build 732 Mac crash)

    /// The showcase's film demos and chat video bubbles host a player view;
    /// on the Mac `VideoPlayer` aborted because AVKit was never loaded. The
    /// replacement must lay out in a hosting controller, and AVKit's player
    /// class must be present in the process.
    func testThePlatformVideoPlayerHostsWithoutCrashing() {
        let player = AVPlayer()
        #if os(macOS)
        XCTAssertNotNil(NSClassFromString("AVPlayerView"), "AVKit isn't loaded — VideoPlayer/AVPlayerView would abort")
        let host = NSHostingController(rootView: PlatformVideoPlayer(player: player).frame(width: 320, height: 180))
        host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        host.view.layoutSubtreeIfNeeded()
        #else
        XCTAssertNotNil(NSClassFromString("AVPlayerViewController"))
        let host = UIHostingController(rootView: PlatformVideoPlayer(player: player).frame(width: 320, height: 180))
        host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        host.view.layoutIfNeeded()
        #endif
        XCTAssertNotNil(host.view)
    }
}
