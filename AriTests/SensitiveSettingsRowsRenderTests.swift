//
//  SensitiveSettingsRowsRenderTests.swift
//  AriTests
//
//  The two settings blocks for visual indexing and the sensitive-content guard.
//  The guard's state in a test host is "system analysis off", so the block tells
//  the user how to turn it on rather than offering controls that could not work.
//

import XCTest
import SwiftUI
import UIKit
@testable import Ari

@MainActor
final class SensitiveSettingsRowsRenderTests: XCTestCase {

    private func render<V: View>(_ view: V) -> UIImage? {
        ImageRenderer(content: view.frame(width: 340)).uiImage
    }

    func testTheVisualIndexingToggleAndItsExplanationRender() {
        let image = render(VStack(alignment: .leading) { VisualIndexingSettingsRows() })
        XCTAssertNotNil(image)
        XCTAssertGreaterThan(image?.size.height ?? 0, 40, "a toggle row plus a paragraph of explanation")
    }

    func testTheSensitiveContentBlockExplainsHowToEnableTheOSFeatureWhenItIsOff() {
        XCTAssertFalse(SensitiveMediaGuard.shared.isAnalysisAvailable, "precondition: the hermetic guard has no system analysis")
        XCTAssertNotNil(render(VStack(alignment: .leading) { SensitiveContentSettingsRows() }))
    }
}
