//
//  ShellDevicePickerHostingTests.swift
//  AriTests
//
//  The remote-dispatch sheet, hosted in a window: every kind of model it can be
//  opened for (chat, three video families, three image families, Draw Things),
//  with and without a chosen Mac, plus what Send hands back to the caller.
//

import XCTest
import SwiftUI
@testable import Ari

@MainActor
final class ShellDevicePickerHostingTests: XCTestCase {

    private var savedDevices: [DeviceInfo] = []

    override func setUp() async throws {
        try await super.setUp()
        // The app started the registry's 10-second refresh timers when the test
        // host launched; a tick landing mid-test replaces `registeredDevices`
        // with whatever is on disk and fails any test that seeded it.
        AriHelpersRegistry.shared.stop()
        savedDevices = AriHelpersRegistry.shared.registeredDevices
    }

    override func tearDown() async throws {
        AriHelpersRegistry.shared.registeredDevices = savedDevices
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func mac(id: String = "mac-1", online: Bool = true) -> DeviceInfo {
        var caps = DeviceInfo.DeviceCapabilities()
        caps.hasLocalModel = true
        caps.localModelName = "gemma-4-e2b-it-4bit"
        caps.canExecuteCode = true
        caps.availableLocalModels = ["gemma-4-e2b-it-4bit", "qwen3.gguf"]
        caps.availableCloudProviders = ["OpenAI", "Anthropic", "Grok", "Gemini", "AWS Bedrock", "Local"]
        caps.availableOllamaModels = ["llama3.2", "mistral"]
        caps.availableCustomEndpointModels = ["ep-1::qwen-coder", "ep-1::llama"]
        caps.customEndpointLabel = "Mac Studio"
        caps.availableDrawThingsModels = ["FLUX.1 schnell", "SDXL"]
        caps.availableProjectPaths = ["/Users/me/Code/Ari", "/Users/me/Code/Haven"]
        return DeviceInfo(id: id, name: "Studio Mac", platform: .macOS,
                          lastHeartbeat: online ? Date() : Date(timeIntervalSinceNow: -3600),
                          capabilities: caps)
    }

    private func sheet(prompt: String = "Describe a lighthouse",
                       provider: ModelProvider = .openai,
                       model: String = "gpt-5",
                       images: Int = 0,
                       device: String? = nil,
                       onSend: @escaping (String?, QueuedPrompt.ExecutionType, Int, String, String, Bool,
                                          QueuedPrompt.VideoSettings?, QueuedPrompt.ImageSettings?,
                                          QueuedPrompt.DrawThingsSettings?, String?) -> Void = { _, _, _, _, _, _, _, _, _, _ in })
        -> DevicePickerSheet {
        DevicePickerSheet(prompt: prompt, modelName: model, modelProvider: provider.rawValue,
                          modelID: model, imageCount: images, initialDeviceID: device, onSend: onSend)
    }

    private func render(_ sheet: DevicePickerSheet) async throws -> ShellHostedView {
        let hosted = try ShellViewHost.host(sheet)
        await hosted.settle()
        return hosted
    }

    // MARK: - Rendering

    func testPlainChatPromptRenders() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        let hosted = try await render(sheet(prompt: "Describe a lighthouse"))
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 100)
    }

    func testAttachedImagesAddARowToThePromptPreview() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        let none = try await render(sheet(images: 0))
        let noneExtent = none.contentExtent
        none.tearDown()
        let some = try await render(sheet(images: 3))
        defer { some.tearDown() }
        XCTAssertGreaterThan(some.contentExtent, noneExtent, "the attached-images line only exists when there are images")
    }

    func testTemplateSyntaxAddsTheExpansionToggle() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        let plain = try await render(sheet(prompt: "A red cat"))
        let plainExtent = plain.contentExtent
        plain.tearDown()
        let templated = try await render(sheet(prompt: "templated: A {red,blue} {cat,dog}"))
        defer { templated.tearDown() }
        XCTAssertGreaterThan(templated.contentExtent, plainExtent,
                             "a prompt with {a,b} syntax is offered template expansion and a count of what it makes")
        let syntaxOnly = try await render(sheet(prompt: "just {a, b} syntax"))
        defer { syntaxOnly.tearDown() }
        XCTAssertGreaterThan(syntaxOnly.contentExtent, plainExtent)
    }

    func testGenerationModelsGetTheirOwnSettingsGroup() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        let chat = try await render(sheet(provider: .anthropic, model: "claude-sonnet-4-5"))
        let chatExtent = chat.contentExtent
        XCTAssertGreaterThan(chatExtent, 100)
        chat.tearDown()
        let generation: [(ModelProvider, String)] = [
            (.openai, "sora-2"), (.openai, "sora-2-pro"), (.openai, "gpt-image-1"),
            (.grok, "grok-imagine-video"), (.grok, "grok-imagine-image"),
            (.gemini, "veo-3.0-generate-001"), (.gemini, "gemini-2.5-flash-image"), (.gemini, "imagen-4.0-generate-001"),
            (.drawThings, "FLUX.1 schnell"),
        ]
        for (provider, model) in generation {
            let hosted = try await render(sheet(provider: provider, model: model))
            XCTAssertGreaterThan(hosted.contentExtent, chatExtent, "\(provider.rawValue)/\(model) should add a settings group")
            hosted.tearDown()
        }
    }

    func testEveryOtherProviderRenders() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        let cases: [(ModelProvider, String)] = [
            (.local, "gemma-4-e2b-it-4bit"), (.appleIntelligence, "default"),
            (.ollama, "llama3.2"), (.openAICompatible, "ep::m"), (.bedrock, "anthropic.claude"),
            (.claudeAgent, "claude"),
        ]
        for (provider, model) in cases {
            let hosted = try await render(sheet(provider: provider, model: model))
            XCTAssertGreaterThan(hosted.contentExtent, 100, "\(provider.rawValue) rendered nothing")
            hosted.tearDown()
        }
    }

    func testChosenMacShowsItsModelMenuAndWorkingDirectory() async throws {
        AriHelpersRegistry.shared.registeredDevices = [mac()]
        let withMac = try await render(sheet(device: "mac-1"))
        defer { withMac.tearDown() }
        let without = try await render(sheet())
        defer { without.tearDown() }
        XCTAssertGreaterThan(withMac.contentExtent, without.contentExtent,
                             "the Mac's working-directory picker only exists once it is chosen")
    }

    func testPhoneDoesNotOfferAWorkingDirectory() async throws {
        var phone = mac(id: "phone")
        phone.platform = .iOS
        AriHelpersRegistry.shared.registeredDevices = [phone, mac()]
        let ios = try await render(sheet(device: "phone"))
        let iosExtent = ios.contentExtent
        ios.tearDown()
        let macOS = try await render(sheet(device: "mac-1"))
        defer { macOS.tearDown() }
        XCTAssertGreaterThan(macOS.contentExtent, iosExtent, "only a Mac can open a code session in a project")
    }

    func testDeviceWithNoAdvertisedModelsRenders() async throws {
        let bare = DeviceInfo(id: "bare", name: "Bare", platform: .macOS, lastHeartbeat: Date(),
                              capabilities: DeviceInfo.DeviceCapabilities())
        AriHelpersRegistry.shared.registeredDevices = [bare]
        let hosted = try await render(sheet(device: "bare"))
        defer { hosted.tearDown() }
        XCTAssertGreaterThan(hosted.contentExtent, 100)
    }

    // MARK: - DevicePickerView

    func testDevicePickerViewListsRegisteredDevices() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        var selected: String? = nil
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let empty = try ShellViewHost.host(DevicePickerView(selectedDeviceID: binding))
        await empty.settle()
        let emptyExtent = empty.contentExtent
        empty.tearDown()

        AriHelpersRegistry.shared.registeredDevices = [mac(), mac(id: "old", online: false)]
        let hosted = try ShellViewHost.host(DevicePickerView(selectedDeviceID: binding))
        defer { hosted.tearDown() }
        await hosted.settle()
        XCTAssertGreaterThan(hosted.contentExtent, emptyExtent, "registered devices add rows")
    }

    func testDevicePickerViewCanHideAnyAndThisDevice() async throws {
        AriHelpersRegistry.shared.registeredDevices = []
        var selected: String?
        let binding = Binding(get: { selected }, set: { selected = $0 })
        let full = try ShellViewHost.host(DevicePickerView(selectedDeviceID: binding))
        await full.settle()
        let fullExtent = full.contentExtent
        full.tearDown()
        let trimmed = try ShellViewHost.host(
            DevicePickerView(selectedDeviceID: binding, showAnyDevice: false, showThisDevice: false))
        defer { trimmed.tearDown() }
        await trimmed.settle()
        XCTAssertLessThan(trimmed.contentExtent, fullExtent)
    }
}
