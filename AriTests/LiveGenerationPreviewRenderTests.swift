//
//  LiveGenerationPreviewRenderTests.swift
//  AriTests
//
//  The picture-progress row under a chat message: it shows nothing until a
//  generation for THIS conversation reports in, shows whichever of the local
//  (on-device / Draw Things) and remote (another device) sources reported most
//  recently, and drops a source that has gone quiet. Rendered with ImageRenderer,
//  so "shows nothing" is literally a nil image.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class LiveGenerationPreviewRenderTests: XCTestCase {

    private let local = DrawThingsProgressStore.shared
    private let remote = ImageProgressSync.shared
    private var conversation = UUID()

    override func setUp() async throws {
        try await super.setUp()
        conversation = UUID()
    }

    override func tearDown() async throws {
        local.clear(for: conversation)
        remote.apply(finished(conversation))
        try await super.tearDown()
    }

    private func render(_ id: UUID?, anchored: Bool = false) -> UIImage? {
        let renderer = ImageRenderer(content: LiveGenerationPreview(conversationID: id, anchoredToUserMessage: anchored)
            .frame(width: 320))
        return renderer.uiImage
    }

    private func sampling(step: Int, of total: Int, onDevice: Bool = false, video: Bool = false,
                          stepDuration: TimeInterval? = nil) -> DrawThingsProgress {
        var progress = DrawThingsProgress()
        progress.stage = .sampling
        progress.step = step
        progress.totalSteps = total
        progress.isOnDevice = onDevice
        progress.isVideo = video
        progress.stepDuration = stepDuration
        return progress
    }

    private func remotePayload(_ id: UUID, step: Int, age: TimeInterval = 0, eta: TimeInterval? = nil) -> ImageProgressPayload {
        ImageProgressPayload(conversationID: id, stage: "sampling", step: step, totalSteps: 20,
                             fractionCompleted: Double(step) / 20, estimatedTimeRemaining: eta, previewJPEG: nil,
                             updatedAt: Date().addingTimeInterval(-age), isFinished: false)
    }

    private func finished(_ id: UUID) -> ImageProgressPayload {
        var payload = remotePayload(id, step: 20)
        payload.isFinished = true
        payload.stage = "finished"
        return payload
    }

    func testNothingIsShownForAConversationWithNoGeneration() {
        XCTAssertNil(render(conversation))
        XCTAssertNil(render(nil), "a view with no conversation never shows another chat's progress")
    }

    func testFreshLocalProgressShowsARow() {
        local.update(sampling(step: 4, of: 20, onDevice: true), for: conversation)
        XCTAssertNotNil(render(conversation))
        XCTAssertNotNil(render(conversation, anchored: true), "the same row, pinned to the assistant side")
    }

    func testOtherConversationsProgressIsNotShown() {
        local.update(sampling(step: 4, of: 20), for: UUID())
        XCTAssertNil(render(conversation))
    }

    func testFreshRemoteProgressShowsARow() {
        remote.apply(remotePayload(conversation, step: 8, eta: 12))
        XCTAssertNotNil(render(conversation))
    }

    func testStaleRemoteProgressIsDroppedButAVideoPaceKeepsALongRunAlive() {
        remote.apply(remotePayload(conversation, step: 3, age: 10 * 60))
        XCTAssertNil(render(conversation), "no news for ten minutes at the default pace: gone quiet")

        // Slow steps (a clip): 300s remaining over 18 steps ≈ 16s/step, so the stale window stretches past a minute.
        remote.apply(remotePayload(conversation, step: 3, age: 45, eta: 300))
        XCTAssertNotNil(render(conversation))
    }

    func testWhenBothSourcesReportTheNewerOneDrivesTheRow() {
        local.update(sampling(step: 2, of: 20), for: conversation)
        remote.apply(remotePayload(conversation, step: 15, age: -5))   // newer than the local frame
        XCTAssertNotNil(render(conversation))
    }
}
