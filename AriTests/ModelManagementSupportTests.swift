//
//  ModelManagementSupportTests.swift
//  AriTests
//
//  The non-visual pieces behind Local Models: automatic prompt templates for
//  newly downloaded models, the folder watcher that refreshes the list, and
//  the reasons a picture model can't run here.
//

import XCTest
import Combine
import CheckpointKit
@testable import Ari

final class TemplateAutoAssignmentTests: XCTestCase {

    private var keys: [String] = []

    override func tearDown() {
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        keys = []
        super.tearDown()
    }

    private func saved(_ model: String) -> CustomTemplate? {
        let key = "CustomTemplate_\(model.lowercased())"
        keys.append(key)
        return UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(CustomTemplate.self, from: $0) }
    }

    func testSmolVLMGetsTheIdefics3Format() {
        let name = "Cov-SmolVLM-\(UUID().uuidString.prefix(6))"
        _ = saved(name)
        TemplateAutoAssignment.assignTemplateIfNeeded(forModel: name)
        let template = saved(name)
        XCTAssertEqual(template?.stopSequence, "<end_of_utterance>")
        XCTAssertEqual(template?.userPrefix, "<|im_start|>User: ")
        XCTAssertEqual(template?.imageMarker, "<image>{prompt}")
    }

    func testDeepSeekR1GetsATemplateThatOpensAThinkingBlock() {
        let name = "cov-deepseek-r1-\(UUID().uuidString.prefix(6))"
        _ = saved(name)
        TemplateAutoAssignment.assignTemplateIfNeeded(forModel: name)
        XCTAssertTrue(saved(name)?.botPrefix.contains("thinking") == true)
        let underscored = "cov-deepseek_r1-\(UUID().uuidString.prefix(6))"
        _ = saved(underscored)
        TemplateAutoAssignment.assignTemplateIfNeeded(forModel: underscored)
        XCTAssertNotNil(saved(underscored))
    }

    func testQwenThinkingAddsTheThinkSwitch() {
        let name = "Cov-Qwen3-Thinking-\(UUID().uuidString.prefix(6))"
        _ = saved(name)
        TemplateAutoAssignment.assignTemplateIfNeeded(forModel: name)
        let template = saved(name)
        XCTAssertEqual(template?.userSuffix, " /think<|im_end|>\n")
        XCTAssertEqual(template?.stopSequence, "<|im_end|>")
    }

    func testOrdinaryModelsKeepTheDefaultAndSaveNothing() {
        for name in ["cov-qwen3-4b-\(UUID().uuidString.prefix(6))", "cov-llama-\(UUID().uuidString.prefix(6))"] {
            _ = saved(name)
            TemplateAutoAssignment.assignTemplateIfNeeded(forModel: name)
            XCTAssertNil(saved(name), "\(name) uses ChatML from LLM.swift")
        }
    }

    func testAnExistingTemplateIsNeverOverwritten() throws {
        let name = "cov-smolvlm-\(UUID().uuidString.prefix(6).lowercased())"
        let key = "CustomTemplate_\(name)"
        keys.append(key)
        let mine = CustomTemplate(prefix: "MINE", stopSequence: "X")
        UserDefaults.standard.set(try JSONEncoder().encode(mine), forKey: key)
        TemplateAutoAssignment.assignTemplateIfNeeded(forModel: name)
        XCTAssertEqual(saved(name)?.prefix, "MINE")
    }
}

@MainActor
final class ModelsDirectoryObserverTests: XCTestCase {

    func testANewModelFolderBumpsTheChangeToken() async throws {
        let observer = ModelsDirectoryObserver()
        let start = observer.changeToken
        let folder = MLXModelDownloader.modelsDirectory.appendingPathComponent("cov-observer-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: folder) }

        let changed = expectation(description: "the list is told to refresh")
        let sink = observer.$changeToken.dropFirst().sink { token in
            if token > start { changed.fulfill() }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await fulfillment(of: [changed], timeout: 30)
        sink.cancel()
        XCTAssertGreaterThan(observer.changeToken, start)
    }

    func testRestartingTheWatchIsSafeToRepeat() {
        let observer = ModelsDirectoryObserver()
        observer.start()
        observer.start()
        XCTAssertEqual(observer.changeToken, 0)
    }
}

final class PictureModelReasonTests: XCTestCase {

    func testEachWayAPictureModelCanBeUnavailableHasItsOwnSentence() {
        XCTAssertNil(PictureModelBrowserView.reason(.available))
        let mac = PictureModelBrowserView.reason(.otherPlatform(.macos))
        let ios = PictureModelBrowserView.reason(.otherPlatform(.ios))
        let memory = PictureModelBrowserView.reason(.needsMemory(16, 8))
        let mlx = PictureModelBrowserView.reason(.needsMLX)
        let all = [mac, ios, memory, mlx].compactMap { $0 }
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(Set(all).count, 4)
        XCTAssertTrue(memory?.contains("16") == true && memory?.contains("8") == true)
    }
}
