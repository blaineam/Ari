//
//  LocalEngineBackend.swift
//  Ari
//
//  ChatModelBackend adapter over Ari's existing on-device inference engine
//  (the MLX-backed `LLM` class in Local/LLM.swift). Keeps the current local
//  models usable through the same protocol as the Apple Foundation Models
//  backend, and serves as the automatic fallback when Apple Intelligence is
//  unavailable.
//

import Foundation

final class LocalEngineBackend: ChatModelBackend {

    /// MLX model directory name (e.g. "gemma-4-e2b-it-4bit").
    private let modelName: String

    /// - Parameter modelName: the local model to use. Defaults to the model
    ///   configured for App Intents (same default the Siri path has always
    ///   used), falling back to the recommended on-device model name.
    init(modelName: String? = nil) {
        self.modelName = modelName
            ?? UserDefaults.standard.string(forKey: "AppIntentsModel")
            ?? MLXModelRegistry.recommendedLocalModelName
    }

    var displayName: String {
        modelName
            .replacingOccurrences(of: "-4bit", with: "")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
    }

    var availability: ChatBackendAvailability {
        Self.resolveModelPath(for: modelName) != nil
            ? .available
            : .unavailable(.modelNotDownloaded)
    }

    /// Resolve the on-disk directory for a local MLX model via the centralized
    /// resolver (mlx-models/ symlinks + Hub cache). Returns nil when the model
    /// isn't downloaded — the backend then reports `.modelNotDownloaded`, and
    /// the chat selector falls back to Apple Intelligence / cloud.
    static func resolveModelPath(for modelName: String) -> String? {
        MLXModelDownloader.resolveModelDirectory(modelName)?.path
    }

    /// Single-turn response using the engine's cleaned final output (the
    /// engine strips think-text and template tokens after generation, so the
    /// final text can differ from the raw streamed deltas).
    func respond(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) async throws -> String {
        guard let path = Self.resolveModelPath(for: modelName) else {
            throw ChatBackendError.unavailable(.modelNotDownloaded)
        }
        let chats = history.map { message in
            Chat(role: message.role == .user ? .user : .bot, content: message.content)
        }
        let llm = LLM(from: path, history: chats)
        await llm.awaitModelLoad()
        if let loadError = llm.modelLoadError {
            throw ChatBackendError.message(loadError)
        }
        guard llm.isModelLoaded else {
            throw ChatBackendError.unavailable(.modelNotDownloaded)
        }
        await llm.respond(to: prompt)
        return llm.output
    }

    func streamResponse(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error> {
        // Note: `instructions` is intentionally unused — the local engine's
        // chat templates carry their own persona system prompt (see
        // Template.gemma / Template.qwen35 in Local/LLM.swift).
        let modelName = self.modelName
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                guard let path = Self.resolveModelPath(for: modelName) else {
                    continuation.finish(throwing: ChatBackendError.unavailable(.modelNotDownloaded))
                    return
                }

                let chats = history.map { message in
                    Chat(role: message.role == .user ? .user : .bot, content: message.content)
                }
                let llm = LLM(from: path, history: chats)
                await llm.awaitModelLoad()

                if let loadError = llm.modelLoadError {
                    continuation.finish(throwing: ChatBackendError.message(loadError))
                    return
                }
                guard llm.isModelLoaded else {
                    continuation.finish(throwing: ChatBackendError.unavailable(.modelNotDownloaded))
                    return
                }

                // Forward the engine's token deltas straight to the stream.
                llm.update = { delta in
                    if let delta, !delta.isEmpty {
                        continuation.yield(delta)
                    }
                }
                await llm.respond(to: prompt)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
