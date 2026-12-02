//
//  FilmEngine.swift
//  Ari
//
//  Which thing actually renders a shot.
//
//  Films was written against Draw Things because that was the video generator
//  Ari had at the time, and it hard-coded it — so opening the studio with a
//  cloud video model selected in chat still sent every shot to a local gRPC
//  server, which is not what anyone picking Veo in the menu meant.
//
//  The fix is not a second model picker. A film follows the app's own model
//  selection by default, exactly the way a conversation does, and only carries
//  an explicit engine when someone deliberately pins one — so the usual case
//  needs no decision at all and the unusual one is still reachable.
//

import Foundation

enum FilmEngine: String, Codable, CaseIterable, Identifiable, Sendable {

    /// Whatever the app's model selection currently says. The default, and the
    /// only value that keeps the studio honest as the selection changes.
    case followsChat
    case drawThings
    case veo
    case grokImagine
    /// A video workflow on the person's own ComfyUI server.
    case comfyUI

    var id: String { rawValue }

    /// A film saved with an engine Ari no longer has — "sora", retired when
    /// OpenAI shut the Videos API down on September 24, 2026 — follows the
    /// chat selection instead of failing to decode. `StoryboardStore.load()`
    /// swallows a decode failure with `try?`, so an unknown value here would
    /// not just lose the engine choice; it would make the whole film vanish.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FilmEngine(rawValue: raw) ?? .followsChat
    }

    var label: String {
        switch self {
        case .followsChat: return String(localized: "Selected model")
        case .drawThings: return "Draw Things"
        case .veo: return "Gemini Omni"
        case .grokImagine: return "Grok Imagine"
        case .comfyUI: return "ComfyUI"
        }
    }

    /// True when the engine takes a starting frame, which is what the
    /// carry-the-last-frame continuity option depends on.
    var acceptsStartFrame: Bool { true }

    /// Whether putting dialogue in the prompt actually produces spoken words.
    ///
    /// Grok Imagine is on this list because it was observed doing it, not
    /// because xAI documents it — their video guide describes no audio control
    /// at all, and I marked it as unsupported on that basis and was wrong. The
    /// clip spoke the line. Absence from a doc is not evidence of absence from
    /// the model, and a warning that contradicts what the user just watched is
    /// worse than no warning.
    ///
    /// Draw Things stays off it for a reason that cannot be argued with: it
    /// returns frames, and frames have no sound.
    var speaksFromPrompt: Bool {
        switch self {
        case .veo, .grokImagine: return true
        case .drawThings, .followsChat, .comfyUI: return false
        }
    }

    /// Whether the engine takes a frame count and rate, or a duration in
    /// seconds. The cloud generators only accept seconds, so a shot's frames
    /// and frame rate become a length rather than a literal request.
    var wantsSeconds: Bool { self != .drawThings }
}

/// What the app's model selection resolves to for video.
///
/// Reads the same defaults the chat reads rather than keeping a second copy of
/// the decision. A selection that has nothing to do with video — a text model,
/// or no cloud provider at all — falls through to Draw Things, which is where
/// video generation lived before any of this and is still the only local
/// option.
enum FilmEngineResolver {

    static func resolve(_ engine: FilmEngine) -> FilmEngine {
        guard engine == .followsChat else { return engine }
        return fromSelection()
    }

    static func fromSelection() -> FilmEngine {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "UseSelectedModel") else { return .drawThings }

        // Through the enum, never through its spelling. `@AppStorage` writes a
        // RawRepresentable's rawValue, and these rawValues are display strings
        // — "Grok", "Gemini", "OpenAI" — so matching lowercase identifiers
        // against them silently never matched, and every film quietly fell back
        // to Draw Things with the picker cheerfully reporting it.
        guard let raw = defaults.string(forKey: "SelectedCloudProvider"),
              let provider = ModelProvider(rawValue: raw) else { return .drawThings }

        switch provider {
        case .comfyUI:
            // Only a workflow that ends in a video node makes a clip; a bare
            // checkpoint makes pictures, so it leaves films on Draw Things.
            return ComfyUISettings.selectionLooksLikeVideo(ComfyUISettings.selectedModel)
                ? .comfyUI : .drawThings
        case .gemini:
            // Only Omni Flash (Veo before it) makes video; Gemini's text and
            // image models do not, and silently sending a shot to one produces
            // a confusing failure rather than a clip.
            let model = defaults.string(forKey: "SelectedGeminiModel") ?? ""
            return ModelSelectionHelper.isGeminiVideoModel(model) ? .veo : .drawThings
        case .grok:
            let model = defaults.string(forKey: "SelectedGrokModel") ?? ""
            return model.contains("video") ? .grokImagine : .drawThings
        default:
            return .drawThings
        }
    }

    /// What the resolved engine will be called in the interface, so the studio
    /// can say "Selected model (Google Veo)" rather than leaving someone to
    /// guess which one that is.
    static func description(of engine: FilmEngine) -> String {
        guard engine == .followsChat else { return engine.label }
        return String(localized: "Selected model — \(fromSelection().label)")
    }

    /// The model identifier to send, for engines that take one.
    static func modelIdentifier(for engine: FilmEngine) -> String {
        let defaults = UserDefaults.standard
        switch engine {
        case .veo:
            let model = defaults.string(forKey: "SelectedGeminiModel") ?? ""
            return ModelSelectionHelper.isGeminiVideoModel(model) ? model : ModelSelectionHelper.geminiDefaultVideoModel
        case .grokImagine:
            let model = defaults.string(forKey: "SelectedGrokModel") ?? ""
            return model.contains("video") ? model : "grok-imagine-video"
        case .comfyUI:
            return ComfyUISettings.selectedModel
        default:
            return ""
        }
    }
}


// MARK: - Which model, not just which engine

/// The models a film engine can be asked for.
///
/// A film's Draw Things checkpoint was chosen once, silently, from the app's
/// global default at the moment the film was created — and there was no way to
/// change it afterwards without deleting the film. Video checkpoints differ
/// enormously in what they can do, so that is a decision worth being able to
/// revisit.
enum FilmModelCatalog {

    struct Choice: Identifiable, Hashable {
        let id: String
        let name: String
    }

    static func choices(for engine: FilmEngine) -> [Choice] {
        switch FilmEngineResolver.resolve(engine) {
        case .drawThings:
            let catalog = DrawThingsGRPCClientV2.cachedCatalog()
            return (catalog?.models ?? []).map { Choice(id: $0.file, name: $0.name) }
        case .veo:
            return ModelSelectionHelper.geminiModels
                .filter { ModelSelectionHelper.isGeminiVideoModel($0) }
                .map { Choice(id: $0, name: ModelSelectionHelper.getDisplayName(for: $0, provider: .gemini)) }
        case .grokImagine:
            return ModelSelectionHelper.grokModels
                .filter { $0.hasPrefix("grok-imagine-video") }
                .map { Choice(id: $0, name: ModelSelectionHelper.getDisplayName(for: $0, provider: .grok)) }
        case .comfyUI:
            // Video workflows only: a film shot has to come back as a clip.
            return ComfyUISettings.workflows.filter(\.producesVideo).map {
                Choice(id: ComfyUISettings.workflowPrefix + $0.id, name: $0.name)
            }
        case .followsChat:
            return []
        }
    }
}
