//
//  PhotoInfill.swift
//  Ari
//
//  Repainting part of a picture, on whichever image model is selected.
//
//  The editor's generative step was written against Draw Things because that
//  was the only local generator — the same mistake the Film Studio made, and
//  the same fix: follow the app's own model selection, and let it be pinned
//  when somebody wants a particular one.
//
//  The providers do not agree on what "repaint this bit" means, and pretending
//  they do would be worse than saying so. Draw Things and OpenAI take a mask
//  and repaint inside it, keeping the rest of the frame as context. Grok and
//  Gemini take an image and an instruction and hand back a whole new picture.
//  For those, the selection's bounding box is sent on its own and the result is
//  composited back through the brush's soft edge — which confines the change to
//  what was marked, but cannot give the model the context it is not being sent.
//  The interface says which of the two is about to happen.
//

import Foundation
import CoreGraphics

enum PhotoInfillEngine: String, Codable, CaseIterable, Identifiable, Sendable {

    case followsChat
    case drawThings
    case openAI
    case grok
    case gemini

    var id: String { rawValue }

    var label: String {
        switch self {
        case .followsChat: return "Selected model"
        case .drawThings: return "Draw Things"
        case .openAI: return "GPT Image"
        case .grok: return "Grok Imagine"
        case .gemini: return "Gemini Image"
        }
    }

    /// Whether the provider repaints inside a mask, or replaces what it is sent.
    ///
    /// The difference is not cosmetic: a masked repaint sees the whole region
    /// and changes only the marked part of it, so a patched sky matches the sky
    /// around it. A whole-image edit sees only what it is given, so the crop is
    /// the entire world as far as the model is concerned.
    var takesAMask: Bool {
        switch self {
        case .drawThings, .openAI: return true
        case .grok, .gemini, .followsChat: return false
        }
    }

    var provider: ModelProvider? {
        switch self {
        case .openAI: return .openai
        case .grok: return .grok
        case .gemini: return .gemini
        case .drawThings: return .drawThings
        case .followsChat: return nil
        }
    }
}

enum PhotoInfillResolver {

    static func resolve(_ engine: PhotoInfillEngine) -> PhotoInfillEngine {
        guard engine == .followsChat else { return engine }
        return fromSelection()
    }

    /// What the app's model selection means for image editing.
    ///
    /// Through `ModelProvider`, never through its spelling — `@AppStorage`
    /// stores display strings ("Grok", "Gemini"), and matching lowercase
    /// identifiers against those is how the Film Studio silently fell back to
    /// Draw Things for every film.
    static func fromSelection() -> PhotoInfillEngine {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "UseSelectedModel"),
              let raw = defaults.string(forKey: "SelectedCloudProvider"),
              let provider = ModelProvider(rawValue: raw)
        else { return .drawThings }

        switch provider {
        case .openai: return .openAI
        case .grok: return .grok
        case .gemini: return .gemini
        default: return .drawThings
        }
    }

    static func description(of engine: PhotoInfillEngine) -> String {
        guard engine == .followsChat else { return engine.label }
        return "Selected model — \(fromSelection().label)"
    }

    /// The credential for a resolved engine, or nil when there isn't one.
    ///
    /// Grok goes through the app's own resolver because it has two credentials
    /// — a console key and a SuperGrok session — and reading the keychain
    /// directly is how the Film Studio told SuperGrok users their key was
    /// invalid.
    static func credential(for engine: PhotoInfillEngine) -> String? {
        switch engine {
        case .drawThings, .followsChat:
            return nil
        case .openAI:
            return KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey)
        case .gemini:
            return KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey)
        case .grok:
            return GrokCredentialResolver.bearerTokenSync()
        }
    }

    /// Why an engine can't run, said in the words someone can act on.
    static func unavailableReason(for engine: PhotoInfillEngine) -> String? {
        let resolved = resolve(engine)
        guard resolved != .drawThings else { return nil }
        if let key = credential(for: resolved), !key.isEmpty { return nil }
        switch resolved {
        case .grok:
            return "No xAI credentials — add a console API key or sign in with SuperGrok in Settings."
        case .openAI:
            return "No OpenAI API key — add one in Settings."
        case .gemini:
            return "No Gemini API key — add one in Settings."
        default:
            return nil
        }
    }
}

// MARK: - Which model, not just which provider

/// The models an engine can be asked for, and the one it will use.
///
/// Choosing the provider is not choosing the model. Draw Things may have a
/// dozen checkpoints installed and only one of them worth using for inpainting;
/// OpenAI and Google each publish several image models at different prices. The
/// studios were reading a single global default for each and offering no way to
/// say otherwise without leaving the window — which is exactly the trip the
/// studios exist to avoid.
enum PhotoModelCatalog {

    struct Choice: Identifiable, Hashable {
        /// What gets sent to the provider.
        let id: String
        /// What the picker shows.
        let name: String
    }

    static func choices(for engine: PhotoInfillEngine) -> [Choice] {
        switch PhotoInfillResolver.resolve(engine) {
        case .drawThings:
            // Whatever the server actually has. A hard-coded list would go
            // stale the moment somebody installs a checkpoint.
            let catalog = DrawThingsGRPCClientV2.cachedCatalog()
            return (catalog?.models ?? []).map { Choice(id: $0.file, name: $0.name) }
        case .openAI:
            return ModelSelectionHelper.openAIModels
                .filter { $0.hasPrefix("gpt-image-") }
                .map { Choice(id: $0, name: ModelSelectionHelper.getDisplayName(for: $0, provider: .openai)) }
        case .grok:
            return ModelSelectionHelper.grokModels
                .filter { $0.hasPrefix("grok-imagine-image") }
                .map { Choice(id: $0, name: ModelSelectionHelper.getDisplayName(for: $0, provider: .grok)) }
        case .gemini:
            return ModelSelectionHelper.geminiModels
                .filter { $0.contains("-image") }
                .map { Choice(id: $0, name: ModelSelectionHelper.getDisplayName(for: $0, provider: .gemini)) }
        case .followsChat:
            return []
        }
    }

    /// Where a per-engine choice is remembered.
    ///
    /// Its own key rather than the app's global selection: the model you want
    /// for repainting a crease in a photograph is rarely the one you want for
    /// answering questions in chat, and overwriting the chat's choice from an
    /// editor would be a surprise.
    static func storageKey(for engine: PhotoInfillEngine) -> String {
        "PhotoStudio_Model_\(PhotoInfillResolver.resolve(engine).rawValue)"
    }

    /// The model the engine will actually use: the studio's own choice, then
    /// the app's selection, then whatever the provider lists first.
    static func selected(for engine: PhotoInfillEngine) -> String? {
        let resolved = PhotoInfillResolver.resolve(engine)
        let available = choices(for: engine)
        let defaults = UserDefaults.standard

        if let stored = defaults.string(forKey: storageKey(for: engine)),
           available.contains(where: { $0.id == stored }) {
            return stored
        }
        let fallbackKey: String
        switch resolved {
        case .drawThings: fallbackKey = "SelectedDrawThingsModel"
        case .openAI: fallbackKey = "SelectedOpenAIModel"
        case .grok: fallbackKey = "SelectedGrokModel"
        case .gemini: fallbackKey = "SelectedGeminiModel"
        case .followsChat: return nil
        }
        if let app = defaults.string(forKey: fallbackKey),
           available.contains(where: { $0.id == app }) {
            return app
        }
        return available.first?.id
    }

    static func choose(_ id: String, for engine: PhotoInfillEngine) {
        UserDefaults.standard.set(id, forKey: storageKey(for: engine))
    }
}
