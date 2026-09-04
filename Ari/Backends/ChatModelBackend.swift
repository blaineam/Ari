//
//  ChatModelBackend.swift
//  Ari
//
//  A small, swappable abstraction over chat-capable language models.
//  The shape of this protocol deliberately mirrors the OS 27 `LanguageModel`
//  any-provider protocol (streamed response over a transcript + availability)
//  so the fall migration is a thin adapter rather than a rewrite.
//

import Foundation

// MARK: - Transcript types

/// A single prior turn in a chat transcript handed to a backend.
struct ChatBackendMessage: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case user
        case assistant
    }

    var role: Role
    var content: String
    /// JPEG data for images attached to this turn, in attachment order.
    /// Empty for assistant turns and for text-only user turns.
    var images: [Data]

    init(role: Role, content: String, images: [Data] = []) {
        self.role = role
        self.content = content
        self.images = images
    }

    /// Map Ari's existing `Chat` history entries into backend messages.
    static func from(_ chats: [Chat]) -> [ChatBackendMessage] {
        chats.map { chat in
            ChatBackendMessage(
                role: chat.role == .user ? .user : .assistant,
                content: chat.content,
                images: chat.imageDataArray ?? []
            )
        }
    }
}

// MARK: - Image input capability

/// How — and whether — a backend can accept image attachments.
///
/// This is deliberately three-valued rather than a `Bool`. "The model reads the
/// pixels" and "the image is described to a text-only model by Vision" produce
/// very different answer quality, and the UI needs to be able to tell the user
/// which one they are getting instead of quietly degrading.
enum ChatBackendImageSupport: Equatable, Sendable {
    /// The backend cannot accept images at all; attachments must be blocked.
    case unsupported
    /// The model itself consumes the image (a true vision/multimodal model).
    case native
    /// The image is analyzed on-device with the Vision framework and passed to
    /// a text-only model as a description.
    case visionAssisted

    var acceptsImages: Bool { self != .unsupported }

    /// Short user-facing explanation of what will happen to an attached image.
    /// Nil when there is nothing worth saying (native support is the norm).
    var userExplanation: String? {
        switch self {
        case .unsupported:
            return nil
        case .native:
            return nil
        case .visionAssisted:
            return String(localized: "This on-device model can't see images directly. Attached images are analyzed on this device with Apple's Vision framework — text, tables, lists, barcodes and subject matter are extracted — and that description is sent to the model. Nothing leaves your device. For full image understanding, choose a cloud vision model.")
        }
    }
}

// MARK: - Availability

/// Why a backend can't currently serve requests.
enum ChatBackendUnavailableReason: Equatable, Sendable {
    /// Hardware can't run the model (no Apple Intelligence support).
    case deviceNotEligible
    /// The user has Apple Intelligence switched off in Settings.
    case appleIntelligenceNotEnabled
    /// The system model assets are still downloading / preparing.
    case modelNotReady
    /// The local inference engine has no model downloaded.
    case modelNotDownloaded
    /// Anything else (kept open for forward compatibility).
    case other(String)

    /// A short, user-facing explanation suitable for the chat UI and settings.
    var userMessage: String {
        switch self {
        case .deviceNotEligible:
            return String(localized: "Apple Intelligence is not supported on this device.")
        case .appleIntelligenceNotEnabled:
            return String(localized: "Apple Intelligence is turned off. Enable it in Settings → Apple Intelligence & Siri to use the system on-device model.")
        case .modelNotReady:
            return String(localized: "The Apple Intelligence model is still downloading or preparing. Try again in a little while.")
        case .modelNotDownloaded:
            return String(localized: "No local model is available. Go to Settings → Local Models to download one.")
        case .other(let detail):
            return detail
        }
    }
}

enum ChatBackendAvailability: Equatable, Sendable {
    case available
    case unavailable(ChatBackendUnavailableReason)

    var isAvailable: Bool { self == .available }

    /// User-facing status line ("Ready", or the unavailability explanation).
    var statusDescription: String {
        switch self {
        case .available: return String(localized: "Ready")
        case .unavailable(let reason): return reason.userMessage
        }
    }
}

// MARK: - Errors

enum ChatBackendError: LocalizedError, Equatable {
    case unavailable(ChatBackendUnavailableReason)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason.userMessage
        case .message(let text): return text
        }
    }
}

// MARK: - Backend protocol

/// A swappable chat-model backend: streamed response for a transcript,
/// an availability state, and a display name.
protocol ChatModelBackend {
    /// Human-readable name shown in the UI ("Apple Intelligence", "Gemma 4 E2B", ...).
    var displayName: String { get }

    /// Current availability of this backend. Must be cheap to read and must
    /// never trigger a model load or download.
    var availability: ChatBackendAvailability { get }

    /// Whether this backend accepts image attachments, and by what mechanism.
    /// Defaults to `.unsupported` so a backend must opt in deliberately.
    var imageSupport: ChatBackendImageSupport { get }

    /// Stream a response to `prompt` with `images` (JPEG data) attached to the
    /// current turn. Backends whose `imageSupport` is `.unsupported` may ignore
    /// `images`; the default implementation does exactly that.
    func streamResponse(
        to prompt: String,
        images: [Data],
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error>

    /// Stream a response to `prompt` given the prior turns in `history`.
    /// Yields *deltas* (newly generated text), not cumulative snapshots.
    /// `instructions` carries the assistant persona/system prompt; backends
    /// that manage their own system prompt may ignore it.
    func streamResponse(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error>

    /// Single-turn convenience: produce the full response text. A default
    /// implementation assembles the stream; backends whose final output can
    /// differ from the raw streamed deltas (post-processing/cleanup) should
    /// implement this directly.
    func respond(
        to prompt: String,
        history: [ChatBackendMessage],
        instructions: String?
    ) async throws -> String
}

extension ChatModelBackend {
    /// Default: backends opt in to image input explicitly.
    var imageSupport: ChatBackendImageSupport { .unsupported }

    /// Default: ignore attachments and answer the text prompt. Backends that
    /// declare a non-`.unsupported` `imageSupport` must override this.
    func streamResponse(
        to prompt: String,
        images: [Data],
        history: [ChatBackendMessage],
        instructions: String?
    ) -> AsyncThrowingStream<String, Error> {
        streamResponse(to: prompt, history: history, instructions: instructions)
    }

    /// Default: run the stream to completion and return the assembled text.
    func respond(
        to prompt: String,
        history: [ChatBackendMessage] = [],
        instructions: String? = nil
    ) async throws -> String {
        var assembled = ""
        for try await delta in streamResponse(to: prompt, history: history, instructions: instructions) {
            assembled += delta
        }
        return assembled
    }
}

// MARK: - Persona

/// Ari's shared assistant persona. This is the same system prompt the cloud
/// clients use (see ModelClients.swift), so the assistant sounds consistent
/// regardless of which backend answers.
enum AriPersona {
    static let instructions = "You are a helpful assistant named Ari."
}

// MARK: - Backend selection

/// Picks the chat backend at runtime: Apple's on-device foundation model when
/// available, otherwise Ari's existing local MLX inference engine.
enum ChatBackendSelector {
    /// Generic selection rule, kept pure so it is unit-testable with mocks.
    static func selectBackend(
        preferred: ChatModelBackend,
        fallback: ChatModelBackend
    ) -> ChatModelBackend {
        preferred.availability.isAvailable ? preferred : fallback
    }

    /// The Foundation Models backend, if this OS/SDK supports it at all
    /// (regardless of current availability). Nil on platforms without the
    /// FoundationModels framework.
    static func foundationModelsBackend() -> ChatModelBackend? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            return FoundationModelBackend()
        }
        #endif
        return nil
    }

    /// True when this OS/SDK has the FoundationModels framework.
    static var supportsFoundationModels: Bool {
        foundationModelsBackend() != nil
    }

    /// Default backend for single-turn requests (Siri / Shortcuts / fallback):
    /// the system foundation model when it is available, otherwise the
    /// existing local engine.
    static func defaultBackend() -> ChatModelBackend {
        if let foundation = foundationModelsBackend(), foundation.availability.isAvailable {
            return foundation
        }
        return LocalEngineBackend()
    }
}
