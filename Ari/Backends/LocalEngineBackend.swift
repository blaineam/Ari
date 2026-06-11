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
    ///   used), falling back to the bundled Gemma model.
    init(modelName: String? = nil) {
        self.modelName = modelName
            ?? UserDefaults.standard.string(forKey: "AppIntentsModel")
            ?? "gemma-4-e2b-it-4bit"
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

    /// Resolve the on-disk directory for a local MLX model: bundled model
    /// first, then downloaded models via the centralized resolver.
    static func resolveModelPath(for modelName: String) -> String? {
        if modelName == "gemma-4-e2b-it-4bit",
           let bundlePath = Bundle.main.path(forResource: "gemma-4-e2b-it-4bit", ofType: nil) {
            return bundlePath
        }
        if let resolved = MLXModelDownloader.resolveModelDirectory(modelName) {
            return resolved.path
        }
        // Fall back to the bundled model so the backend keeps working when a
        // previously selected downloaded model has been deleted.
        if modelName != "gemma-4-e2b-it-4bit",
           let bundlePath = Bundle.main.path(forResource: "gemma-4-e2b-it-4bit", ofType: nil) {
            return bundlePath
        }
        return nil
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
