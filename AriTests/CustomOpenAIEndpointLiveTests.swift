//
//  CustomOpenAIEndpointLiveTests.swift
//  AriTests
//
//  Drives the SHIPPING client against a real OpenAI-compatible server on
//  localhost — LM Studio by default. Unit tests cover the parsing; this covers
//  the part only a real server can prove: that the request Ari builds is one
//  LM Studio accepts, and that its SSE stream is one Ari can read.
//
//  Skipped (not failed) when nothing is listening, so CI and other machines
//  stay green.
//

import XCTest
@testable import Ari

final class CustomOpenAIEndpointLiveTests: XCTestCase {

    /// Override with ARI_TEST_OPENAI_ENDPOINT to point at vLLM, llama-server, …
    private var baseURL: String {
        ProcessInfo.processInfo.environment["ARI_TEST_OPENAI_ENDPOINT"]
            ?? "http://localhost:1234/v1"
    }

    private func requireServer() async throws -> [String] {
        let client = CloudModelClient()
        guard let models = try? await client.fetchOpenAICompatibleModelsThrowing(
            baseURL: baseURL, apiKey: ""
        ), !models.isEmpty else {
            throw XCTSkip("No OpenAI-compatible server with models at \(baseURL)")
        }
        return models
    }

    func testDiscoversModels() async throws {
        let models = try await requireServer()
        XCTAssertFalse(models.isEmpty)
        // Every id must be usable as a `model` field verbatim.
        for id in models {
            XCTAssertFalse(id.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    /// A chat model, skipping embedding-only entries the server also lists.
    private func chatModel(from models: [String]) throws -> String {
        guard let model = models.first(where: { !$0.lowercased().contains("embed") }) else {
            throw XCTSkip("Server has no chat model loaded")
        }
        return model
    }

    func testStreamingTurnReturnsText() async throws {
        let models = try await requireServer()
        let model = try chatModel(from: models)

        let client = CloudModelClient()
        let reply = try await client.makeCustomOpenAIRequestStreaming(
            prompt: "Reply with exactly the word: PONG",
            model: model,
            baseURL: baseURL,
            apiKey: "",
            systemPrompt: "You answer in one word."
        )

        XCTAssertFalse(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertNotEqual(reply, "...", "Stream produced no content")
        // The streaming parser must have published progressively, not just once
        // at the end — `output` is what the chat UI renders.
        XCTAssertFalse(client.output.isEmpty)
    }

    func testNonStreamingTurnReturnsText() async throws {
        let models = try await requireServer()
        let model = try chatModel(from: models)

        let client = CloudModelClient()
        let reply = try await client.makeCustomOpenAIRequest(
            prompt: "Reply with exactly the word: PONG",
            model: model,
            baseURL: baseURL,
            apiKey: "",
            systemPrompt: "You answer in one word."
        )
        XCTAssertFalse(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Servers disagree about an unknown model id: vLLM and llama-server 404,
    /// while **LM Studio answers with whatever it has loaded** (verified against
    /// LM Studio 0.4.21 — the reply's `model` field came back as the loaded
    /// identifier, not the one requested). Both are acceptable; what is NOT
    /// acceptable is Ari reporting the requested id as if it had answered.
    func testUnknownModelEitherErrorsOrReportsWhatActuallyAnswered() async throws {
        let requested = "definitely-not-a-real-model-id"
        _ = try await requireServer()
        let client = CloudModelClient()
        do {
            let reply = try await client.makeCustomOpenAIRequestStreaming(
                prompt: "hello",
                model: requested,
                baseURL: baseURL,
                apiKey: ""
            )
            // Server substituted. Ari must know which model really replied.
            XCTAssertFalse(reply.isEmpty)
            XCTAssertNotNil(client.lastServedModel, "Server substituted a model but Ari didn't record which")
            XCTAssertNotEqual(client.lastServedModel, requested)
        } catch let error as ModelError {
            // Server refused. The message must say something useful.
            let text = error.errorDescription ?? ""
            XCTAssertFalse(text.isEmpty)
            XCTAssertTrue(
                text.lowercased().contains("model") || text.lowercased().contains("not found"),
                "Unhelpful error: \(text)"
            )
        }
    }

    /// The happy path must also record the served model, so the chat can label
    /// the reply with the model that produced it.
    func testServedModelIsRecordedOnASuccessfulTurn() async throws {
        let models = try await requireServer()
        let model = try chatModel(from: models)
        let client = CloudModelClient()
        _ = try await client.makeCustomOpenAIRequestStreaming(
            prompt: "Say OK.",
            model: model,
            baseURL: baseURL,
            apiKey: ""
        )
        XCTAssertNotNil(client.lastServedModel)
    }

    /// Native tool calling: the server should either honour `tools` or reject
    /// the field — and Ari must survive both without failing the turn.
    func testToolsRequestSurvivesEitherWay() async throws {
        let models = try await requireServer()
        let model = try chatModel(from: models)

        let tools: [[String: Any]] = [[
            "type": "function",
            "function": [
                "name": "get_time",
                "description": "Get the current time",
                "parameters": ["type": "object", "properties": [:] as [String: Any]]
            ]
        ]]

        let client = CloudModelClient()
        let reply = try await client.makeCustomOpenAIRequestStreaming(
            prompt: "What time is it? Use the tool.",
            model: model,
            baseURL: baseURL,
            apiKey: "",
            tools: tools
        )
        XCTAssertFalse(reply.isEmpty)
    }
}
