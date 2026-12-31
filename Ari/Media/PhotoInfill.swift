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
import ImageIO
import SwiftUI

enum PhotoInfillResolver {

    /// Which cloud provider an engine speaks to. App-only: naming the engines
    /// is shared with the Photos extension, reaching them is not.
    static func provider(for engine: PhotoInfillEngine) -> ModelProvider? {
        switch engine {
        case .openAI: return .openai
        case .grok: return .grok
        case .gemini: return .gemini
        case .drawThings: return .drawThings
        case .followsChat: return nil
        }
    }

    static func resolve(_ engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> PhotoInfillEngine {
        guard engine == .followsChat else { return engine }
        return fromSelection(defaults)
    }

    /// What the app's model selection means for image editing.
    ///
    /// Through `ModelProvider`, never through its spelling — `@AppStorage`
    /// stores display strings ("Grok", "Gemini"), and matching lowercase
    /// identifiers against those is how the Film Studio silently fell back to
    /// Draw Things for every film.
    static func fromSelection(_ defaults: UserDefaults = .standard) -> PhotoInfillEngine {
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

    static func description(of engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> String {
        guard engine == .followsChat else { return engine.label }
        return String(localized: "Selected model — \(fromSelection(defaults).label)")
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
    static func unavailableReason(for engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> String? {
        let resolved = resolve(engine, defaults: defaults)
        guard resolved != .drawThings else { return nil }
        // Before the key: with Fortress Mode on, having one changes nothing.
        if let provider = provider(for: resolved), !FortressMode.shared.isProviderAllowed(provider) {
            return FortressMode.shared.blockedMessage(for: provider)
        }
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

    static func choices(for engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> [Choice] {
        switch PhotoInfillResolver.resolve(engine, defaults: defaults) {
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
                .filter { ModelSelectionHelper.isGeminiImageModel($0) }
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
    static func storageKey(for engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> String {
        "PhotoStudio_Model_\(PhotoInfillResolver.resolve(engine, defaults: defaults).rawValue)"
    }

    /// The model the engine will actually use: the studio's own choice, then
    /// the app's selection, then whatever the provider lists first.
    static func selected(for engine: PhotoInfillEngine, defaults: UserDefaults = .standard) -> String? {
        let resolved = PhotoInfillResolver.resolve(engine, defaults: defaults)
        let available = choices(for: engine, defaults: defaults)

        if let stored = defaults.string(forKey: storageKey(for: engine, defaults: defaults)),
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

    static func choose(_ id: String, for engine: PhotoInfillEngine, defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: storageKey(for: engine, defaults: defaults))
    }
}

// MARK: - Filling the hole the canvas leaves

/// Teaches the studio how to repaint from a description.
///
/// Called once at launch by the app. The Photos editing extension deliberately
/// never calls it: everything reached from here — credentials, four providers'
/// request building, a Draw Things connection — is the part of Ari that cannot
/// follow the canvas into an extension.
@MainActor
enum PhotoInfillInstaller {

    static func install() {
        PhotoGenerativeInfill.resolve = { PhotoInfillResolver.resolve($0) }
        PhotoGenerativeInfill.describe = { PhotoInfillResolver.description(of: $0) }
        PhotoGenerativeInfill.unavailableReason = { PhotoInfillResolver.unavailableReason(for: $0) }
        PhotoGenerativeInfill.repaint = { prompt, source, area, mask, engine in
            try await repaint(prompt: prompt, source: source, area: area, mask: mask, engine: engine)
        }
        // Miller Suite: generative infill is a paid feature; a locked install sees the lock panel here.
        PhotoGenerativeInfill.panel = { AnyView(PhotoGeneratePanel(canvas: $0).requiresAriPro(.photoInfill)) }
    }

    /// Whichever image model is selected, local or hosted. Draw Things is sent
    /// the mask and repaints inside it; the hosted editors that take no mask are
    /// sent the marked region on its own and their answer is composited back
    /// through the brush's soft edge, so the change still lands only where it
    /// was asked for.
    private static func repaint(
        prompt: String, source: CGImage, area: CGRect, mask: PhotoMask, engine: PhotoInfillEngine
    ) async throws -> CGImage {
        guard await AriSuite.shared.isEntitled() else {
            throw MediaEnhancementError.unsupported(String(localized: "Generative infill is included with Miller Suite or the Ari unlock."))
        }
        guard let crop = PhotoCompositor.crop(source, to: area),
              let cropPNG = PhotoCompositor.png(crop)
        else {
            throw MediaEnhancementError.processingFailed("couldn't prepare the region")
        }

        let resolved = PhotoInfillResolver.resolve(engine)
        if let reason = PhotoInfillResolver.unavailableReason(for: resolved) {
            throw MediaEnhancementError.unsupported(reason)
        }

        let produced: Data
        if resolved == .drawThings {
            guard let maskPNG = PhotoCompositor.maskPNG(mask, cropped: area) else {
                throw MediaEnhancementError.processingFailed("couldn't prepare the mask")
            }
            var request = CloudModelClient.drawThingsRequest(
                prompt: prompt,
                model: PhotoModelCatalog.selected(for: engine),
                inputImage: cropPNG
            )
            request.maskImage = maskPNG
            request.maskBlur = 4
            request.numFrames = nil
            // Diffusion models work in multiples of 64; asking for the crop's
            // exact size gets it rounded anyway, and the composite rescales.
            request.width = max(384, (Int(area.width) / 64) * 64)
            request.height = max(384, (Int(area.height) / 64) * 64)

            let client = CloudModelClient.drawThingsClient()
            var frame: Data?
            for try await event in client.generate(request) {
                if case .completed(let result) = event { frame = result.frames.first }
            }
            guard let frame else {
                throw MediaEnhancementError.processingFailed("the generator returned nothing usable")
            }
            produced = frame
        } else {
            guard let provider = PhotoInfillResolver.provider(for: resolved),
                  let key = PhotoInfillResolver.credential(for: resolved), !key.isEmpty else {
                throw MediaEnhancementError.unsupported("No credentials for \(resolved.label).")
            }
            let client = CloudModelClient()
            // `generateImage` reads the app's global selection for its model, so
            // the studio's own choice is written there for the call and put back
            // afterwards. Not elegant; the alternative is a second copy of four
            // providers' request-building, which is the thing that drifts.
            let restore = overrideSelection(for: resolved)
            defer { restore() }
            guard let url = await client.generateImage(
                from: prompt, apiKey: key, provider: provider, inputImageDataArray: [cropPNG]
            ), let data = try? Data(contentsOf: url) else {
                throw MediaEnhancementError.processingFailed(
                    client.lastImageGenerationError ?? "\(resolved.label) returned nothing usable."
                )
            }
            produced = data
        }

        guard let decoded = decode(produced) else {
            throw MediaEnhancementError.processingFailed("couldn't read what the generator returned")
        }

        guard let merged = await Task.detached(priority: .userInitiated, operation: {
            PhotoCompositor.merge(original: source, processed: decoded, into: area, mask: mask)
        }).value else {
            throw MediaEnhancementError.processingFailed("couldn't composite the result")
        }
        return merged
    }

    /// Points the app's global model default at the studio's choice for the
    /// duration of one call, and hands back the undo.
    nonisolated static func overrideSelection(
        for engine: PhotoInfillEngine
    ) -> @Sendable () -> Void {
        let key: String
        switch engine {
        case .openAI: key = "SelectedOpenAIModel"
        case .grok: key = "SelectedGrokModel"
        case .gemini: key = "SelectedGeminiModel"
        case .drawThings, .followsChat: return {}
        }
        guard let wanted = PhotoModelCatalog.selected(for: engine) else { return {} }
        let previous = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(wanted, forKey: key)
        // `UserDefaults` is not Sendable, so the closure reaches for the shared
        // instance again rather than capturing it.
        return {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    /// Whatever the server sent back. It says PNG and usually means it, but a
    /// decoder that only speaks one format turns a working generation into an
    /// error message for no reason.
    private nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

// MARK: - The controls, which only the app can populate

/// The generative panel: a prompt, which engine, which model, and the button.
///
/// It lives here rather than in the studio because every control on it is
/// filled from something app-only — the model catalogue, the stored
/// credentials, the Draw Things connection. The studio asks
/// `PhotoGenerativeInfill.panel` for it and shows nothing if there is nothing
/// to show, which is what the Photos editing extension gets.
struct PhotoGeneratePanel: View {

    @ObservedObject var canvas: PhotoCanvas
    @State private var prompt = ""
    @State private var chosenModel: String?

    /// What the menu says when it is closed: the engine, and the model when
    /// there is a choice of them.
    private var engineSummary: String {
        let engine = canvas.infillEngine == .followsChat
            ? PhotoInfillResolver.description(of: .followsChat)
            : canvas.infillEngine.label
        let models = PhotoModelCatalog.choices(for: canvas.infillEngine)
        guard models.count > 1,
              let id = chosenModel ?? PhotoModelCatalog.selected(for: canvas.infillEngine),
              let model = models.first(where: { $0.id == id }) else { return engine }
        return "\(engine) · \(model.name)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Describe what should be there", text: $prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)

            // Which engine and which model, behind one menu.
            //
            // Two always-visible pickers put the machinery ahead of the
            // work: you come here to describe what should be there, not to
            // choose a checkpoint, and on a phone they took most of the
            // panel. The current choice is still stated — it has to be,
            // because it changes what happens — but choosing is a step you
            // take when you want it.
            Menu {
                Picker("Engine", selection: $canvas.infillEngine) {
                    ForEach(PhotoInfillEngine.allCases) { option in
                        Text(option == .followsChat
                             ? PhotoInfillResolver.description(of: .followsChat)
                             : option.label)
                            .tag(option)
                    }
                }

                let models = PhotoModelCatalog.choices(for: canvas.infillEngine)
                if models.count > 1 {
                    Divider()
                    Picker("Model", selection: Binding(
                        get: {
                            // Only ever a value this engine actually offers,
                            // or the control renders empty.
                            let wanted = chosenModel
                                ?? PhotoModelCatalog.selected(for: canvas.infillEngine)
                            if let wanted, models.contains(where: { $0.id == wanted }) { return wanted }
                            return models.first?.id ?? ""
                        },
                        set: { value in
                            chosenModel = value
                            PhotoModelCatalog.choose(value, for: canvas.infillEngine)
                        }
                    )) {
                        ForEach(models) { model in
                            Text(model.name).tag(model.id)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                    Text(engineSummary).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .font(.caption)
            }
            .menuStyle(.borderlessButton)

            if PhotoModelCatalog.choices(for: canvas.infillEngine).isEmpty,
               PhotoInfillResolver.resolve(canvas.infillEngine) == .drawThings {
                Text("No Draw Things models found — open Draw Things, or check the server address in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                Task { await canvas.apply(.generative(prompt)) }
            } label: {
                Label("Repaint the selection", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(canvas.busy != nil || prompt.trimmingCharacters(in: .whitespaces).isEmpty)

            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let reason = PhotoInfillResolver.unavailableReason(for: canvas.infillEngine) {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: canvas.infillEngine) { _, _ in chosenModel = nil }
    }

    /// What the chosen engine will actually do, since the two behaviours differ
    /// enough to change how you'd mark the picture.
    private var note: String {
        let resolved = PhotoInfillResolver.resolve(canvas.infillEngine)
        if resolved.takesAMask {
            return "\(resolved.label) repaints inside the selection and keeps the rest of the region as context."
        }
        return "\(resolved.label) redraws what it is sent rather than painting inside a mask, so only the marked area is sent — and the result is blended back through the brush's edge. Mark a little more than you need."
    }
}
