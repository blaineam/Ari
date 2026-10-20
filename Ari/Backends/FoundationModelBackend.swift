//
//  FoundationModelBackend.swift
//  Ari
//
//  ChatModelBackend implementation on top of Apple's FoundationModels
//  framework (iOS 26 / macOS 26). Uses SystemLanguageModel.default with a
//  LanguageModelSession rebuilt from the conversation transcript, and
//  converts the framework's cumulative streaming snapshots into deltas.
//
//  Image attachments take one of two paths, chosen at runtime:
//
//    * NATIVE (OS 27 SDK + a model reporting `.vision`): the image itself is
//      handed to the model via `Attachment`, so it reasons over pixels.
//    * VISION-ASSISTED (OS 26, or a model without `.vision`): the image is
//      described on-device with the Vision framework and folded into the
//      prompt as text.
//
//  Both stay entirely on device. See docs/APPLE_INTELLIGENCE_VISION.md for the
//  measured token costs and the verification trail.
//

import Foundation
import CoreGraphics
import ImageIO

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
final class FoundationModelBackend: ChatModelBackend {

    var displayName: String { "Apple Intelligence" }

    private let model = SystemLanguageModel.default

    /// Vision preprocessor used to describe attached images. Injectable so
    /// tests can supply a deterministic builder instead of running real OCR.
    private let imageContextBuilder: VisionImageContextBuilding

    /// Test seam: pins `availability` so the unavailable path is deterministic
    /// whatever the host's Apple Intelligence state. Always nil in the app.
    private let availabilityOverride: ChatBackendAvailability?

    init(
        imageContextBuilder: VisionImageContextBuilding = VisionImageContextBuilder(),
        availabilityOverride: ChatBackendAvailability? = nil
    ) {
        self.imageContextBuilder = imageContextBuilder
        self.availabilityOverride = availabilityOverride
    }

    /// Whether the system model can consume the pixels directly.
    ///
    /// Three independent conditions must all hold, and each can fail on its
    /// own, so this is a runtime query rather than a constant:
    ///
    ///   1. The app must be *compiled* against an SDK that has `Attachment`.
    ///      `canImport(_version:)` discriminates: the FoundationModels module
    ///      is 1.5.2 in the OS 26 SDK and 2.0.59 in the OS 27 SDK.
    ///   2. The device must be *running* OS 27 or later.
    ///   3. The model must actually report the `.vision` capability. Apple
    ///      exposes this explicitly (`SystemLanguageModel.capabilities`), so
    ///      there is no need to infer it from the OS version — and inferring
    ///      it would be wrong, since capabilities can differ by device.
    ///
    /// Anything short of all three degrades to the Vision-assisted path, which
    /// still works and is still fully on-device.
    var imageSupport: ChatBackendImageSupport {
        #if canImport(FoundationModels, _version: 2.0)
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            if model.capabilities.contains(.vision) { return .native }
        }
        #endif
        return .visionAssisted
    }

    var availability: ChatBackendAvailability {
        if let availabilityOverride { return availabilityOverride }
        // Screenshot mode: present Apple Intelligence as ready (App Store frames must not show the capture
        // machine's hardware limits, e.g. a virtual Mac with no Apple Intelligence). Never active outside -AriScreenshotMode.
        if AriScreenshotMode.isActive { return .available }
        return Self.map(model.availability)
    }

    /// The framework's availability in Ari's terms.
    static func map(_ availability: SystemLanguageModel.Availability) -> ChatBackendAvailability {
        switch availability {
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

                    let session = Self.makeSession(
                        history: history,
                        instructions: instructions ?? AriPersona.instructions,
                        tools: await AriFoundationModelTools.sessionTools()
                    )

                    // Native attachments when the model can see pixels;
                    // otherwise describe the images with Vision and send text.
                    let stream: LanguageModelSession.ResponseStream<String>
                    #if canImport(FoundationModels, _version: 2.0)
                    if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *),
                       self.imageSupport == .native,
                       case let attachments = await self.attachableImages(images),
                       !attachments.isEmpty {
                        stream = session.streamResponse {
                            prompt
                            for attachment in attachments {
                                Attachment(attachment.image, orientation: attachment.orientation)
                            }
                        }
                    } else {
                        stream = session.streamResponse(
                            to: await self.composePrompt(prompt, images: images)
                        )
                    }
                    #else
                    stream = session.streamResponse(
                        to: await self.composePrompt(prompt, images: images)
                    )
                    #endif

                    // streamResponse yields cumulative snapshots of the
                    // response so far; convert them into deltas.
                    var previous = ""
                    for try await snapshot in stream {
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

    // MARK: - Native image attachments (OS 27+)

    #if canImport(FoundationModels, _version: 2.0)

    /// A decoded attachment plus the EXIF orientation it should be displayed
    /// at. Passing orientation matters: the framework transforms the image
    /// before handing it to the model, and a sideways photo reads as a
    /// sideways scene.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    struct AttachableImage {
        let image: CGImage
        let orientation: CGImagePropertyOrientation?
    }

    /// Decode attached JPEG data into images the model can consume, capped so
    /// attachments cannot crowd out the conversation.
    ///
    /// Measured on macOS 27.0 (see docs/APPLE_INTELLIGENCE_VISION.md): the
    /// framework downscales internally, so one image costs a *bounded*
    /// ~147–195 tokens no matter its resolution — a 4032x3024 photo costs the
    /// same as a 1024x1024 one — and cost is exactly linear in count. That
    /// makes a simple count cap the right control, unlike the OCR path where
    /// the text is unbounded.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    func attachableImages(_ images: [Data]) async -> [AttachableImage] {
        guard !images.isEmpty else { return [] }
        return images.prefix(Self.maxNativeAttachments).compactMap(Self.decode(_:))
    }

    /// Upper bound on images per turn. At the measured ~195 tokens each this
    /// is ~1,560 tokens of the 8,192-token window, leaving ample room for
    /// instructions, history and the response.
    static let maxNativeAttachments = 8

    /// Decode JPEG data to a `CGImage`, preserving any EXIF orientation.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    static func decode(_ data: Data) -> AttachableImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(
                  data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        var orientation: CGImagePropertyOrientation?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let raw = props[kCGImagePropertyOrientation] as? UInt32 {
            orientation = CGImagePropertyOrientation(rawValue: raw)
        }
        return AttachableImage(image: image, orientation: orientation)
    }

    #endif

    // MARK: - Image preprocessing (Vision-assisted fallback)

    /// Run Vision over `images` and prepend the resulting descriptions to the
    /// user's prompt. Returns `prompt` unchanged when there are no images.
    ///
    /// The system model has a small window shared between input and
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

    /// Reserve of the context window (read at runtime from `contextSize` —
    /// measured 4,096 on OS 26, 8,192 on OS 27) left free for instructions,
    /// prior turns and the model's own response.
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
    static func makeSession(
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
            // Prior turns' images are not re-sent: re-attaching every past
            // image would grow the prompt without bound, and on the fallback
            // path would mean re-running OCR over the whole conversation on
            // every send. The turn is annotated instead, so a follow-up like
            // "what about the second one?" still has a referent and the model
            // knows that detail is no longer in front of it.
            //
            // Wording is deliberately neutral about *how* the image was
            // conveyed, since that differs between the native and
            // Vision-assisted paths.
            var content = message.content
            if message.role == .user, !message.images.isEmpty {
                let count = message.images.count
                content += "\n\n(This turn included \(count) attached image\(count == 1 ? "" : "s"), no longer available in full detail.)"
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
    static func friendlyError(_ error: Error) -> Error {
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
