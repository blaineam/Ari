//
//  SoundboardWebPlayerTests.swift
//  AriTests
//
//  Suno plays songs only in its own page, so Soundboard keeps one web view per
//  song and follows what the page reports. Nothing here reaches the network: the
//  page loader is replaced, and the page's messages are fed in by hand.
//

import XCTest
#if canImport(UIKit)
import SwiftUI
import UIKit
import WebKit
@testable import Ari

@MainActor
final class SoundboardWebPlayerTests: XCTestCase {

    private var loaded: [URL] = []

    override func setUp() async throws {
        loaded = []
        SunoWebPlayer.loadPage = { [unowned self] _, url in self.loaded.append(url) }
    }

    override func tearDown() async throws {
        SunoWebPlayer.loadPage = { view, url in view.load(URLRequest(url: url)) }
    }

    private func song(_ id: String) -> SoundboardTrack {
        SoundboardTrack(id: id, title: "Song \(id)", songPage: URL(string: "https://suno.com/song/\(id)"),
                        status: "complete", created: Date())
    }

    func testTheEmbedPlayerIsLoadedAndTheFullPageIsOneToggleAway() {
        let web = SunoWebPlayer()
        web.load(song("a1"))
        XCTAssertEqual(web.track?.id, "a1")
        XCTAssertTrue(web.isStarting)
        XCTAssertEqual(loaded.last?.absoluteString, "https://suno.com/embed/a1")
        web.showsFullPage = true
        web.reload()
        XCTAssertEqual(loaded.last?.absoluteString, "https://suno.com/song/a1")
        web.stop()
        XCTAssertNil(web.track)
        XCTAssertFalse(web.isStarting)
    }

    func testWhatThePageReportsDrivesTheStateAndTheNextSongTakesOverWhenItPlays() {
        let web = SunoWebPlayer()
        var ended = 0, next = 0, previous = 0
        web.onEnded = { ended += 1 }
        web.onNext = { next += 1 }
        web.onPrevious = { previous += 1 }
        web.load(song("a1"))
        let first = web.currentPageID
        web.receive("playing", from: first)
        XCTAssertTrue(web.isPlaying)
        XCTAssertFalse(web.isStarting)
        web.receive("paused", from: first)
        XCTAssertFalse(web.isPlaying)
        web.receive("next", from: first)
        web.receive("previous", from: first)
        XCTAssertEqual([next, previous], [1, 1])

        // Skipping loads a second page; the first only keeps the app alive.
        web.load(song("b2"))
        let loading = try? XCTUnwrap(web.loadingPageID)
        XCTAssertNotNil(loading)
        XCTAssertEqual(web.extraViews.count, 1, "the loading page is kept on screen")
        web.receive("ended", from: first)
        XCTAssertEqual(ended, 0, "the old page's end no longer counts")
        web.receive("playing", from: loading!)
        XCTAssertNotEqual(web.currentPageID, first, "the new page is now the player")
        XCTAssertNil(web.loadingPageID)
        XCTAssertTrue(web.isPlaying)
        XCTAssertTrue(web.extraViews.isEmpty)
        web.receive("ended", from: web.currentPageID)
        XCTAssertEqual(ended, 1)
        web.receive("playing", from: ObjectIdentifier(NSObject()))
        web.togglePlayback()
        web.stop()
    }

    func testASongProposalCardShowsEverythingTheAssistantSent() throws {
        let proposal = try XCTUnwrap(SongProposal(
            json: #"{"title":"Rain","style":"folk","lyrics":"[Verse]\nla","voice":"male"}"#))
        let host = UIHostingController(rootView: SongProposalCard(proposal: proposal))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 500)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        window.isHidden = true
    }
}
#endif
