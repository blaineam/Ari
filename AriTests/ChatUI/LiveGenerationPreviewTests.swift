//
//  LiveGenerationPreviewTests.swift
//  AriTests
//
//  The in-bubble preview of a picture being made: how long a run may go quiet
//  before it reads as stopped, the status lines for local and remote runs,
//  which side wins when both have progress, and the row as hosted in a window.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class LiveGenerationPreviewTests: XCTestCase {

    private var conversations: [UUID] = []

    override func tearDown() async throws {
        for id in conversations {
            DrawThingsProgressStore.shared.clear(for: id)
            ImageProgressSync.shared.clear(conversationID: id)
        }
        conversations = []
        try await super.tearDown()
    }

    private func newConversation() -> UUID {
        let id = UUID()
        conversations.append(id)
        return id
    }

    private func png(side: CGFloat = 64) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func localProgress(step: Int = 3, total: Int = 10, onDevice: Bool = true,
                               video: Bool = false, preview: Data? = nil,
                               stage: DrawThingsStage = .sampling, eta: TimeInterval? = nil,
                               stepDuration: TimeInterval? = nil) -> DrawThingsProgress {
        var p = DrawThingsProgress()
        p.stage = stage
        p.step = step
        p.totalSteps = total
        p.isOnDevice = onDevice
        p.isVideo = video
        p.previewPNG = preview
        p.estimatedTimeRemaining = eta
        p.stepDuration = stepDuration
        return p
    }

    private func remotePayload(_ id: UUID, step: Int = 6, total: Int = 20, age: TimeInterval = 0,
                               jpeg: Data? = nil, eta: TimeInterval? = 34) -> ImageProgressPayload {
        ImageProgressPayload(conversationID: id, stage: "sampling", step: step, totalSteps: total,
                             fractionCompleted: Double(step) / Double(max(total, 1)),
                             estimatedTimeRemaining: eta, previewJPEG: jpeg,
                             updatedAt: Date().addingTimeInterval(-age), isFinished: false)
    }

    // MARK: staleAfter

    func testAQuietRunIsGivenAtLeastThirtySecondsAndAtMostTwentyMinutes() {
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: nil), 30)
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: 0), 30)
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: -4), 30)
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: 2), 30, "a still image steps every couple of seconds")
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: 20), 60, "three steps' worth of silence")
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: 90), 270, "a video step can take minutes")
        XCTAssertEqual(LiveGenerationPreview.staleAfter(stepDuration: 5000), 20 * 60)
    }

    // MARK: Status lines

    func testOnDeviceLineCountsStepsAndShowsTheEta() {
        XCTAssertEqual(LiveGenerationPreview.onDeviceLine(localProgress(step: 12, total: 25)), "Step 12 of 25")
        XCTAssertTrue(LiveGenerationPreview.onDeviceLine(localProgress(step: 12, total: 25, eta: 30)).contains("left"))
        XCTAssertFalse(LiveGenerationPreview.onDeviceLine(localProgress(step: 12, total: 25, eta: 0.4)).contains("left"),
                       "an ETA under a second is noise")
    }

    func testOnDeviceLineClampsAndHandlesTheEdges() {
        XCTAssertEqual(LiveGenerationPreview.onDeviceLine(localProgress(step: 40, total: 25)), "Step 25 of 25")
        XCTAssertEqual(LiveGenerationPreview.onDeviceLine(localProgress(step: 0, total: 25)),
                       "Making a picture on this device…")
        XCTAssertEqual(LiveGenerationPreview.onDeviceLine(localProgress(step: 25, total: 25, stage: .decoding)),
                       "Finishing the picture…")
    }

    func testLocalLineNamesTheSubjectForDrawThingsRuns() {
        let image = LiveGenerationPreview.localLine(localProgress(onDevice: false))
        XCTAssertTrue(image.hasPrefix("Generating image with Draw Things"), image)
        XCTAssertTrue(image.contains("3/10"), image)
        let video = LiveGenerationPreview.localLine(localProgress(onDevice: false, video: true))
        XCTAssertTrue(video.hasPrefix("Generating video with Draw Things"), video)
        XCTAssertEqual(LiveGenerationPreview.localLine(localProgress(onDevice: true)), "Step 3 of 10")
    }

    // MARK: Hosted

    func testNothingRendersWithoutAConversationOrProgress() async throws {
        let none = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: nil)))
        await none.settle()
        XCTAssertLessThan(none.fittingSize().height, 2)

        let idle = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: newConversation())))
        await idle.settle()
        XCTAssertLessThan(idle.fittingSize().height, 2, "a conversation with no run shows nothing")
    }

    func testALocalOnDeviceRunShowsItsStatusAndACancelButton() async throws {
        let id = newConversation()
        DrawThingsProgressStore.shared.update(localProgress(), for: id)
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 10)
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Step 3 of 10"), "\(host.accessibilityStrings())")
            XCTAssertTrue(host.hasText("#cancelOnDevicePicture"), "an on-device run can be stopped from its row")
        }
    }

    func testADrawThingsRunHasNoCancelButtonHere() async throws {
        let id = newConversation()
        DrawThingsProgressStore.shared.update(localProgress(onDevice: false), for: id)
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 10)
        if host.exposesAccessibility {
            XCTAssertFalse(host.hasText("#cancelOnDevicePicture"))
            XCTAssertTrue(host.hasText("Draw Things"), "\(host.accessibilityStrings())")
        }
    }

    func testARunWithoutStepCountsShowsAnIndeterminateRow() async throws {
        let id = newConversation()
        DrawThingsProgressStore.shared.update(localProgress(step: 0, total: 0), for: id)
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id, anchoredToUserMessage: true)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 10)
    }

    func testALatentPreviewFrameDrawsAboveTheStatus() async throws {
        let id = newConversation()
        DrawThingsProgressStore.shared.update(localProgress(preview: png()), for: id)
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 60, "the picture joins the status row")
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Preview of the picture being made"), "\(host.accessibilityStrings())")
        }
    }

    func testARemoteRunRendersWhenNothingIsRunningLocally() async throws {
        let id = newConversation()
        ImageProgressSync.shared.apply(remotePayload(id))
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 10)
        if host.exposesAccessibility {
            XCTAssertTrue(host.hasText("Generating 6/20"), "\(host.accessibilityStrings())")
            XCTAssertFalse(host.hasText("#cancelOnDevicePicture"), "a remote run is stopped from the chat's own button")
        }
    }

    func testAStaleRemoteRunIsAGhostAndRendersNothing() async throws {
        let id = newConversation()
        ImageProgressSync.shared.apply(remotePayload(id, age: 120))
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertLessThan(host.fittingSize().height, 2, "silent past its window means the run stopped")
    }

    func testARemoteFrameShowsItsJPEGWhenNoLocalFrameExists() async throws {
        let id = newConversation()
        let jpeg = UIImage(data: png())!.jpegData(compressionQuality: 0.5)!
        ImageProgressSync.shared.apply(remotePayload(id, jpeg: jpeg))
        let host = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: id)))
        await host.settle()
        XCTAssertGreaterThan(host.fittingSize().height, 60)
    }

    func testTheMoreRecentSideIsTheOneGenerating() async throws {
        // A remote frame from 5 seconds ago, then a fresh local one: local is generating.
        let localWins = newConversation()
        ImageProgressSync.shared.apply(remotePayload(localWins, age: 5))
        DrawThingsProgressStore.shared.update(localProgress(step: 9, total: 10), for: localWins)
        let local = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: localWins)))
        await local.settle()
        XCTAssertGreaterThan(local.fittingSize().height, 10)
        if local.exposesAccessibility {
            XCTAssertTrue(local.hasText("Step 9 of 10"), "\(local.accessibilityStrings())")
            XCTAssertFalse(local.hasText("Generating 6/20"))
        }

        // A leftover local frame, then a newer remote one: the remote device is generating.
        let remoteWins = newConversation()
        DrawThingsProgressStore.shared.update(localProgress(step: 9, total: 10), for: remoteWins)
        ImageProgressSync.shared.apply(remotePayload(remoteWins, step: 15, total: 20))
        let remote = try XCTUnwrap(ChatUIHost(LiveGenerationPreview(conversationID: remoteWins)))
        await remote.settle()
        XCTAssertGreaterThan(remote.fittingSize().height, 10)
        if remote.exposesAccessibility {
            XCTAssertTrue(remote.hasText("Generating 15/20"), "\(remote.accessibilityStrings())")
            XCTAssertFalse(remote.hasText("Step 9 of 10"), "a ghost local frame must not outrank the live remote one")
        }
    }
}
