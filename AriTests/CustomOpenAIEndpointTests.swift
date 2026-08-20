//
//  CustomOpenAIEndpointTests.swift
//  AriTests
//
//  Covers the custom OpenAI-compatible provider: URL normalization, what
//  counts as "the user's own network" (which is also the Fortress Mode gate),
//  and the /v1/models payload shapes different servers return.
//

import XCTest
@testable import Ari

// MARK: - Local / private host classification

final class EndpointLocalHostTests: XCTestCase {

    func testLoopbackAndLocalhost() {
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("localhost"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("127.0.0.1"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("127.1.2.3"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("::1"))
    }

    func testRFC1918Ranges() {
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("192.168.1.42"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("10.0.0.7"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("172.16.0.1"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("172.31.255.254"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("169.254.10.10"))
    }

    func testPublicIPv4StaysPublic() {
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("8.8.8.8"))
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("172.32.0.1"))   // just outside /12
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("172.15.0.1"))   // just below /12
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("192.169.1.1"))  // not 192.168/16
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("100.63.0.1"))   // below CGNAT /10
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("100.128.0.1"))  // above CGNAT /10
    }

    func testTailscaleCGNAT() {
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("100.64.0.1"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("100.127.255.254"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("mac-studio.tail1234.ts.net"))
    }

    /// The shapes people actually type for a machine on their own LAN.
    func testLANNames() {
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("nas.local"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("mac-studio"))          // single label
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("server.lan"))          // UniFi / OpenWrt
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("box.home.arpa"))       // RFC 8375
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("desk.localdomain"))    // dnsmasq default
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("host.internal"))
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("api.openai.com"))
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost("example.co.uk"))
    }

    /// Normalization: case, a fully-qualified trailing dot, IPv6 brackets and
    /// an IPv6 zone id all used to fail an otherwise-valid local address.
    func testHostNormalization() {
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("NAS.Local"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("nas.local."))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("[::1]"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("fe80::1%en0"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("fd12:3456::1"))
        XCTAssertTrue(EndpointValidator.isLocalOrPrivateHost("::ffff:192.168.1.42"))
        XCTAssertFalse(EndpointValidator.isLocalOrPrivateHost(""))
    }

    /// HTTP is allowed to the LAN, refused to the open internet; HTTPS is fine
    /// either way. This is the SSRF guard the whole provider rests on.
    func testSchemeRules() {
        XCTAssertNotNil(EndpointValidator.validateLocalServiceURL("http://192.168.1.42:1234"))
        XCTAssertNotNil(EndpointValidator.validateLocalServiceURL("http://mac-studio:1234"))
        XCTAssertNil(EndpointValidator.validateLocalServiceURL("http://api.openai.com"))
        XCTAssertNotNil(EndpointValidator.validateLocalServiceURL("https://api.openai.com"))
        XCTAssertNil(EndpointValidator.validateLocalServiceURL("ftp://192.168.1.42"))
        XCTAssertNil(EndpointValidator.validateLocalServiceURL("file:///etc/passwd"))
    }
}

// MARK: - URL normalization

final class OpenAICompatibleURLTests: XCTestCase {

    private func chat(_ raw: String) -> String? {
        OpenAICompatibleURL.chatCompletions(from: raw)?.absoluteString
    }

    func testAcceptsTheFormsPeopleActuallyPaste() {
        // LM Studio's server log
        XCTAssertEqual(chat("http://192.168.1.42:1234/v1"),
                       "http://192.168.1.42:1234/v1/chat/completions")
        // Its UI, without a scheme
        XCTAssertEqual(chat("192.168.1.42:1234"),
                       "http://192.168.1.42:1234/v1/chat/completions")
        // Root URL with no version segment
        XCTAssertEqual(chat("http://localhost:1234"),
                       "http://localhost:1234/v1/chat/completions")
        // Trailing slash
        XCTAssertEqual(chat("http://localhost:1234/v1/"),
                       "http://localhost:1234/v1/chat/completions")
        // The full endpoint copied out of docs
        XCTAssertEqual(chat("http://localhost:1234/v1/chat/completions"),
                       "http://localhost:1234/v1/chat/completions")
    }

    func testPreservesAGatewayPrefix() {
        XCTAssertEqual(chat("https://gw.example.com/openai/v1"),
                       "https://gw.example.com/openai/v1/chat/completions")
    }

    func testModelsEndpoint() {
        XCTAssertEqual(OpenAICompatibleURL.models(from: "http://localhost:1234")?.absoluteString,
                       "http://localhost:1234/v1/models")
    }

    func testRejectsPlaintextToPublicHosts() {
        XCTAssertNil(chat("http://api.some-vendor.com/v1"))
        XCTAssertNil(chat(""))
        XCTAssertNil(chat("   "))
    }

    func testPrivacyClassification() {
        XCTAssertTrue(OpenAICompatibleURL.isPrivate("http://192.168.1.42:1234/v1"))
        XCTAssertTrue(OpenAICompatibleURL.isPrivate("localhost:1234"))
        XCTAssertFalse(OpenAICompatibleURL.isPrivate("https://api.some-vendor.com/v1"))
        XCTAssertFalse(OpenAICompatibleURL.isPrivate(""))
    }
}

// MARK: - Fortress Mode gate

final class CustomEndpointFortressTests: XCTestCase {
    private var savedURL: String?

    override func setUp() {
        super.setUp()
        savedURL = UserDefaults.standard.string(forKey: CustomEndpointSettings.baseURLKey)
    }

    override func tearDown() {
        if let savedURL {
            UserDefaults.standard.set(savedURL, forKey: CustomEndpointSettings.baseURLKey)
        } else {
            UserDefaults.standard.removeObject(forKey: CustomEndpointSettings.baseURLKey)
        }
        super.tearDown()
    }

    /// The point of the whole design: this provider is private only while it
    /// points somewhere the user controls.
    func testPrivacyFollowsTheConfiguredURL() {
        CustomEndpointSettings.baseURL = "http://192.168.1.42:1234/v1"
        XCTAssertTrue(ModelProvider.openAICompatible.isPrivateProvider)
        XCTAssertTrue(FortressMode.allowedProviders.contains(.openAICompatible))

        CustomEndpointSettings.baseURL = "https://api.some-vendor.com/v1"
        XCTAssertFalse(ModelProvider.openAICompatible.isPrivateProvider)
        XCTAssertFalse(FortressMode.allowedProviders.contains(.openAICompatible))

        CustomEndpointSettings.baseURL = ""
        XCTAssertFalse(ModelProvider.openAICompatible.isPrivateProvider)
    }

    func testUnconfiguredEndpointIsNotConfigured() {
        CustomEndpointSettings.baseURL = "   "
        XCTAssertFalse(CustomEndpointSettings.isConfigured)
        CustomEndpointSettings.baseURL = "http://localhost:1234/v1"
        XCTAssertTrue(CustomEndpointSettings.isConfigured)
    }

    func testDisplayLabelFallsBackToHost() {
        CustomEndpointSettings.baseURL = "http://192.168.1.42:1234/v1"
        UserDefaults.standard.removeObject(forKey: CustomEndpointSettings.labelKey)
        XCTAssertEqual(CustomEndpointSettings.displayLabel, "192.168.1.42")
    }
}

// MARK: - /v1/models payload parsing

final class OpenAICompatibleModelListTests: XCTestCase {

    private func parse(_ json: String) -> [String]? {
        CloudModelClient.parseModelListPayload(Data(json.utf8))
    }

    func testOpenAIEnvelope() {
        // What LM Studio, vLLM and llama-server return.
        XCTAssertEqual(
            parse("""
            {"object":"list","data":[
              {"id":"qwen3-1.7b-mlx","object":"model","owned_by":"organization_owner"},
              {"id":"text-embedding-nomic-embed-text-v1.5","object":"model"}
            ]}
            """),
            ["qwen3-1.7b-mlx", "text-embedding-nomic-embed-text-v1.5"]
        )
    }

    func testBareArrayShapes() {
        XCTAssertEqual(parse(#"[{"id":"a"},{"id":"b"}]"#), ["a", "b"])
        XCTAssertEqual(parse(#"["a","b"]"#), ["a", "b"])
        XCTAssertEqual(parse(#"{"models":[{"name":"a"}]}"#), ["a"])
    }

    func testRejectsNonModelPayloads() {
        XCTAssertNil(parse(#"{"error":{"message":"nope"}}"#))
        XCTAssertNil(parse("not json"))
    }

    func testErrorMessageExtraction() {
        XCTAssertEqual(
            CloudModelClient.customEndpointErrorMessage(from: Data("""
            {"error":{"message":"Model unloaded","type":"invalid_request_error"}}
            """.utf8)),
            "Model unloaded"
        )
        XCTAssertEqual(
            CloudModelClient.customEndpointErrorMessage(from: Data(#"{"detail":"No model loaded"}"#.utf8)),
            "No model loaded"
        )
        XCTAssertEqual(
            CloudModelClient.customEndpointErrorMessage(from: Data("plain text failure".utf8)),
            "plain text failure"
        )
    }

    /// 400/422 means "I don't understand a field" and earns one retry without
    /// the optional extras; 404 is a wrong path and must not loop.
    func testRetryHeuristic() {
        XCTAssertTrue(CloudModelClient.suggestsUnsupportedRequestField(400))
        XCTAssertTrue(CloudModelClient.suggestsUnsupportedRequestField(422))
        XCTAssertFalse(CloudModelClient.suggestsUnsupportedRequestField(404))
        XCTAssertFalse(CloudModelClient.suggestsUnsupportedRequestField(500))
    }
}

// MARK: - Request building

final class CustomEndpointMessageBuildingTests: XCTestCase {

    func testSystemPromptAndPlainTurn() {
        let messages = CloudModelClient.buildCustomEndpointMessages(
            prompt: "hello",
            history: [],
            imageData: nil,
            imageDataArray: [],
            systemPrompt: "",
            tools: []
        )
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[1]["role"] as? String, "user")
        XCTAssertEqual(messages[1]["content"] as? String, "hello")
    }

    func testImagesBecomeContentBlocks() {
        let messages = CloudModelClient.buildCustomEndpointMessages(
            prompt: "what is this?",
            history: [],
            imageData: Data([0xFF, 0xD8, 0xFF]),
            imageDataArray: [],
            systemPrompt: "",
            tools: []
        )
        let blocks = messages.last?["content"] as? [[String: Any]]
        XCTAssertEqual(blocks?.count, 2)
        XCTAssertEqual(blocks?.first?["type"] as? String, "text")
        XCTAssertEqual(blocks?.last?["type"] as? String, "image_url")
        let url = (blocks?.last?["image_url"] as? [String: Any])?["url"] as? String
        XCTAssertEqual(url?.hasPrefix("data:image/jpeg;base64,"), true)
    }
}
