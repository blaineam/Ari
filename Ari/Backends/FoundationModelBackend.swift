//
//  FoundationModelBackend.swift
//  Ari
//
//  ChatModelBackend implementation on top of Apple's FoundationModels
//  framework (iOS 26 / macOS 26). Uses SystemLanguageModel.default with a
//  LanguageModelSession rebuilt from the conversation transcript, and
//  converts the framework's cumulative streaming snapshots into deltas.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
final class FoundationModelBackend: ChatModelBackend {

    var displayName: String { "Apple Intelligence" }

    private let model = SystemLanguageModel.default

    var availability: ChatBackendAvailability {
        switch model.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled:
                return .unavailable(.appleIntelligenceNotEnabled)
            case .modelNotReady:
                return .unavailable(.modelNotReady)
            @unknown default:
                return .unavailable(.other("The Apple Intelligence model is currently unavailable."))
            }
        }
    }

    func streamResponse(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard self.availability.isAvailable else {
                        if case .unavailable(let reason) = self.availability {
                            throw ChatBackendError.unavailable(reason)
                        }
                        throw ChatBackendError.unavailable(.other("Apple Intelligence is unavailable."))
                    }

                    let session = Self.makeSession(
                        history: history,
                        instructions: instructions ?? AriPersona.instructions
                    )

                    // streamResponse yields cumulative snapshots of the
                    // response so far; convert them into deltas.
                    var previous = ""
                    for try await snapshot in session.streamResponse(to: prompt) {
                        let current = snapshot.content
                        if current.hasPrefix(previous) {
                            let delta = String(current.dropFirst(previous.count))
                            if !delta.isEmpty { continuation.yield(delta) }
                        } else {
                            // Snapshot was rewritten (rare); resend it whole.
                            continuation.yield(current)
                        }
                        previous = current
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.friendlyError(error))
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Session construction

    /// Build a session seeded with the persona instructions and the prior
    /// conversation turns, so multi-turn context survives across calls.
    private static func makeSession(
        history: [ChatBackendMessage],
        instructions: String
    ) -> LanguageModelSession {
        guard !history.isEmpty else {
            return LanguageModelSession(instructions: instructions)
        }

        var entries: [Transcript.Entry] = []
        entries.append(.instructions(Transcript.Instructions(
            segments: [.text(Transcript.TextSegment(content: instructions))],
            toolDefinitions: []
        )))
        for message in history {
            let segments: [Transcript.Segment] = [.text(Transcript.TextSegment(content: message.content))]
            switch message.role {
            case .user:
                entries.append(.prompt(Transcript.Prompt(segments: segments)))
            case .assistant:
                entries.append(.response(Transcript.Response(assetIDs: [], segments: segments)))
            }
        }
        return LanguageModelSession(transcript: Transcript(entries: entries))
    }

    // MARK: - Error mapping

    /// Map FoundationModels errors to friendly, user-facing messages.
    private static func friendlyError(_ error: Error) -> Error {
        if let backendError = error as? ChatBackendError {
            return backendError
        }
        if let generationError = error as? LanguageModelSession.GenerationError {
            switch generationError {
            case .guardrailViolation:
                return ChatBackendError.message("Apple Intelligence declined to respond to this request because of its safety guardrails. Try rephrasing, or switch to a different model.")
            case .exceededContextWindowSize:
                return ChatBackendError.message("This conversation is too long for the Apple Intelligence on-device model. Start a new conversation to continue.")
            case .assetsUnavailable:
                return ChatBackendError.message(ChatBackendUnavailableReason.modelNotReady.userMessage)
            case .unsupportedLanguageOrLocale:
                return ChatBackendError.message("Apple Intelligence doesn't support this language yet. Try a different model.")
            case .rateLimited:
                return ChatBackendError.message("Apple Intelligence is rate-limiting requests right now. Wait a moment and try again.")
            default:
                return ChatBackendError.message("Apple Intelligence could not complete the request: \(generationError.localizedDescription)")
            }
        }
        return error
    }
}
#endif
