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
