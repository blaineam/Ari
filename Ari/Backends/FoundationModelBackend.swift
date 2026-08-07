//
//  FoundationModelBackend.swift
//  Ari
//
//  ChatModelBackend implementation on top of Apple's FoundationModels
//  framework (iOS 26 / macOS 26). Uses SystemLanguageModel.default with a
//  LanguageModelSession rebuilt from the conversation transcript, and
//  converts the framework's cumulative streaming snapshots into deltas.
//
//  Image attachments: the OS 26 SDK has no image-input API, so attachments are
//  described on-device with the Vision framework and folded into the prompt as
//  text. See VisionImageContext.swift and docs/APPLE_INTELLIGENCE_VISION.md for
//  the verification trail and the OS 27 migration path.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
final class FoundationModelBackend: ChatModelBackend {

    var displayName: String { "Apple Intelligence" }

    private let model = SystemLanguageModel.default

    /// Vision preprocessor used to describe attached images. Injectable so
    /// tests can supply a deterministic builder instead of running real OCR.
    private let imageContextBuilder: VisionImageContextBuilding

    init(imageContextBuilder: VisionImageContextBuilding = VisionImageContextBuilder()) {
        self.imageContextBuilder = imageContextBuilder
    }

    /// The OS 26 FoundationModels SDK has no image-input API: `Transcript.Segment`
    /// exposes only `.text` and `.structure`, and there is no `Attachment` type.
    /// (Native multimodal prompting — `Attachment` / `ImageAttachmentContent` /
    /// `Transcript.Segment.attachment(_:)` — is iOS/macOS 27.0 and later.)
    ///
    /// So images are described on-device with Vision and passed as text. When
    /// Ari adopts the OS 27 SDK this becomes a runtime check that reports
    /// `.native` on 27+ and `.visionAssisted` on 26.
    var imageSupport: ChatBackendImageSupport { .visionAssisted }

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
        streamResponse(to: prompt, images: [], history: history, instructions: instructions)
    }

    func streamResponse(
        to prompt: String,
        images: [Data],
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

                    // Describe attached images on-device with Vision and fold
                    // the description into the prompt. See VisionImageContext.swift
                    // for why this is text rather than a native attachment.
                    let composedPrompt = await self.composePrompt(prompt, images: images)

                    let session = Self.makeSession(
                        history: history,
                        instructions: instructions ?? AriPersona.instructions,
                        tools: await AriFoundationModelTools.sessionTools()
                    )

                    // streamResponse yields cumulative snapshots of the
                    // response so far; convert them into deltas.
                    var previous = ""
                    for try await snapshot in session.streamResponse(to: composedPrompt) {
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

    // MARK: - Image preprocessing

    /// Run Vision over `images` and prepend the resulting descriptions to the
    /// user's prompt. Returns `prompt` unchanged when there are no images.
    ///
    /// The system model has a 4,096-token window shared between input and
    /// output, so the description is budgeted rather than dumped in wholesale.
    /// On 26.4+ the allowance is derived from the real tokenizer and the
    /// model's actual remaining window; on 26.0–26.3 the static character
    /// heuristic in `VisionImagePromptAssembler` is the only guard.
    func composePrompt(_ prompt: String, images: [Data]) async -> String {
        guard !images.isEmpty else { return prompt }

        var budget = VisionImagePromptAssembler.defaultCharacterBudget
        if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
            // Where the real tokenizer is available, size the character budget
            // against the model's actual remaining window rather than the
            // static heuristic.
            budget = await Self.characterBudget(for: prompt, model: model, default: budget)
        }

        return await VisionImagePromptAssembler.compose(
            prompt: prompt,
            images: images,
            builder: imageContextBuilder,
            characterBudget: budget
        )
    }

    /// Reserve of the 4,096-token window left free for instructions, prior
    /// turns and the model's own response.
    static let reservedTokenBudget = 2_600

    /// How many characters of Vision context we can afford, given how many
    /// tokens the user's own prompt already costs.
    ///
    /// Measures the prompt with the real tokenizer, subtracts it and the
    /// reserve from the model's window, then converts the remaining token
    /// allowance to characters at ~3.5 chars/token (Apple's stated ratio for
    /// Latin-alphabet languages). Falls back to the static budget if
    /// `tokenCount` fails for any reason.
    @available(iOS 26.4, macOS 26.4, visionOS 26.4, *)
    static func characterBudget(
        for prompt: String,
        model: SystemLanguageModel,
        default fallback: Int
    ) async -> Int {
        guard let promptTokens = try? await model.tokenCount(for: prompt) else {
            return fallback
        }
        let remaining = model.contextSize - reservedTokenBudget - promptTokens
        guard remaining > 0 else { return minimumCharacterBudget }
        return max(minimumCharacterBudget, min(fallback, Int(Double(remaining) * 3.5)))
    }

    /// Never shrink the Vision context below this — under roughly this size the
    /// description stops being useful and the user is better served by the
    /// "couldn't extract anything" path.
    static let minimumCharacterBudget = 400

    // MARK: - Session construction

    /// Build a session seeded with the persona instructions and the prior
    /// conversation turns, so multi-turn context survives across calls.
    private static func makeSession(
        history: [ChatBackendMessage],
        instructions: String,
        tools: [any Tool]
    ) -> LanguageModelSession {
        // Tools are resolved by the caller on the main actor — see
        // AriFoundationModelTools.sessionTools().
        guard !history.isEmpty else {
            return tools.isEmpty
                ? LanguageModelSession(instructions: instructions)
                : LanguageModelSession(tools: tools, instructions: instructions)
        }

        var entries: [Transcript.Entry] = []
        entries.append(.instructions(Transcript.Instructions(
            segments: [.text(Transcript.TextSegment(content: instructions))],
            toolDefinitions: []
        )))
        for message in history {
            // Prior turns are not re-analyzed with Vision — that would mean
            // re-running OCR over the whole conversation on every send. Instead
            // the turn is annotated so a follow-up like "what about the second
            // one?" still has a referent, and the model knows the detail is no
            // longer in context.
            var content = message.content
            if message.role == .user, !message.images.isEmpty {
                let count = message.images.count
                content += "\n\n(This turn included \(count) attached image\(count == 1 ? "" : "s"), described earlier in the conversation.)"
            }
            let segments: [Transcript.Segment] = [.text(Transcript.TextSegment(content: content))]
            switch message.role {
            case .user:
                entries.append(.prompt(Transcript.Prompt(segments: segments)))
            case .assistant:
                entries.append(.response(Transcript.Response(assetIDs: [], segments: segments)))
            }
        }
        // Tools MUST be passed here too. Building the session from a transcript
        // without them meant Apple Intelligence had its full toolset on the
        // first turn of a conversation and none on every turn after, so it began
        // refusing things it had just offered to do. Each refusal is then stored
        // as an assistant turn and replayed into the next transcript, which
        // teaches it to keep refusing — the "everything becomes I cannot once
        // one message is refused" behaviour.
        return tools.isEmpty
            ? LanguageModelSession(transcript: Transcript(entries: entries))
            : LanguageModelSession(tools: tools, transcript: Transcript(entries: entries))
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
