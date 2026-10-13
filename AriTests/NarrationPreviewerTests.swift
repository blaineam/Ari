//
//  NarrationPreviewerTests.swift
//  AriTests
//
//  The voice pickers' preview button: tapping a row that is already sounding
//  stops it, tapping another switches, and a studio render that cannot happen
//  still speaks the line rather than leaving a button that did nothing.
//

import XCTest
import AVFoundation
@testable import Ari

@MainActor
final class NarrationPreviewerTests: XCTestCase {

    func testSpeakingMarksTheRowPlayingAndASecondTapStopsIt() {
        let previewer = NarrationPreviewer()
        previewer.speakSystem("hello there", voice: nil, rate: 0.5, id: "row-a")
        XCTAssertEqual(previewer.playing, "row-a")
        previewer.speakSystem("hello there", voice: nil, rate: 0.5, id: "row-a")
        XCTAssertNil(previewer.playing, "tapping the sounding row is the stop button")
        previewer.stop()
    }

    func testTappingAnotherRowSwitchesPreviews() {
        let previewer = NarrationPreviewer()
        previewer.speakSystem("one", voice: nil, rate: 0.4, id: "a")
        previewer.speakSystem("two", voice: nil, rate: 0.6, id: "b")
        XCTAssertEqual(previewer.playing, "b")
        previewer.stop()
        XCTAssertNil(previewer.playing)
        XCTAssertNil(previewer.rendering)
    }

    func testStudioPreviewFallsBackToSystemSpeechWhenMiSpeaksIsUnavailable() async throws {
        try XCTSkipIf(MiSpeaksBridge.shared.availability.isReady, "Mi Speaks is installed here")
        let previewer = NarrationPreviewer()
        previewer.speakStudio("a line", voiceID: nil, rate: 0.5, id: "studio")
        XCTAssertEqual(previewer.rendering, "studio", "the row shows it is working while the render is attempted")
        let deadline = Date().addingTimeInterval(15)
        while previewer.playing != "studio" && Date() < deadline { await Task.yield() }
        XCTAssertEqual(previewer.playing, "studio", "the line is still spoken")
        XCTAssertNil(previewer.rendering)
        previewer.stop()
    }

    func testSecondStudioTapOnTheSoundingRowStops() {
        let previewer = NarrationPreviewer()
        previewer.speakSystem("x", voice: nil, rate: 0.5, id: "studio")
        previewer.speakStudio("x", voiceID: nil, rate: 0.5, id: "studio")
        XCTAssertNil(previewer.playing)
        XCTAssertNil(previewer.rendering, "stopping must not start a render")
    }
}
